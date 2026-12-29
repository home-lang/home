// How HTTP/2 connections end. Also holds on Node.
import { expect, test } from 'bun:test'
import * as http2 from 'node:http2'
import type { AddressInfo, Socket } from 'node:net'
import { connect, createServer } from 'node:net'

const listening = (server: http2.Http2Server) =>
  new Promise<number>(resolve => server.listen(0, '127.0.0.1', () => resolve((server.address() as AddressInfo).port)))
const frame = (type: number, payload: number[]) => Buffer.from([0, 0, payload.length, type, 0, 0, 0, 0, 0, ...payload])
const goaway = (lastStream: number) => frame(7, [0, 0, 0, lastStream, 0, 0, 0, 0])

test('a client that is destroyed says goodbye, and that is no error', async () => {
  const events: string[] = []
  const server = http2.createServer()
  const over = new Promise<void>((resolve) => {
    server.on('session', session => session
      .on('goaway', code => events.push(`goaway ${code}`))
      .on('error', error => events.push(`error ${(error as Error).message}`))
      .on('close', () => resolve()))
  })
  server.on('stream', (stream) => {
    stream.on('error', error => events.push(`stream error ${error.message}`))
    stream.respond({ ':status': 200 })
    stream.write('a')
  })
  const client = http2.connect(`http://127.0.0.1:${await listening(server)}`)
  client.request().on('error', () => {}).on('data', () => client.destroy())
  await over
  server.close()
  expect(events).toEqual(['goaway 0'])
})

test('a request ends when its server says goodbye without an answer', async () => {
  const server = http2.createServer()
  server.on('stream', stream => stream.session!.destroy())
  const client = http2.connect(`http://127.0.0.1:${await listening(server)}`)
  const events: string[] = []
  const request = client.request()
  request.resume().on('end', () => events.push('end')).on('error', error => events.push(error.message))
  await new Promise(resolve => request.on('close', resolve))
  client.destroy()
  server.close()
  expect(events).toEqual(['end'])
})

test('a request also ends when the connection breaks after the goodbye', async () => {
  const sockets: Socket[] = []
  const server = createServer(socket => sockets.push(socket.on('error', () => {})))
  const port = await new Promise<number>(resolve => server.listen(0, '127.0.0.1', () => resolve((server.address() as AddressInfo).port)))
  const client = http2.connect(`http://127.0.0.1:${port}`)
  const events: string[] = []
  client.on('goaway', () => sockets[0].resetAndDestroy()).on('error', error => events.push(`session ${error.message}`))
  const request = client.request()
  request.resume().on('end', () => events.push('end')).on('error', error => events.push(error.message))
  client.on('connect', () => sockets[0].write(Buffer.concat([frame(4, []), goaway(1)])))
  await new Promise(resolve => request.on('close', resolve))
  client.destroy()
  server.close()
  expect(events).toEqual(['end'])
})

test('a goodbye that names a stream nobody can have is refused', async () => {
  const server = http2.createServer()
  const failed = new Promise<NodeJS.ErrnoException>(resolve => server.on('sessionError', resolve))
  const socket = connect(await listening(server), '127.0.0.1').on('error', () => {})
  socket.write(Buffer.concat([Buffer.from('PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'), frame(4, []), goaway(1)]))
  const error = await failed
  socket.destroy()
  server.close()
  expect(error.message).toBe('Protocol error')
})
