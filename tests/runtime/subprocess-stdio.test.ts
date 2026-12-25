import { afterAll, describe, expect, test } from 'bun:test'
import { exec, execFile, spawn } from 'node:child_process'
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { constants, tmpdir } from 'node:os'
import { join } from 'node:path'
import { promisify } from 'node:util'

const directory = mkdtempSync(join(tmpdir(), 'home-stdio-'))
afterAll(() => rmSync(directory, { recursive: true, force: true }))
const closed = (child: any) => new Promise<any[]>(resolve => child.on('close', (...result: any[]) => resolve(result)))
const failure = (run: () => unknown): any => {
  try {
    run()
  }
  catch (error) {
    return error
  }
}

describe('Bun.spawn', () => {
  test('writes to files and descriptors', async () => {
    const out = join(directory, 'out'), err = join(directory, 'err')
    const fd = openSync(out, 'w')
    const child = Bun.spawn(['sh', '-c', 'echo a; echo b >&2'], { stdout: fd, stderr: Bun.file(err) })
    expect(await child.exited).toBe(0)
    closeSync(fd)
    expect(readFileSync(out, 'utf8')).toBe('a\n')
    expect(readFileSync(err, 'utf8')).toBe('b\n')
  })

  test('reads stdin from every source', async () => {
    const input = join(directory, 'input')
    writeFileSync(input, 'file')
    const cat = async (stdin: any) => Bun.spawn(['cat'], { stdin }).stdout.text()
    expect(await cat(Bun.file(input))).toBe('file')
    expect(await cat(new Response('response'))).toBe('response')
    expect(await cat(new Blob(['blob']))).toBe('blob')
    expect(await cat(new TextEncoder().encode('bytes'))).toBe('bytes')
    expect(await cat(new Response('stream').body)).toBe('stream')
  })

  test('large input and output', async () => {
    const child = Bun.spawn(['cat'], { stdin: 'pipe' })
    const start = performance.now()
    for (let i = 0; i < 64; i++) child.stdin.write(new Uint8Array(65536).fill(i))
    child.stdin.end()
    const bytes = await new Response(child.stdout).bytes()
    expect(bytes.length).toBe(64 * 65536)
    expect(bytes[bytes.length - 1]).toBe(63)
    // Waiting for a timer between blocks took 250 ms for each.
    expect(performance.now() - start).toBeLessThan(5000)
  })

  test('output nobody reads does not block the process', async () => {
    const child = Bun.spawn(['sh', '-c', 'head -c 3000000 /dev/zero'])
    expect(await child.exited).toBe(0)
    expect((await child.stdout.bytes()).length).toBe(3000000)
    expect(child.stdout).toBeInstanceOf(ReadableStream)
  })

  test('reports programs that cannot start', () => {
    expect(failure(() => Bun.spawn(['./missing', 'a']))).toMatchObject({
      code: 'ENOENT', errno: -2, path: './missing', syscall: 'posix_spawn', message: "ENOENT: no such file or directory, posix_spawn './missing'",
    })
    expect(failure(() => Bun.spawn(['no-such-program']))).toMatchObject({ code: 'ENOENT', message: 'Executable not found in $PATH: "no-such-program"' })
    expect(failure(() => Bun.spawn(['true'], { cwd: join(directory, 'nowhere') }))).toMatchObject({ code: 'ENOENT', path: 'true' })
    const plain = join(directory, 'plain')
    writeFileSync(plain, '')
    expect(failure(() => Bun.spawn([plain]))).toMatchObject({ code: 'EACCES', errno: -13 })
  })

  test('signals have the numbers of this system', async () => {
    const child = Bun.spawn(['sleep', '9'])
    child.kill('SIGUSR2')
    expect(await child.exited).toBe(128 + constants.signals.SIGUSR2)
    expect(child).toMatchObject({ signalCode: 'SIGUSR2', exitCode: null, killed: true })
    expect(() => child.kill('nope' as any)).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
  })

  test('timeout, abort, maxBuffer and disposal end the process', async () => {
    expect(await Bun.spawn(['sleep', '9'], { timeout: 50, killSignal: 'SIGINT' }).exited).toBe(130)
    const controller = new AbortController()
    const aborted = Bun.spawn(['sleep', '9'], { signal: controller.signal })
    controller.abort()
    expect(await aborted.exited).toBe(143)
    expect(await Bun.spawn(['yes'], { maxBuffer: 1000 }).exited).toBe(143)
    let kept: any
    {
      await using child = Bun.spawn(['sleep', '9'])
      kept = child
    }
    expect(kept.signalCode).toBe('SIGTERM')
  })

  test('a detached process still reports its exit code', async () => {
    expect(await Bun.spawn(['sh', '-c', 'exit 5'], { detached: true, stdio: ['ignore', 'ignore', 'ignore'] }).exited).toBe(5)
  })

  test('resource usage', async () => {
    const child = Bun.spawn(['true'])
    await child.exited
    const usage = child.resourceUsage()!
    expect(usage.maxRSS).toBeGreaterThan(0)
    expect(typeof usage.cpuTime.total).toBe('bigint')
  })
})

