import { afterAll, describe, expect, test } from 'bun:test'
import { execFileSync, execSync, spawnSync } from 'node:child_process'
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const root = mkdtempSync(join(tmpdir(), 'home-spawn-sync-'))
afterAll(() => rmSync(root, { recursive: true, force: true }))
const sh = (script: string, options: object = {}): any => Bun.spawnSync({ cmd: ['sh', '-c', script], ...options } as any)

function thrown(run: () => unknown): any {
  try {
    run()
  }
  catch (error) {
    return error
  }
  throw new Error('nothing was thrown')
}

describe('Bun.spawnSync', () => {
  test('gives the output and how the process ended', () => {
    const result: any = Bun.spawnSync(['sh', '-c', 'echo a; echo b >&2; exit 3'])
    expect(Object.keys(result)).toEqual(['exitCode', 'stdout', 'stderr', 'success', 'resourceUsage', 'pid'])
    expect([result.exitCode, result.success, result.stdout.toString(), result.stderr.toString()]).toEqual([3, false, 'a\n', 'b\n'])
    expect(result.stdout).toBeInstanceOf(Buffer)
    expect(result.pid).toBeGreaterThan(0)
    expect(result.resourceUsage.maxRSS).toBeGreaterThan(0)
  })

  test('tells which signal ended the process', () => {
    const result = sh('kill -9 $$')
    expect([result.exitCode, result.signalCode, result.success]).toEqual([null, 'SIGKILL', false])
  })

  test('passes on input of every kind', () => {
    const path = join(root, 'input')
    writeFileSync(path, 'file')
    const cat = (stdin: any) => Bun.spawnSync({ cmd: ['cat'], stdin }).stdout.toString()
    const bytes = new TextEncoder().encode('-bytes-')
    expect(cat(bytes)).toBe('-bytes-')
    expect(cat(bytes.subarray(1, 6))).toBe('bytes')
    expect(cat(bytes.buffer)).toBe('-bytes-')
    expect(cat(new Blob(['blob']))).toBe('blob')
    expect(cat(new Response('response'))).toBe('response')
    expect(cat(Bun.file(path))).toBe('file')
    expect(cat('ignore')).toBe('')
    expect(thrown(() => cat('text')).message).toBe("stdio must be an array of 'inherit', 'pipe', 'ignore', Bun.file(pathOrFd), number, or null")
    expect(thrown(() => cat(new ReadableStream())).message).toBe("'stdin' ReadableStream cannot be used in sync mode")
  })

  test('has no output of a stream that goes elsewhere', () => {
    const ignored = sh('echo a; echo b >&2', { stdout: 'ignore', stderr: 'ignore' })
    expect([ignored.stdout, ignored.stderr]).toEqual([undefined, undefined])
    const path = join(root, 'output')
    expect(sh('echo file', { stdout: Bun.file(path) }).stdout).toBeUndefined()
    expect(readFileSync(path, 'utf8')).toBe('file\n')
    const fd = openSync(path, 'w')
    expect(sh('echo fd', { stdout: fd }).stdout).toBe(fd)
    closeSync(fd)
    expect(readFileSync(path, 'utf8')).toBe('fd\n')
  })

  test('stops a process that takes too long or writes too much', () => {
    const slow: any = Bun.spawnSync({ cmd: ['sleep', '10'], timeout: 50 })
    expect([slow.exitCode, slow.signalCode, slow.exitedDueToTimeout]).toEqual([null, 'SIGTERM', true])
    const killed: any = Bun.spawnSync({ cmd: ['sleep', '10'], timeout: 50, killSignal: 'SIGKILL' })
    expect(killed.signalCode).toBe('SIGKILL')
    const loud: any = Bun.spawnSync({ cmd: ['yes'], maxBuffer: 10 })
    expect([loud.signalCode, loud.exitedDueToMaxBuffer]).toEqual(['SIGTERM', true])
    expect(loud.stdout.length).toBeGreaterThan(10)
    for (const maxBuffer of [0, -1, Infinity]) expect(Bun.spawnSync({ cmd: ['echo', 'abc'], maxBuffer }).exitCode).toBe(0)
  })

  test('takes input and output larger than a pipe', () => {
    const input = Buffer.alloc(3_000_000, 'xyz')
    const { stdout } = Bun.spawnSync({ cmd: ['cat'], stdin: input })
    expect(stdout.equals(input)).toBe(true)
    // A process may end without reading what it gets.
    expect(Bun.spawnSync({ cmd: ['true'], stdin: input }).exitCode).toBe(0)
  })

  test('sets the environment, directory and name of the process', () => {
    expect(sh('echo $A-$B', { env: { A: 1, B: undefined, PATH: process.env.PATH } }).stdout.toString()).toBe('1-\n')
    expect(sh('pwd', { cwd: '/' }).stdout.toString()).toBe('/\n')
    expect(sh('echo $0', { argv0: 'name' }).stdout.toString()).toBe('name\n')
  })

  test('says what is wrong with a command', () => {
    const missing = thrown(() => Bun.spawnSync(['no-such-command']))
    expect([missing.code, missing.message]).toEqual(['ENOENT', 'Executable not found in $PATH: "no-such-command"'])
    expect(thrown(() => Bun.spawnSync([])).message).toBe('cmd must not be empty')
    expect(thrown(() => (Bun as any).spawnSync()).message).toBe('cmd must be an array')
  })
})

