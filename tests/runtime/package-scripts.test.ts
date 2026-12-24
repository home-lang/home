import { afterAll, describe, expect, test } from 'bun:test'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'package-scripts-')))
afterAll(() => fs.rmSync(root, { recursive: true, force: true }))

function project(name: string, files: Record<string, string>): string {
  const dir = path.join(root, name)
  for (const [file, text] of Object.entries(files)) {
    const target = path.join(dir, file)
    fs.mkdirSync(path.dirname(target), { recursive: true })
    fs.writeFileSync(target, text, { mode: text.startsWith('#!') ? 0o755 : 0o644 })
  }
  return dir
}

function run(cwd: string, args: string[], env: Record<string, string> = {}, file = process.execPath) {
  const base: Record<string, string | undefined> = { ...process.env, NO_COLOR: '1', ...env }
  if (env.NODE_ENV === undefined) delete base.NODE_ENV
  for (const name of Object.keys(base)) if (name.startsWith('npm_') || name === 'NODE') delete base[name]
  const result = spawnSync(file, args, { cwd, encoding: 'utf8', env: base as Record<string, string>, timeout: 60000 })
  return { stdout: result.stdout, stderr: result.stderr, status: result.status, signal: result.signal }
}

function link(dir: string, name: string): void {
  fs.mkdirSync(path.join(dir, 'node_modules/.bin'), { recursive: true })
  fs.symlinkSync(`../${name}/cli`, path.join(dir, 'node_modules/.bin', path.basename(name)))
}

const cli = '#!/usr/bin/env node\nconsole.log(["cli", ...process.argv.slice(2)].join("|"))\n'

describe('run', () => {
  const dir = project('run', {
    'package.json': JSON.stringify({
      name: 'scripts-fixture',
      version: '1.2.3',
      config: { port: '8080' },
      scripts: {
        prehello: 'echo before',
        hello: 'echo hello',
        posthello: 'echo after',
        env: 'echo $npm_lifecycle_event $npm_package_name $npm_package_version $npm_package_config_port $npm_command',
        nested: 'npm run hello',
        bin: 'tool one',
        fails: 'exit 7',
        killed: 'kill -9 $$',
        empty: '',
        'print.js': 'echo script',
      },
    }),
    'program.ts': 'const value: string = process.argv.slice(2).join(); console.log("program", value)',
    'print.js': 'console.log("file")',
    'sub/deep/keep': '',
    'node_modules/tool/package.json': '{"name":"tool","bin":{"tool":"cli"}}',
    'node_modules/tool/cli': cli,
  })
  link(dir, 'tool')

  test('runs lifecycle steps in order and quotes arguments', () => {
    expect(run(dir, ['run', 'hello', 'a b', '$HOME', 'plain'])).toEqual({
      stdout: 'before\nhello a b $HOME plain\nafter\n',
      stderr: '$ echo before\n$ echo hello "a b" "\\$HOME" plain\n$ echo after\n',
      status: 0,
      signal: null,
    })
  })

  test('finds the enclosing package and publishes npm variables', () => {
    expect(run(path.join(dir, 'sub/deep'), ['run', '--silent', 'env']).stdout).toBe('env scripts-fixture 1.2.3 8080 run-script\n')
  })

  test('nested package managers stay in this runtime', () => {
    const result = run(dir, ['run', 'nested'])
    expect(result.stdout).toBe('before\nhello\nafter\n')
    expect(result.stderr).toStartWith('$ bun run hello\n')
  })

  test('package binaries are on PATH and runnable by name', () => {
    expect(run(dir, ['run', '--silent', 'bin']).stdout).toBe('cli|one\n')
    expect(run(dir, ['run', 'tool', 'x', '--y']).stdout).toBe('cli|x|--y\n')
    expect(run(dir, ['tool', 'z']).stdout).toBe('cli|z\n')
    expect(run(dir, ['hello']).stdout).toBe('before\nhello\nafter\n')
  })

  test('--bun runs node programs on this runtime', () => {
    const where = project('bun-flag', {
      'package.json': '{"scripts":{"which":"node which.js"}}',
      'which.js': 'console.log(typeof Bun)',
    })
    expect(run(where, ['--bun', 'run', 'which']).stdout).toBe('object\n')
    expect(run(where, ['run', '--bun', 'which']).stdout).toBe('object\n')
  })

  test('statuses and signals pass through', () => {
    const failed = run(dir, ['run', 'fails'])
    expect(failed.status).toBe(7)
    expect(failed.stderr).toContain('script "fails" exited with code 7')
    expect(run(dir, ['run', 'killed']).signal).toBe('SIGKILL')
  })

  test('files and scripts have Bun\'s precedence', () => {
    expect(run(dir, ['run', '--silent', 'print.js']).stdout).toBe('script\n')
    expect(run(dir, ['run', './print.js']).stdout).toBe('file\n')
    expect(run(dir, ['print.js']).stdout).toBe('file\n')
    expect(run(dir, ['run', 'program', 'q']).stdout).toBe('program q\n')
    expect(run(dir, ['run', './program.ts', 'q', '--r']).stdout).toBe('program q,--r\n')
  })

  test('missing targets', () => {
    for (const [target, message] of [
      ['nope', 'Script not found "nope"'],
      ['empty', 'Script not found "empty"'],
      ['./nope', 'Module not found "./nope"'],
      ['nope.js', 'Module not found "nope.js"'],
      ['nope.txt', 'File not found "nope.txt"'],
    ]) {
      const result = run(dir, ['run', target])
      expect(result.stderr).toContain(message)
      expect(result.status).toBe(1)
      expect(run(dir, ['run', '--if-present', target])).toEqual({ stdout: '', stderr: '', status: 0, signal: null })
    }
  })
})

