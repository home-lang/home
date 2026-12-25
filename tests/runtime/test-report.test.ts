// What `test` prints, compared with a record of real Bun. Also holds on Bun.
import { afterAll, describe, expect, test } from 'bun:test'
import { mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const root = realpathSync(mkdtempSync(join(tmpdir(), 'home-test-report-')))
afterAll(() => rmSync(root, { recursive: true, force: true }))

const env: Record<string, string | undefined> = { ...process.env, NO_COLOR: '1' }
for (const name of ['CI', 'GITHUB_ACTIONS', 'CLAUDECODE', 'AGENT', 'REPL_ID', 'FORCE_COLOR', 'HOME_TEST_OUTCOME_FILE']) delete env[name]

let folders = 0
interface Result { code: number, stdout: string, report: string, dir: string }
function run(files: Record<string, string>, ...args: string[]): Result {
  const dir = join(root, `case ${folders++}`)
  for (const [name, text] of Object.entries(files)) Bun.spawnSync(['mkdir', '-p', dir]) && writeFileSync(join(dir, name), text)
  const child = Bun.spawnSync([process.execPath, 'test', ...args], { cwd: dir, env, stdin: 'ignore' })
  const report = child.stderr.toString()
    // Source excerpts and positions are the subject of other tests.
    .replace(/^ *\d+ \|.*\n/gm, '').replace(/^ *\^\n/gm, '').replace(/^ +at .*\n/gm, '')
    .replace(/ \[\d+\.\d\dm?s\]/g, '')
  return { code: child.exitCode, stdout: child.stdout.toString(), report, dir }
}
const passing = `import { test } from 'bun:test'\ntest('ok', () => {})\n`

describe('the report', () => {
  test('on every kind of outcome', () => {
    const { code, stdout, report } = run({
      'a.test.ts': `
import { test, expect, describe } from 'bun:test'
describe('outer', () => {
  describe('inner', () => { test('passes', () => { expect(1).toBe(1) }) })
  test.skip('skipped', () => {})
  test.todo('later')
  test.failing('should fail', () => {})
})
test('throws', () => { throw new TypeError('nope') })
test('slow', async () => { await new Promise(r => setTimeout(r, 300)) }, 20)
test('count', () => { expect.assertions(2); expect(1).toBe(1) })
let n = 0
test('retried', () => { if (n++ < 1) throw new Error('first') }, { retry: 2 })
test('repeats', () => {}, { repeats: 2 })
`,
    })
    expect(stdout).toStartWith('bun test v')
    expect(report).toBe(`
a.test.ts:
(pass) outer > inner > passes
(skip) outer > skipped
(todo) outer > later
(fail) outer > should fail
  ^ this test is marked as failing but it passed. Remove \`.failing\` if tested behavior now works
TypeError: nope
(fail) throws
(fail) slow
  ^ this test timed out after 20ms.
AssertionError: expected 2 assertions, but test ended with 1 assertion
(fail) count
error: first
(pass) retried (attempt 2)
(pass) repeats (run 3)

 3 pass
 1 skip
 1 todo
 4 fail
 2 expect() calls
Ran 9 tests across 1 file.
`)
    expect(code).toBe(1)
  })

  test('on errors outside of tests', () => {
    const { code, report } = run({
      'a.test.ts': `
import { test, describe, beforeAll, beforeEach } from 'bun:test'
describe('broken', () => { test('gone', () => {}); throw new Error('in describe') })
describe('hooks', () => { beforeAll(() => { throw new Error('hook') }); test('never', () => {}) })
describe('slow', () => { beforeEach(async () => { await new Promise(r => setTimeout(r, 200)) }, 5); test('waits', () => {}) })
test('stray', async () => { setTimeout(() => { throw new Error('late') }, 5); await new Promise(r => setTimeout(r, 2000)) })
test('rejects', async () => { Promise.reject(new Error('lost')); await new Promise(r => setTimeout(r, 20)) })
test('goes on', () => {})
`,
      'b.test.ts': `throw new Error('load')\n`,
      'c.test.ts': passing,
    })
    expect(report).toBe(`
a.test.ts:

# Unhandled error between tests
-------------------------------
error: in describe
-------------------------------

error: hook
(fail) hooks > (unnamed)
(fail) slow > waits
  ^ a beforeEach/afterEach hook timed out for this test.
error: late
(fail) stray
error: lost
(fail) rejects
(pass) goes on

b.test.ts:

# Unhandled error between tests
-------------------------------
error: load
-------------------------------


c.test.ts:
(pass) ok

 2 pass
 5 fail
 2 errors
Ran 7 tests across 3 files.
`)
    expect(code).toBe(1)
  })

  test('that nothing matched', () => {
    const { code, report } = run({ 'a.test.ts': passing }, '-t', 'zz')
    expect(report).toBe('\na.test.ts:\n\nerror: regex "zz" matched 0 tests. Searched 1 file (skipping 1 test)\n')
    expect(code).toBe(1)
  })

  test('of repeated runs', () => {
    const { report } = run({ 'a.test.ts': passing }, '--rerun-each=2')
    expect(report).toBe('\na.test.ts: (run #1)\n(pass) ok\n\na.test.ts: (run #2)\n(pass) ok\n\n 2 pass\n 0 fail\nRan 2 tests across 1 file.\n')
  })

  test('that ends at the first failure', () => {
    const { code, report } = run({ 'a.test.ts': `import { test } from 'bun:test'\ntest('a', () => { throw new Error('x') })\ntest('b', () => {})\n`, 'b.test.ts': passing }, '--bail')
    expect(report).toBe('\na.test.ts:\nerror: x\n(fail) a\nRan 1 test across 1 file.\nBailed out after 1 failure\n')
    expect(code).toBe(1)
  })

  const many = `import { test } from 'bun:test'
for (let i = 0; i < 21; i++) test('t' + i, () => {})
test.skip('s', () => {})
test('f', () => { throw new Error('x') })
`
  test('repeats failures after many tests', () => {
    const { report } = run({ 'a.test.ts': many })
    expect(report).toEndWith('(fail) f\n\n1 tests skipped:\n(skip) s\n\n\n1 tests failed:\n(fail) f\n\n 21 pass\n 1 skip\n 1 fail\nRan 23 tests across 1 file.\n')
  })
  test('in dots', () => {
    const { report } = run({ 'a.test.ts': many }, '--dots')
    expect(report).toBe(`${'.'.repeat(22)}\n\na.test.ts:\nerror: x\n(fail) f\n\n\n21 pass\n1 skip\n1 fail\nRan 23 tests across 1 file.\n`)
  })
  test('of failures only', () => {
    const { report } = run({ 'a.test.ts': passing }, '--only-failures')
    expect(report).toBe('\n 1 pass\n 0 fail\nRan 1 test across 1 file.\n')
  })
  test('for a CI system', () => {
    const { dir } = run({ 'a.test.ts': `import { test, describe, expect } from 'bun:test'
test('plain', () => { expect(1).toBe(1) })
describe('group', () => {
  test('bad & sad', () => { throw new Error('a < b') })
  test.skip('later', () => {})
})
` }, '--reporter=junit', '--reporter-outfile=out.xml')
    const xml = readFileSync(join(dir, 'out.xml'), 'utf8')
    expect(xml).toContain('<testsuites name="bun test" tests="3" assertions="1" failures="1" skipped="1"')
    expect(xml).toContain('<testsuite name="group" file="a.test.ts" line="3" tests="2" assertions="0" failures="1" skipped="1"')
    expect(xml).toMatch(/<testcase name="plain" classname="" time="[\d.e-]+" file="a.test.ts" line="2" assertions="1" \/>/)
    expect(xml).toMatch(/<testcase name="bad &amp; sad" classname="group" time="[\d.e-]+" file="a.test.ts" line="4" assertions="0">\n\s+<failure type="Error" message="a &lt; b">/)
    expect(xml).toMatch(/line="5" assertions="0">\n\s+<skipped \/>/)
  })
})

test('snapshots are counted, and written where they belong', () => {
  const source = `import { test, expect } from 'bun:test'
test('added', () => {
  expect({ a: 1 }).toMatchSnapshot()
  expect(2).toMatchInlineSnapshot()
})
`
  const { dir, report } = run({ 'a.test.ts': source })
  expect(report).toContain('\nsnapshots: +2 added\n 2 expect() calls\n')
  expect(readFileSync(join(dir, 'a.test.ts'), 'utf8')).toBe(source.replace('toMatchInlineSnapshot()', 'toMatchInlineSnapshot(`2`)'))
})
