// Header fields go over HTTP/2 as RFC 7541 has them, for others than Home to read them too. Also holds on Bun.
import type { AddressInfo, Server, Socket } from 'node:net'
import { afterEach, expect, test } from 'bun:test'
import { Buffer } from 'node:buffer'
import { connect as connectHttp2, createServer as createHttp2Server } from 'node:http2'
import { connect, createServer } from 'node:net'

const open: Array<{ close?: () => void, destroy?: () => void }> = []
afterEach(() => { for (const one of open.splice(0)) (one.destroy ?? one.close)?.call(one) })

function frame(type: number, flags: number, stream: number, payload: Uint8Array = new Uint8Array(0)): Buffer {
  const head = Buffer.alloc(9)
  head.writeUIntBE(payload.length, 0, 3)
  head[3] = type
  head[4] = flags
  head.writeUInt32BE(stream, 5)
  return Buffer.concat([head, payload])
}
function* frames(bytes: Buffer): Generator<{ type: number, stream: number, payload: Buffer }> {
  for (let at = 0; at + 9 <= bytes.length;) {
    const size = bytes.readUIntBE(at, 3)
    if (at + 9 + size > bytes.length) return
    yield { type: bytes[at + 3], stream: bytes.readUInt32BE(at + 5), payload: bytes.subarray(at + 9, at + 9 + size) }
    at += 9 + size
  }
}
const listen = (server: Server | ReturnType<typeof createHttp2Server>) => new Promise<number>(resolve => server.listen(0, '127.0.0.1', () => resolve((server.address() as AddressInfo).port)))
const HEADERS = 1
const SETTINGS = 4

/** The requests of RFC 7541, C.3 and C.4: the second and the third refer to what the ones before left in the table. */
const requests = {
  plain: ['828684410f7777772e6578616d706c652e636f6d', '828684be58086e6f2d6361636865', '828785bf400a637573746f6d2d6b65790c637573746f6d2d76616c7565'],
  huffman: ['828684418cf1e3c2e5f23a6ba0ab90f4ff', '828684be5886a8eb10649cbf', '828785bf408825a849e95ba97d7f8925a849e95bb8e8b4bf'],
}

test.each(['plain', 'huffman'] as const)('a server reads the requests of the standard, %s', async (kind) => {
  const seen: Array<Record<string, unknown>> = []
  const server = createHttp2Server()
  open.push(server)
  const all = new Promise<void>((resolve) => {
    server.on('stream', (stream, headers) => {
      seen.push({ ...headers })
      stream.respond({ ':status': 204 }, { endStream: true })
      if (seen.length === 3) resolve()
    })
  })
  const socket = connect(await listen(server), '127.0.0.1')
  open.push(socket)
  socket.on('error', () => {})
  socket.write(Buffer.concat([Buffer.from('PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'), frame(SETTINGS, 0, 0), ...requests[kind].map((hex, i) => frame(HEADERS, 5, 1 + 2 * i, Buffer.from(hex, 'hex')))]))
  await all
  expect(seen[0]).toMatchObject({ ':method': 'GET', ':scheme': 'http', ':path': '/', ':authority': 'www.example.com' })
  expect(seen[1]).toMatchObject({ ':path': '/', ':authority': 'www.example.com', 'cache-control': 'no-cache' })
  expect(seen[2]).toMatchObject({ ':scheme': 'https', ':path': '/index.html', ':authority': 'www.example.com', 'custom-key': 'custom-value' })
})

test('a client writes its request for anyone to read', async () => {
  let peer: Socket | undefined
  let bytes = Buffer.alloc(0)
  const asked = new Promise<Buffer>((resolve) => {
    const server = createServer((socket) => {
      peer = socket
      open.push(socket)
      socket.on('error', () => {})
      socket.write(frame(SETTINGS, 0, 0))
      socket.on('data', (chunk) => {
        bytes = Buffer.concat([bytes, chunk])
        for (const { type, payload } of frames(bytes.subarray(24))) if (type === HEADERS) resolve(Buffer.from(payload))
      })
    })
    open.push(server)
    void listen(server).then((port) => {
      const session = connectHttp2(`http://127.0.0.1:${port}`)
      open.push(session)
      session.on('error', () => {})
      const request = session.request({ ':path': '/', 'authorization': 'secret' }, { endStream: true })
      request.on('error', () => {})
      request.on('response', headers => answered(headers))
    })
  })
  let answered: (headers: Record<string, unknown>) => void
  const answer = new Promise<Record<string, unknown>>((resolve) => { answered = resolve })
  const block = await asked
  // The fields of a request that the static table has whole: GET and /.
  expect([...block]).toContain(0x82)
  expect([...block]).toContain(0x84)
  expect(block.toString('latin1')).not.toContain(':method')
  // Status 200 out of the table, and a name that is written out.
  peer!.write(frame(HEADERS, 5, 1, Buffer.concat([Buffer.from([0x88, 0x00, 5]), Buffer.from('x-one'), Buffer.from([3]), Buffer.from('two')])))
  expect(await answer).toMatchObject({ ':status': 200, 'x-one': 'two' })
})
