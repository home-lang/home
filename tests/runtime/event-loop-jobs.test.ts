import { expect, test } from 'bun:test'
import { connect, createServer } from 'node:net'

test('setImmediate runs the promise jobs of one callback before the next', async () => {
  const order: string[] = []
  const callback = (name: string) => () => {
    order.push(name)
    queueMicrotask(() => order.push(`${name} job`))
    process.nextTick(() => order.push(`${name} tick`))
  }
  setImmediate(callback('a'))
  const dropped = setImmediate(callback('dropped'))
  setImmediate(() => {
    callback('b')()
    setImmediate(callback('d'))
  })
  setImmediate(callback('c'))
  clearImmediate(dropped)
  await Bun.sleep(50)
  expect(order).toEqual(['a', 'b', 'c', 'd'].flatMap(name => [name, `${name} tick`, `${name} job`]))
})

test('sockets run the promise jobs of one before reading the next', async () => {
  const order: string[] = []
  const server = createServer(socket => socket.on('data', (data) => {
    order.push(`${data}`)
    void Promise.resolve().then(() => undefined).then(() => order.push(`${data} job`))
  }))
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  const { port } = server.address() as { port: number }
  const clients = await Promise.all(['a', 'b', 'c'].map(() => new Promise<ReturnType<typeof connect>>((resolve) => {
    const socket = connect(port, '127.0.0.1', () => resolve(socket))
  })))
  await Bun.sleep(50)
  clients.forEach((socket, index) => socket.write('abc'[index]!))
  await Bun.sleep(100)
  expect(order).toHaveLength(6)
  for (let index = 0; index < 6; index += 2) expect(order[index + 1]).toBe(`${order[index]} job`)
  clients.forEach(socket => socket.destroy())
  server.close()
})

test('a socket delivers everything sent to it, in order', async () => {
  const sent = new Uint8Array(3_000_000).map((_, index) => index * 7 + (index >> 16))
  const server = createServer(socket => socket.end(sent))
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  const parts: Buffer[] = []
  await new Promise<void>((resolve, reject) => {
    const socket = connect((server.address() as { port: number }).port, '127.0.0.1')
    // A pause between parts must not lose what was already waiting.
    socket.on('data', (data) => {
      parts.push(data)
      if (parts.length % 5 === 0) {
        socket.pause()
        setTimeout(() => socket.resume(), 1)
      }
    })
    socket.on('end', resolve)
    socket.on('error', reject)
  })
  server.close()
  expect(Buffer.concat(parts).equals(Buffer.from(sent))).toBe(true)
})