describe('child_process', () => {
  test('spawnSync decodes output and takes input', () => {
    const result = spawnSync('cat', { input: 'text', encoding: 'utf8' })
    expect([result.status, result.signal, result.stdout, result.stderr, result.output]).toEqual([0, null, 'text', '', [null, 'text', '']])
    expect(spawnSync('cat', { input: new Uint8Array(Buffer.from('-text')).subarray(1) }).stdout.toString()).toBe('text')
    expect(spawnSync('echo a b', { shell: true, encoding: 'utf8' }).stdout).toBe('a b\n')
    expect(spawnSync('echo', { stdio: 'ignore' }).output).toEqual([null, null, null] as any)
  })

  test('spawnSync reports failures in its result', () => {
    const missing: any = spawnSync('no-such-command', ['a'])
    expect([missing.status, missing.output, missing.pid]).toEqual([null, null, 0])
    expect([missing.error.code, missing.error.syscall, missing.error.path, missing.error.spawnargs])
      .toEqual(['ENOENT', 'spawnSync no-such-command', 'no-such-command', ['a']])
    const slow: any = spawnSync('sleep', ['10'], { timeout: 50 })
    expect([slow.status, slow.signal, slow.error.code]).toEqual([null, 'SIGTERM', 'ETIMEDOUT'])
    const loud: any = spawnSync('sh', ['-c', 'echo 123456789; sleep 10'], { maxBuffer: 4 })
    expect([loud.signal, loud.error.code]).toEqual(['SIGTERM', 'ENOBUFS'])
    expect(spawnSync('echo', ['abc'], { maxBuffer: 0 }).status).toBe(0)
    expect(thrown(() => spawnSync('echo', { timeout: -1 })).code).toBe('ERR_OUT_OF_RANGE')
    expect(thrown(() => spawnSync('echo', { killSignal: 'NOPE' as any })).code).toBe('ERR_UNKNOWN_SIGNAL')
    expect(thrown(() => spawnSync('cat', { input: 1 as any })).code).toBe('ERR_INVALID_ARG_TYPE')
  })

  test('execSync and execFileSync give the output or throw', () => {
    expect(execSync('echo $((1 + 1))', { encoding: 'utf8' })).toBe('2\n')
    expect(execFileSync('echo', ['$HOME']).toString()).toBe('$HOME\n')
    const failed = thrown(() => execSync('echo out; echo err >&2; exit 3', { stdio: 'pipe' }))
    expect([failed.status, failed.stdout.toString(), failed.stderr.toString()]).toEqual([3, 'out\n', 'err\n'])
    expect(failed.message).toBe('Command failed: echo out; echo err >&2; exit 3\nerr\n')
    expect(thrown(() => execFileSync('sh', ['-c', 'exit 4'])).message).toBe('Command failed: sh -c exit 4')
    expect(thrown(() => execFileSync('sleep', ['10'], { timeout: 50 })).code).toBe('ETIMEDOUT')
  })
})
