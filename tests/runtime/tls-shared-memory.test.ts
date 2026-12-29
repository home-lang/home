// Small buffers share one block of memory. What goes out must be the part a buffer shows, never what lies next to it.
// The other end is openssl, which knows nothing of these buffers. Also holds on Bun.
import { expect, test } from 'bun:test'
import { spawn } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { createServer as createHttps } from 'node:https'
import type { AddressInfo } from 'node:net'
import { join } from 'node:path'
import * as tls from 'node:tls'

const fixtures = join(import.meta.dir, 'fixtures/https-localhost')

/** The same bytes, in the middle of memory that also holds something nobody may see. */
function amongOthers(value: string | Buffer): Buffer {
  const bytes = Buffer.from(value)
  const block = Buffer.from(new ArrayBuffer(bytes.length + 128)).fill('NEIGHBOUR ')
  block.set(bytes, 64)
  return block.subarray(64, 64 + bytes.length)
}

const cert = amongOthers(readFileSync(join(fixtures, 'openssl_localhost.crt')))
const key = amongOthers(readFileSync(join(fixtures, 'openssl_localhost.key')))

function openssl(port: number, input: string): Promise<string> {
  return new Promise((resolve) => {
    const child = spawn('openssl', ['s_client', '-quiet', '-connect', `127.0.0.1:${port}`, '-servername', 'localhost', '-CAfile', join(fixtures, 'openssl_localhost_ca.pem')], { stdio: ['pipe', 'pipe', 'ignore'] })
    let output = ''
    child.stdout.on('data', chunk => output += chunk)
    child.on('close', () => resolve(output))
    child.stdin.write(input)
  })
}

const listening = (server: { listen: (port: number, host: string, done: () => void) => unknown, address: () => unknown }) =>
  new Promise<number>(resolve => server.listen(0, '127.0.0.1', () => resolve((server.address() as AddressInfo).port)))

test('a tls socket', async () => {
  const seen: string[] = []
  const server = tls.createServer({ cert, key }, (socket) => {
    socket.on('error', () => {}).once('data', (chunk) => {
      seen.push(chunk.toString())
      socket.write(amongOthers('one,'))
      socket.write(Buffer.from('two,'))
      socket.write(new Uint8Array(amongOthers('three,').buffer, 64, 6))
      socket.end(amongOthers('four'))
    })
  })
  const output = await openssl(await listening(server), 'question\n')
  server.close()
  expect(seen).toEqual(['question\n'])
  expect(output).toBe('one,two,three,four')
})

test('an https response', async () => {
  const server = createHttps({ cert, key }, (_, response) => {
    response.setHeader('Content-Length', 11)
    response.write(amongOthers('hello '))
    response.end(amongOthers('world'))
  })
  const output = await openssl(await listening(server), 'GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')
  server.close()
  expect(output.split('\r\n\r\n')[1]).toBe('hello world')
  expect(output).not.toContain('NEIGHBOUR')
})

test('a Bun.serve response', async () => {
  using server = Bun.serve({ port: 0, hostname: '127.0.0.1', tls: { cert, key }, fetch: () => new Response(amongOthers('hello world')) })
  const output = await openssl(server.port!, 'GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')
  expect(output.split('\r\n\r\n')[1]).toBe('hello world')
  expect(output).not.toContain('NEIGHBOUR')
})
