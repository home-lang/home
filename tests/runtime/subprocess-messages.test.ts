import { afterAll, describe, expect, test } from 'bun:test'
import { fork, spawn } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const directory = mkdtempSync(join(tmpdir(), 'home-messages-'))
afterAll(() => rmSync(directory, { recursive: true, force: true }))
const file = (name: string, source: string) => {
  const path = join(directory, name)
  writeFileSync(path, source)
  return path
}
const echo = file('echo.mjs', `
process.on('message', message => {
  process.send({ got: message });
  if (message === 'bye') process.disconnect();
});
`)
const quiet = { stdio: ['ignore', 'pipe', 'inherit'] as ['ignore', 'pipe', 'inherit'] }

describe.each(['json', 'advanced'] as const)('Bun.spawn messages, %s', (serialization) => {
  test('travel both ways, in order, with the process as second argument', async () => {
    const received: unknown[] = []
    const closed = Promise.withResolvers<void>()
    const child = Bun.spawn([process.execPath, echo], {
      ...quiet,
      serialization,
      ipc(message, sender) {
        expect(sender).toBe(child)
        received.push(message)
      },
      onDisconnect: () => closed.resolve(),
    })
    expect(child.connected).toBe(true)
    for (const message of [{ a: [1, 'é😀'] }, 5, null, 'bye']) expect(child.send(message)).toBe(true)
    await closed.promise
    expect(received).toEqual([{ got: { a: [1, 'é😀'] } }, { got: 5 }, { got: null }, { got: 'bye' }])
    expect(await child.exited).toBe(0)
    expect(child.connected).toBe(false)
  })

  test('larger than a socket buffer', async () => {
    const large = 'x'.repeat(1_000_000)
    const { promise, resolve } = Promise.withResolvers<any>()
    const child = Bun.spawn([process.execPath, echo], { ...quiet, serialization, ipc: resolve })
    child.send(large)
    expect((await promise).got.length).toBe(large.length)
    child.disconnect()
    expect(await child.exited).toBe(0)
  })
})

test('structured values survive in advanced mode', async () => {
  const { promise, resolve } = Promise.withResolvers<any>()
  const child = Bun.spawn([process.execPath, echo], { ...quiet, ipc: resolve })
  child.send({ map: new Map([[1, 2]]), date: new Date(0) })
  const { got } = await promise
  expect(got.map).toEqual(new Map([[1, 2]]))
  expect(got.date).toEqual(new Date(0))
  child.disconnect()
  await child.exited
})

test('messages that cannot be sent', async () => {
  const child = Bun.spawn([process.execPath, echo], { ...quiet, ipc() {} })
  expect(() => (child as any).send()).toThrow(expect.objectContaining({ code: 'ERR_MISSING_ARGS' }))
  expect(() => (child as any).send(1n)).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
  child.disconnect()
  await child.exited
  expect(() => child.send('late')).toThrow(expect.objectContaining({ code: 'ERR_IPC_CHANNEL_CLOSED' }))
  const plain = Bun.spawn(['true'])
  expect(() => plain.send(1)).toThrow(expect.objectContaining({ code: 'ERR_IPC_CHANNEL_CLOSED' }))
  await plain.exited
})

test('fork: events and callbacks', async () => {
  const child = fork(echo)
  const events: string[] = []
  const messages: unknown[] = []
  for (const name of ['spawn', 'disconnect', 'exit', 'close']) child.on(name, () => events.push(name))
  child.on('message', message => messages.push(message))
  const sent = new Promise(resolve => child.send('hi', resolve))
  child.send('bye')
  await new Promise(resolve => child.on('close', resolve))
  expect(await sent).toBeNull()
  expect(messages).toEqual([{ got: 'hi' }, { got: 'bye' }])
  expect(events).toEqual(['spawn', 'disconnect', 'exit', 'close'])
  expect(child.connected).toBe(false)
  const failure = await new Promise<any>(resolve => expect(child.send('x', resolve)).toBe(false))
  expect(failure.code).toBe('ERR_IPC_CHANNEL_CLOSED')
})

test('spawn needs exactly one channel', async () => {
  expect(() => fork(echo, { stdio: ['ignore', 'inherit', 'inherit'] })).toThrow(expect.objectContaining({ code: 'ERR_CHILD_PROCESS_IPC_REQUIRED' }))
  expect(() => spawn('true', { stdio: ['ignore', 'ignore', 'ignore', 'ipc', 'ipc'] })).toThrow(expect.objectContaining({ code: 'ERR_IPC_ONE_PIPE' }))
})

test('a listener keeps the child running until the channel closes, nothing else does', async () => {
  const idle = file('idle.mjs', `console.log(typeof process.send, process.connected);`)
  const child = Bun.spawn([process.execPath, idle], { ...quiet, ipc() {} })
  expect(await child.stdout.text()).toBe('function true\n')
  expect(await child.exited).toBe(0)
  const waiting = Bun.spawn([process.execPath, echo], { ...quiet, ipc() {} })
  expect(await Promise.race([waiting.exited, Bun.sleep(300).then(() => 'running')])).toBe('running')
  waiting.disconnect()
  expect(await waiting.exited).toBe(0)
})

test('without a channel there is nothing to send with', async () => {
  const child = Bun.spawn([process.execPath, '-e', 'console.log(typeof process.send, process.connected, process.env.NODE_CHANNEL_FD)'])
  expect(await child.stdout.text()).toBe('undefined false undefined\n')
})

test('a package script inherits the channel', async () => {
  file('package.json', JSON.stringify({ scripts: { hello: `${process.execPath} -e 'process.send("hello")'` } }))
  const { promise, resolve } = Promise.withResolvers<unknown>()
  const child = Bun.spawn([process.execPath, 'run', 'hello'], { cwd: directory, stdio: ['ignore', 'ignore', 'ignore'], ipc: resolve })
  await child.exited
  expect(await promise).toBe('hello')
})

test('a length that overflows does not break the receiver', async () => {
  const child = Bun.spawn([process.execPath, '-e', 'require("fs").writeSync(3, Buffer.from([2, 0xfb, 0xff, 0xff, 0xff]))'], {
    ...quiet, serialization: 'advanced', ipc() { throw new Error('unexpected message') },
  })
  expect(await child.exited).toBe(0)
})
