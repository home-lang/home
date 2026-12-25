// Where errors that nobody caught go, and what they look like. Also holds on Bun.
import { afterAll, describe, expect, test } from 'bun:test'
import { mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const root = realpathSync(mkdtempSync(join(tmpdir(), 'home uncaught-')))
afterAll(() => rmSync(root, { recursive: true, force: true }))
const env: Record<string, string | undefined> = { ...process.env, NO_COLOR: '1' }
delete env.FORCE_COLOR

function run(name: string, source: string): { code: number, stdout: string, stderr: string } {
  writeFileSync(join(root, name), source)
  const child = Bun.spawnSync([process.execPath, 'run', join(root, name)], { cwd: root, env, stdin: 'ignore' })
  return { code: child.exitCode, stdout: child.stdout.toString(), stderr: child.stderr.toString() }
}

describe('an uncaught error', () => {
  test('ends the program and shows its source', () => {
    const { code, stdout, stderr } = run('top.ts', `type Unused = string
setTimeout(() => console.log('timer'), 30)
process.on('exit', code => console.log('exit', code))
interface Gone { a: string }
throw new TypeError('top')
`)
    expect(stdout).toBe('exit 1\n')
    expect(stderr).toStartWith(`1 | type Unused = string
2 | setTimeout(() => console.log('timer'), 30)
3 | process.on('exit', code => console.log('exit', code))
4 | interface Gone { a: string }
5 | throw new TypeError('top')
`)
    expect(stderr).toMatch(/^ +\^\nTypeError: top\n/m)
    expect(stderr).toMatch(/^ +at .*home uncaught-\w+\/top\.ts:5:\d+/m)
    expect(code).toBe(1)
  })

  test('goes to the listeners first, which keep the program going', () => {
    for (const name of ['heard.ts', 'heard.cjs']) {
      const { code, stdout, stderr } = run(name, `setTimeout(() => console.log('timer'), 10)
process.on('uncaughtException', error => console.log('caught', error.message))
throw new Error('top')
`)
      expect([stdout, stderr, code]).toEqual(['caught top\ntimer\n', '', 0])
    }
  })

  test('in a callback', () => {
    const { code, stdout, stderr } = run('timer.ts', `setTimeout(() => { throw new RangeError('in timer') }, 1)
setTimeout(() => console.log('later'), 50)
`)
    expect(stderr).toContain('RangeError: in timer\n')
    expect([stdout, code]).toEqual(['', 1])
  })

  test('of a listener ends the program with 7', () => {
    const { code, stderr } = run('listener.ts', `process.on('uncaughtException', () => { throw new Error('in handler') })
throw new Error('top')
`)
    expect(stderr).toContain('error: in handler\n')
    expect(code).toBe(7)
  })

  test('need not be an Error', () => {
    for (const [value, shown] of [[`'text'`, 'error: text\ntext\n'], ['undefined', 'error: undefined\nundefined\n'], ['{ a: 1 }', 'error\n{\n  a: 1,\n}\n']]) {
      const { code, stderr } = run('value.ts', `Promise.reject(${value})\n`)
      expect(stderr).toStartWith(shown)
      expect(code).toBe(1)
    }
  })

  test('shows its properties', () => {
    expect(run('code.ts', `throw Object.assign(new Error('x'), { code: 'E_X' })\n`).stderr).toContain('error: x\n code: "E_X"\n')
  })
})

describe('a module', () => {
  test('that is missing', () => {
    const { code, stderr } = run('static.ts', `import './gone'\n`)
    expect(stderr).toStartWith(`error: Cannot find module './gone' from '${join(root, 'static.ts')}'\n`)
    expect(code).toBe(1)
    const { stdout } = run('dynamic.ts', `
const show = (error: any) => console.log(error.code, error.message.replaceAll(import.meta.path, 'HERE').replaceAll('\\n', '|'))
for (const name of ['./gone', '@no/such/part']) {
  await import(name).catch(show)
  try { require(name) } catch (error) { show(error) }
}
`)
    expect(stdout).toBe(`ERR_MODULE_NOT_FOUND Cannot find module './gone' imported from HERE
MODULE_NOT_FOUND Cannot find module './gone'|Require stack:|- HERE
ERR_MODULE_NOT_FOUND Cannot find package '@no/such' imported from HERE
MODULE_NOT_FOUND Cannot find module '@no/such/part'|Require stack:|- HERE
`)
  })

  test('that does not parse', () => {
    writeFileSync(join(root, 'bad.ts'), 'const fine = 1\nexport const x = ;\n')
    const { code, stderr } = run('imports-bad.ts', `import './bad.ts'\n`)
    expect(stderr).toContain('2 | export const x = ;\n')
    expect(stderr).toMatch(/at .*bad\.ts:2:18/)
    expect(code).toBe(1)
    expect(run('catches-bad.ts', `await import('./bad.ts').catch(() => console.log('caught'))\n`)).toEqual({ code: 0, stdout: 'caught\n', stderr: '' })
  })
})

test('stack traces name the source, not what it was compiled to', () => {
  writeFileSync(join(root, 'lib.ts'), `interface A { a: string }

type B = A

export function fail(x: B): never {
  throw new Error(x.a)
}
`)
  const { stdout } = run('stack.ts', `import { fail } from './lib'
interface Also { gone: true }

function outer() {
  fail({ a: 'x' })
}
try { outer() } catch (error: any) {
  console.log(error.stack.split('\\n').slice(1).map((line: string) => /(\\w+)\\.ts:(\\d+):/.exec(line)?.slice(1).join(':')).join(' '))
}
`)
  expect(stdout).toBe('lib:6 stack:5 stack:7\n')
})
