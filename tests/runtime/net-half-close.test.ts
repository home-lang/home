import { expect, test } from 'bun:test'
import { once } from 'node:events'
import net from 'node:net'

async function listen(onSocket: (socket: net.Socket) => void) {
  const server = net.createServer(onSocket).listen(0, '127.0.0.1')
  await once(server, 'listening')
  return { server, port: (server.address() as net.AddressInfo).port }
}

test('a reply larger than the send buffer survives the client half-closing', async () => {
  const reply = Buffer.alloc(8 * 1024 * 1024, 'r')
  const { server, port } = await listen((socket) => socket.end(reply))
  for (let round = 0; round < 5; round++) {
    const client = net.connect(port, '127.0.0.1')
    let received = 0
    client.on('data', (chunk) => { received += chunk.length })
    client.end()
    await once(client, 'close')
    expect(received).toBe(reply.length)
  }
  server.close()
})

test('net.connect applies allowHalfOpen', async () => {
  let got = ''
  const { server, port } = await listen((socket) => {
    socket.on('data', (chunk) => { got += chunk }).on('end', () => socket.end())
    // The client that is destroyed at once resets its connection.
    socket.on('error', () => {}).write('first')
  })
  const client = net.connect({ port, host: '127.0.0.1', allowHalfOpen: true })
  expect(client.allowHalfOpen).toBe(true)
  expect(net.connect({ port, host: '127.0.0.1' }).on('error', () => {}).destroy().allowHalfOpen).toBe(false)
  client.once('data', () => client.end('after'))
  await once(client, 'close')
  expect(got).toBe('after')
  server.close()
})

test('a socket that ended before the peer still closes', async () => {
  const { server, port } = await listen((socket) => { socket.resume(); socket.on('end', () => socket.end('bye')) })
  for (const allowHalfOpen of [true, false]) {
    const client = net.connect({ port, host: '127.0.0.1', allowHalfOpen })
    client.resume()
    client.end('hello')
    await once(client, 'close')
    expect(client.destroyed).toBe(true)
  }
  server.close()
})

test('a paused socket with data waiting does not keep the CPU busy', async () => {
  const { server, port } = await listen((socket) => { socket.on('error', () => {}).write('waiting') })
  const client = net.connect(port, '127.0.0.1')
  client.pause()
  await once(client, 'connect')
  await Bun.sleep(50)
  const before = process.cpuUsage()
  await Bun.sleep(500)
  const { user, system } = process.cpuUsage(before)
  expect(user + system).toBeLessThan(250_000)
  client.destroy()
  server.close()
})
