// Bun.serve, Bun.listen and WebSockets over TLS, against `openssl s_client` where it matters, so that the runtime is
// not tested against itself. Also holds on Bun.
import { afterAll, describe, expect, test } from 'bun:test'
import { spawn } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { request } from 'node:https'
import { connect as connectTcp, createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import * as tls from 'node:tls'

const fixtures = join(import.meta.dir, 'fixtures/https-localhost')
const ca = readFileSync(join(fixtures, 'openssl_localhost_ca.pem'), 'utf8')
const cert = readFileSync(join(fixtures, 'openssl_localhost.crt'), 'utf8')
const key = readFileSync(join(fixtures, 'openssl_localhost.key'), 'utf8')
const other = readFileSync(join(import.meta.dir, 'fixtures/tls/server.pem'), 'utf8')
const clientCa = readFileSync(join(import.meta.dir, 'fixtures/tls/ca.pem'), 'utf8')
const client = readFileSync(join(import.meta.dir, 'fixtures/tls/trusted.pem'), 'utf8')
const dir = mkdtempSync(join(tmpdir(), 'home-serve-tls-'))
afterAll(() => rmSync(dir, { recursive: true, force: true }))

function openssl(args: string[], input: string): Promise<string> {
  return new Promise((resolve) => {
    const child = spawn('openssl', ['s_client', '-ign_eof', ...args], { stdio: ['pipe', 'pipe', 'pipe'] })
    let output = ''
    child.stdout.on('data', chunk => output += chunk)
    child.stderr.on('data', chunk => output += chunk)
    child.on('close', () => resolve(output))
    child.stdin.write(input)
  })
}

/** What goes over the wire in both directions between a client and `port`. */
async function tapped(port: number, use: (port: number) => Promise<void>): Promise<string> {
  let wire = ''
  const proxy = createServer((client) => {
    const server = connectTcp(port, '127.0.0.1')
    client.on('error', () => server.destroy()).on('close', () => server.destroy())
    server.on('error', () => client.destroy()).on('close', () => client.destroy())
    client.on('data', (chunk) => { wire += chunk.toString('latin1'); server.write(chunk) })
    server.on('data', (chunk) => { wire += chunk.toString('latin1'); client.write(chunk) })
  })
  await new Promise<void>(resolve => proxy.listen(0, '127.0.0.1', () => resolve()))
  try { await use((proxy.address() as { port: number }).port) }
  finally { proxy.close() }
  return wire
}

describe('Bun.serve with tls', () => {
  test('is encrypted, for clients of others too', async () => {
    using server = Bun.serve({ port: 0, hostname: '127.0.0.1', tls: { cert, key }, fetch: req => new Response(`secret of ${req.url}`) })
    expect(server.url.protocol).toBe('https:')
    const wire = await tapped(server.port!, async (port) => {
      const output = await openssl(['-connect', `127.0.0.1:${port}`, '-servername', 'localhost', '-CAfile', join(fixtures, 'openssl_localhost_ca.pem')], 'GET /path HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')
      expect(output).toContain('Verify return code: 0 (ok)')
      expect(output).toContain('secret of https://localhost/path')
    })
    expect(wire.length).toBeGreaterThan(1000)
    expect(wire).not.toContain('secret')
    expect(wire).not.toContain('GET ')
  })

  test('answers fetch when it is trusted, and only then', async () => {
    using server = Bun.serve({ port: 0, tls: { cert, key }, fetch: async req => new Response(`${req.method} ${await req.text()}`) })
    const url = `https://localhost:${server.port}/`
    const response = await fetch(url, { method: 'POST', body: 'hello', tls: { ca } })
    expect(await response.text()).toBe('POST hello')
    expect(await (await fetch(url, { tls: { rejectUnauthorized: false } })).text()).toBe('GET ')
    expect(fetch(url)).rejects.toThrow()
    expect(fetch(url, { tls: { ca, checkServerIdentity: () => new Error('not that one') } })).rejects.toThrow('not that one')
    const plain = await new Promise<string>((resolve) => {
      let text = ''
      const socket = connectTcp(server.port!, 'localhost', () => socket.write('GET / HTTP/1.1\r\nHost: localhost\r\n\r\n'))
      socket.on('data', chunk => text += chunk).on('close', () => resolve(text)).on('error', () => {})
    })
    expect(plain).not.toContain('HTTP/1.1 200')
  })

  test('carries bodies of many records whole, in both directions', async () => {
    const big = Buffer.alloc(9_000_000, 'a record of it all, ')
    using server = Bun.serve({
      port: 0,
      tls: { cert, key },
      async fetch(req) {
        const body = Buffer.from(await req.arrayBuffer())
        return new URL(req.url).pathname === '/stream'
          ? new Response(new ReadableStream({
              async start(controller) {
                for (let i = 0; i < body.length; i += 1_000_000) {
                  controller.enqueue(body.subarray(i, i + 1_000_000))
                  await Bun.sleep(1)
                }
                controller.close()
              },
            }))
          : new Response(body)
      },
    })
    for (const path of ['/', '/stream']) {
      const response = await fetch(`https://localhost:${server.port}${path}`, { method: 'POST', body: big, tls: { ca } })
      expect(Buffer.from(await response.arrayBuffer()).equals(big)).toBe(true)
    }
  })

  test('keeps a connection for further requests, also when they come at once', async () => {
    using server = Bun.serve({ port: 0, tls: { cert, key }, fetch: req => new Response(`<${new URL(req.url).pathname}>`) })
    let text = ''
    const socket = tls.connect({ host: 'localhost', port: server.port, ca })
    socket.on('data', chunk => text += chunk)
    const until = async (part: string) => { while (!text.includes(part)) await Bun.sleep(5) }
    socket.write('GET /1 HTTP/1.1\r\nHost: localhost\r\n\r\n')
    await until('</1>')
    socket.write(['/2', '/3', '/4'].map(path => `GET ${path} HTTP/1.1\r\nHost: localhost\r\n\r\n`).join(''))
    await until('</4>')
    expect(text.match(/<\/\d>/g)).toEqual(['</1>', '</2>', '</3>', '</4>'])
    socket.destroy()
  })

  test('does not take a body that was cut off for all of it', async () => {
    const bodies: string[] = []
    using server = Bun.serve({
      port: 0,
      tls: { cert, key },
      async fetch(req) {
        try { bodies.push(await req.text()) } catch {}
        return new Response('')
      },
    })
    await new Promise<void>((resolve) => {
      const req = request({ host: 'localhost', port: server.port, ca, method: 'POST', headers: { 'content-length': 100 } })
      req.on('error', () => {}).on('close', () => resolve())
      req.write('only a part')
      setTimeout(() => req.destroy(), 100)
    })
    expect(await (await fetch(`https://localhost:${server.port}/`, { method: 'POST', body: 'all', tls: { ca } })).text()).toBe('')
    await Bun.sleep(50)
    expect(bodies).toEqual(['all'])
  })

  test('has a certificate for each name', async () => {
    const [otherKey, otherCert] = [other.slice(other.indexOf('-----BEGIN PRIVATE')), other]
    using server = Bun.serve({
      port: 0,
      tls: [{ cert, key }, { serverName: 'other.test', cert: otherCert, key: otherKey }],
      fetch: () => new Response('ok'),
    })
    const subject = (servername: string) => new Promise<string>((resolve, reject) => {
      const socket = tls.connect({ host: 'localhost', port: server.port, servername, rejectUnauthorized: false }, () => {
        resolve(socket.getPeerCertificate().fingerprint256)
        socket.destroy()
      }).on('error', reject)
    })
    const [first, second, unknown] = [await subject('localhost'), await subject('other.test'), await subject('unknown.test')]
    expect(second).not.toBe(first)
    expect(unknown).toBe(first)
  })

  test('turns away who has no certificate, if it asks for one', async () => {
    let served = 0
    using server = Bun.serve({ port: 0, tls: { cert, key, ca: clientCa, requestCert: true, rejectUnauthorized: true }, fetch: () => { served++; return new Response('ok') } })
    const url = `https://localhost:${server.port}/`
    let failed = false
    try { await (await fetch(url, { tls: { ca } })).text() } catch { failed = true }
    expect(failed).toBe(true)
    expect(served).toBe(0)
    expect(await (await fetch(url, { tls: { ca, cert: client, key: client } })).text()).toBe('ok')
  })

  test('refuses a key that is none', () => {
    expect(() => Bun.serve({ port: 0, tls: { cert, key: 'nothing' }, fetch: () => new Response('') })).toThrow()
  })

  test('upgrades to WebSockets', async () => {
    using server = Bun.serve({
      port: 0,
      hostname: '127.0.0.1',
      tls: { cert, key },
      fetch(req, self) { return self.upgrade(req) ? undefined : new Response('no', { status: 400 }) },
      websocket: { message(ws, message) { ws.send(`secret ${message}`) } },
    })
    const wire = await tapped(server.port!, async (port) => {
      const socket = new WebSocket(`wss://localhost:${port}/`, { tls: { ca } } as never)
      const answers: string[] = []
      await new Promise<void>((resolve, reject) => {
        socket.onopen = () => { socket.send('one'); socket.send('x'.repeat(200_000)) }
        socket.onerror = () => reject(new Error('no WebSocket'))
        socket.onmessage = ({ data }) => { if (answers.push(data) === 2) resolve() }
      })
      expect(answers).toEqual(['secret one', `secret ${'x'.repeat(200_000)}`])
      socket.close()
    })
    expect(wire).not.toContain('secret')
    expect(wire.toLowerCase()).not.toContain('upgrade')
  })

  test('works over a Unix socket', async () => {
    const unix = join(dir, 'serve.sock')
    using _server = Bun.serve({ unix, tls: { cert, key }, fetch: () => new Response('ok') })
    const text = await new Promise<string>((resolve, reject) => {
      let read = ''
      const socket = tls.connect({ path: unix, ca, servername: 'localhost' }, () => socket.write('GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n'))
      socket.on('data', chunk => read += chunk).on('end', () => resolve(read)).on('error', reject)
    })
    expect(text).toStartWith('HTTP/1.1 200 OK')
    expect(text).toEndWith('ok')
  })
})

describe('fetch with tls', () => {
  test('follows redirects, and unpacks what comes', async () => {
    using server = Bun.serve({
      port: 0,
      tls: { cert, key },
      fetch(req) {
        const { pathname } = new URL(req.url)
        if (pathname === '/from') return new Response(null, { status: 302, headers: { location: '/to' } })
        return new Response(Bun.gzipSync(Buffer.from(`${req.method} ${pathname}`)), { headers: { 'content-encoding': 'gzip' } })
      },
    })
    const url = `https://localhost:${server.port}/from`
    const response = await fetch(url, { method: 'POST', body: 'x', tls: { ca } })
    expect(response.redirected).toBe(true)
    expect(response.url).toBe(url.replace('from', 'to'))
    expect(await response.text()).toBe('GET /to')
    expect((await fetch(url, { redirect: 'manual', tls: { ca } })).status).toBe(302)
    expect(fetch(url, { redirect: 'error', tls: { ca } })).rejects.toThrow()
  })

  test('gives a body as it comes, and stops on abort', async () => {
    let go!: () => void
    using server = Bun.serve({
      port: 0,
      tls: { cert, key },
      fetch: () => new Response(new ReadableStream({
        async start(controller) {
          controller.enqueue('first')
          await new Promise<void>(resolve => go = resolve)
          try { controller.enqueue('second') } catch {}
        },
      })),
    })
    const abort = new AbortController()
    const response = await fetch(`https://localhost:${server.port}/`, { tls: { ca }, signal: abort.signal })
    const reader = response.body!.getReader()
    expect(Buffer.from((await reader.read()).value!).toString()).toBe('first')
    go()
    expect(Buffer.from((await reader.read()).value!).toString()).toBe('second')
    abort.abort()
    let failed = false
    try { while (!(await reader.read()).done); } catch { failed = true }
    expect(failed).toBe(true)
  })
})

test('Bun.listen and Bun.connect are encrypted', async () => {
  const got: string[] = []
  const listener = Bun.listen({
    hostname: '127.0.0.1',
    port: 0,
    tls: { cert, key },
    socket: { data(socket, data) { socket.write(`secret ${data}`) } },
  })
  const wire = await tapped(listener.port, async (port) => {
    await new Promise<void>((resolve, reject) => {
      Bun.connect({
        hostname: 'localhost',
        port,
        tls: { ca },
        socket: {
          handshake(socket, authorized) {
            got.push(String(authorized))
            socket.write('hello')
          },
          data(socket, data) {
            got.push(data.toString())
            socket.end()
            resolve()
          },
          error: (_socket, error) => reject(error),
        },
      }).catch(reject)
    })
  })
  listener.stop(true)
  expect(got).toEqual(['true', 'secret hello'])
  expect(wire.length).toBeGreaterThan(1000)
  expect(wire).not.toContain('secret')
})
