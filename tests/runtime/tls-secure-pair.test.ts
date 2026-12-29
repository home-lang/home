// tls.createSecurePair, and the async context of tls.connect. Also holds on
// Node before 24, which removed createSecurePair.
import type { Duplex } from 'node:stream'
import { afterAll, expect, test } from 'bun:test'
import { AsyncLocalStorage } from 'node:async_hooks'
import { execFileSync } from 'node:child_process'
import { once } from 'node:events'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import * as tls from 'node:tls'

interface Pair { cleartext: tls.TLSSocket, encrypted: Duplex, on: (event: 'secure', listener: () => void) => void, destroy: () => void }
const { createSecurePair } = tls as unknown as { createSecurePair: (...args: unknown[]) => Pair }

const dir = mkdtempSync(join(tmpdir(), 'home-tls-pair-'))
execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '30', '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost', '-keyout', 'key.pem', '-out', 'cert.pem'], { cwd: dir, stdio: 'ignore' })
const key = readFileSync(join(dir, 'key.pem'))
const cert = readFileSync(join(dir, 'cert.pem'))
afterAll(() => rmSync(dir, { recursive: true, force: true }))

function pairs(): { server: Pair, client: Pair, onTheWire: Buffer[] } {
  const server = createSecurePair(tls.createSecureContext({ key, cert }), true)
  const client = createSecurePair(tls.createSecureContext({ ca: cert }), false)
  const onTheWire: Buffer[] = []
  client.encrypted.on('data', chunk => onTheWire.push(chunk))
  client.encrypted.pipe(server.encrypted).pipe(client.encrypted)
  return { server, client, onTheWire }
}

test('two secure pairs talk to each other, and only encrypted bytes pass between them', async () => {
  const { server, client, onTheWire } = pairs()
  await Promise.all([server, client].map(pair => new Promise<void>(resolve => pair.on('secure', resolve))))

  client.cleartext.write('a secret question')
  expect(String((await once(server.cleartext, 'data'))[0])).toBe('a secret question')
  server.cleartext.write('a secret answer')
  expect(String((await once(client.cleartext, 'data'))[0])).toBe('a secret answer')

  const wire = Buffer.concat(onTheWire)
  expect(wire[0]).toBe(22) // a handshake record
  expect(wire.includes('secret')).toBe(false)
  client.destroy()
  server.destroy()
})

test('destroying a secure pair destroys both of its streams', () => {
  const { server, client } = pairs()
  for (const pair of [server, client]) {
    pair.destroy()
    expect([pair.cleartext.destroyed, pair.encrypted.destroyed]).toEqual([true, true])
  }
})

test('the listeners of tls.connect keep the async context they were given in', async () => {
  const storage = new AsyncLocalStorage<string>()
  const server = tls.createServer({ key, cert }, socket => socket.end('bye'))
  await once(server.listen(0, '127.0.0.1'), 'listening')
  const { port } = server.address() as { port: number }
  const seen = await storage.run('request 7', () => new Promise<(string | undefined)[]>((resolve, reject) => {
    const stores: (string | undefined)[] = []
    const socket = tls.connect({ port, host: '127.0.0.1', servername: 'localhost', ca: cert }, () => stores.push(storage.getStore()))
    socket.on('data', () => stores.push(storage.getStore()))
    socket.on('close', () => resolve([...stores, storage.getStore()]))
    socket.on('error', reject)
  }))
  expect(seen).toEqual(['request 7', 'request 7', 'request 7'])
  server.close()
})
