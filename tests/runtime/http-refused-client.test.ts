// A client that is turned away and goes on talking must not keep the server busy. Also holds on Node and Bun.
import { expect, test } from 'bun:test'
import { createServer } from 'node:http'
import type { AddressInfo } from 'node:net'
import { connect } from 'node:net'

const sleep = (ms: number) => new Promise(resolve => setTimeout(resolve, ms))

async function talk(server: ReturnType<typeof createServer>, parts: string[]) {
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', () => resolve()))
  const socket = connect((server.address() as AddressInfo).port, '127.0.0.1')
  let text = ''
  let errors = 0
  socket.on('data', chunk => text += chunk).on('error', () => {})
  server.on('connection', connection => connection.on('close', () => {}).prependListener('error', () => errors++))
  await new Promise(resolve => socket.on('connect', resolve))
  const before = process.cpuUsage()
  for (const part of parts) {
    if (!socket.destroyed) socket.write(part)
    await sleep(3)
  }
  await sleep(200)
  const { user, system } = process.cpuUsage(before)
  socket.destroy()
  server.close()
  return { text, errors, busy: (user + system) / 1000 }
}

const request = ['POST / HTTP/1.1\r\n', 'Host: localhost\r\n', 'Content-Length: 5\r\n\r\n', 'he', 'llo']

test('after too many requests', async () => {
  const server = createServer((_, response) => { response.end('fine') })
  server.maxRequestsPerSocket = 2
  const { text, busy } = await talk(server, [[...request, ...request, ...request].join(''), ...request, '\r\n\r\n', 'more\r\n\r\n'])
  expect(text.match(/HTTP\/1\.1 \d+/g)).toEqual(['HTTP/1.1 200', 'HTTP/1.1 200', 'HTTP/1.1 503'])
  expect(busy).toBeLessThan(250)
})

test('after a request that makes no sense', async () => {
  const { text, errors, busy } = await talk(createServer(() => {}), ['no request\r\n\r\n', 'more\r\n\r\n', ...request, 'and more\r\n\r\n'])
  expect(text.match(/HTTP\/1\.1 \d+/g)).toEqual(['HTTP/1.1 400'])
  expect(errors).toBeLessThan(5)
  expect(busy).toBeLessThan(250)
})