describe('x', () => {
  const dir = project('x', {
    'package.json': '{"name":"x-fixture"}',
    'node_modules/tool/package.json': '{"name":"tool","bin":{"tool":"cli"}}',
    'node_modules/tool/cli': cli,
    'node_modules/@scope/install/package.json': '{"name":"@scope/install","bin":{"real-name":"cli"}}',
    'node_modules/@scope/install/cli': cli,
    'node_modules/which/package.json': '{"name":"which","bin":"cli"}',
    'node_modules/which/cli': '#!/usr/bin/env node\nconsole.log(typeof Bun)\n',
  })
  link(dir, 'tool')
  link(dir, 'which')
  fs.symlinkSync('../@scope/install/cli', path.join(dir, 'node_modules/.bin/real-name'))

  test('runs local binaries and passes every later argument', () => {
    expect(run(dir, ['x', 'tool', '--bun', 'a']).stdout).toBe('cli|--bun|a\n')
    expect(run(dir, ['x', '--bun', 'which']).stdout).toBe('object\n')
  })

  test('a scoped package runs its own binary, not a system command', () => {
    expect(run(dir, ['x', '@scope/install', 'a']).stdout).toBe('cli|a\n')
  })

  test('--no-install and --package report what is missing', () => {
    const missing = run(dir, ['x', '--no-install', 'surely-not-installed-anywhere'])
    expect(missing.stderr).toContain('Could not find an existing \'surely-not-installed-anywhere\' binary to run')
    expect(missing.status).toBe(1)
    const unnamed = run(dir, ['x', '--package', 'tool'])
    expect(unnamed.stderr).toContain('you must specify the binary to run')
    expect(unnamed.status).toBe(1)
  })
})

describe('.env', () => {
  const print = 'console.log([process.env.A, process.env.B, process.env.C, Bun.env.D].join())'
  const dir = project('env', {
    'package.json': '{"scripts":{"show":"echo [$A]","program":"NODE_ENV=production bun print.ts"}}',
    'print.ts': print,
    'env.test.ts': 'import { test, expect } from "bun:test"; test("env", () => expect([process.env.NODE_ENV, process.env.A, process.env.B]).toEqual(["test", "test", "base"]))',
    '.env': 'A=base\nB=base\nC="${A}-${NOPE:-default}"\nexport D = \'single $A\' # note\n',
    '.env.local': 'A=local\n',
    '.env.production': 'A=production\nB=production\n',
    '.env.test': 'A=test\n',
    'custom': 'A=custom\n',
  })

  test('file order and expansion', () => {
    expect(run(dir, ['print.ts']).stdout).toBe('local,base,local-default,single local\n')
    fs.rmSync(path.join(dir, '.env.local'))
    expect(run(dir, ['print.ts'], { NODE_ENV: 'production' }).stdout).toBe('production,production,production-default,single production\n')
    expect(run(dir, ['print.ts'], { A: 'host' }).stdout).toBe('host,base,host-default,single host\n')
  })

  test('explicit files replace the defaults', () => {
    expect(run(dir, ['--env-file=custom', 'print.ts']).stdout).toBe('custom,,,\n')
    expect(run(dir, ['--env-file', '.env,custom', 'print.ts']).stdout).toBe('custom,base,custom-default,single custom\n')
  })

  test('scripts do not inherit files, their programs load them', () => {
    expect(run(dir, ['run', '--silent', 'show']).stdout).toBe('[]\n')
    expect(run(dir, ['run', '--silent', 'program']).stdout).toBe('production,production,production-default,single production\n')
  })

  test('test files run with NODE_ENV=test', () => {
    expect(run(dir, ['test', './env.test.ts']).status).toBe(0)
  })
})

describe('process', () => {
  test('argv starts with the executable', () => {
    const dir = project('argv', { 'argv.js': 'console.log(require("node:fs").realpathSync(process.argv[0]) === require("node:fs").realpathSync(process.execPath), process.argv[1] === __filename, typeof process.argv0)' })
    expect(run(dir, ['argv.js']).stdout).toBe('true true string\n')
    expect(run(dir, ['-e', 'console.log(process.argv.slice(1).join())', 'a', '--b']).stdout).toBe('a,--b\n')
  })

  test('a program without imports may await a parenthesised await', () => {
    const dir = project('tla', { 'a.ts': 'const load = async () => ({ text: async () => "ok" })\nconsole.log(await (await load()).text())\n' })
    expect(run(dir, ['a.ts'])).toEqual({ stdout: 'ok\n', stderr: '', status: 0, signal: null })
  })
})