describe('node:child_process', () => {
  test('shell, argv0 and spawnargs', async () => {
    const shell = spawn('echo "a b" | cat', { shell: true })
    const output: Buffer[] = []
    shell.stdout.on('data', chunk => output.push(chunk))
    expect(await closed(shell)).toEqual([0, null])
    expect(String(Buffer.concat(output))).toBe('a b\n')
    expect(shell.spawnargs).toEqual(['/bin/sh', '-c', 'echo "a b" | cat'])
    const renamed = spawn('sh', ['-c', 'echo $0'], { argv0: 'other' })
    let name = ''
    for await (const chunk of renamed.stdout) name += chunk
    expect(name).toBe('other\n')
  })

  test('a missing program is an error event, not an exit', async () => {
    const child = spawn('./missing', ['x'])
    expect(child.pid).toBeUndefined()
    const seen: any[] = []
    child.on('exit', () => seen.push('exit'))
    child.on('error', (error: any) => seen.push(error.code, error.syscall, error.path, error.spawnargs))
    await closed(child)
    expect(seen).toEqual(['ENOENT', 'spawn ./missing', './missing', ['x']])
  })

  test('streams are real ones', async () => {
    const child = spawn('cat')
    child.stdout.setEncoding('utf8')
    child.stdin.write('é')
    child.stdin.end('!')
    let text = ''
    for await (const chunk of child.stdout) text += chunk
    expect(text).toBe('é!')
  })

  test('timeout and abort', async () => {
    const slow = spawn('sleep', ['9'], { timeout: 40 })
    expect(await closed(slow)).toEqual([null, 'SIGTERM'])
    expect(slow.killed).toBe(true)
    const controller = new AbortController()
    const child = spawn('sleep', ['9'], { signal: controller.signal })
    const error = new Promise<any>(resolve => child.on('error', resolve))
    controller.abort()
    expect(await error).toMatchObject({ name: 'AbortError', code: 'ABORT_ERR' })
  })

  test('exec and execFile failures', async () => {
    const failed = await promisify(exec)('echo o; echo e >&2; exit 3').catch(error => error)
    expect(failed).toMatchObject({ code: 3, killed: false, signal: null, cmd: 'echo o; echo e >&2; exit 3', stdout: 'o\n', stderr: 'e\n' })
    expect(failed.message).toBe('Command failed: echo o; echo e >&2; exit 3\ne\n')
    expect(await promisify(execFile)('echo', ['hi'])).toEqual({ stdout: 'hi\n', stderr: '' })
    const [error, text] = await new Promise<any[]>(resolve => execFile('sh', ['-c', 'yes | head -c 5000'], { maxBuffer: 100 }, (...result) => resolve(result)))
    expect(error.code).toBe('ERR_CHILD_PROCESS_STDIO_MAXBUFFER')
    expect(text.length).toBe(100)
  })

  test('arguments are checked', () => {
    expect(() => spawn('')).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_VALUE' }))
    expect(() => spawn('a\0b')).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_VALUE' }))
    expect(() => spawn('true', [], { timeout: -1 })).toThrow(expect.objectContaining({ code: 'ERR_OUT_OF_RANGE' }))
    expect(() => spawn('true', [], { killSignal: 'x' as any })).toThrow(expect.objectContaining({ code: 'ERR_UNKNOWN_SIGNAL' }))
  })
})
