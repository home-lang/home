import { expect, test } from 'bun:test'

function run(source: string) {
  const { stdout, stderr, exitCode } = Bun.spawnSync({ cmd: [process.execPath, '-e', source], stdout: 'pipe', stderr: 'pipe' })
  return { stdout: stdout.toString().trim(), stderr: stderr.toString(), exitCode }
}
const report = `process.on('uncaughtException', (error) => { console.log('caught', error.message); process.exit(3) });`

test('an error thrown in queueMicrotask is an uncaught exception', () => {
  expect(run(`${report} queueMicrotask(() => { throw new Error('job') }); setTimeout(() => console.log('missed'), 200)`)).toMatchObject({ stdout: 'caught job', exitCode: 3 })
  expect(run(`${report} setTimeout(() => queueMicrotask(() => { throw new Error('job') }), 1); setTimeout(() => console.log('missed'), 200)`)).toMatchObject({ stdout: 'caught job', exitCode: 3 })
})

test('without a handler it ends the process', () => {
  const { stdout, stderr, exitCode } = run(`queueMicrotask(() => { throw new Error('fatal job') }); setTimeout(() => console.log('missed'), 200)`)
  expect(stdout).toBe('')
  expect(stderr).toContain('fatal job')
  expect(exitCode).toBe(1)
})

test('an error thrown in a socket handler is an uncaught exception', () => {
  expect(run(`${report}
    const net = require('net')
    const server = net.createServer((socket) => socket.end('x')).listen(0, () => {
      net.connect(server.address().port).on('data', () => { throw new Error('handler') })
    })
    setTimeout(() => { console.log('missed'); process.exit(0) }, 2000)`)).toMatchObject({ stdout: 'caught handler', exitCode: 3 })
})

test('queueMicrotask rejects anything but a function', () => {
  expect(() => queueMicrotask(1 as never)).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
  expect(queueMicrotask.length).toBe(1)
})
