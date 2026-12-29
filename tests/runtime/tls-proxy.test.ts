// HTTPS through a proxy: the proxy opens a tunnel, and must not learn more than the name of the server. Also holds on Bun.
import { afterAll, beforeAll, describe, expect, test } from 'bun:test'
import { readFileSync } from 'node:fs'
import { Agent as HttpAgent, get as httpGet, createServer as createHttpServer } from 'node:http'
import { Agent, createServer, request } from 'node:https'
import type { AddressInfo, Server, Socket } from 'node:net'
import { connect as connectTcp, createServer as createTcpServer } from 'node:net'
import { join } from 'node:path'
import { createServer as createTlsServer } from 'node:tls'
import { gzipSync } from 'node:zlib'

const fixtures = join(import.meta.dir, 'fixtures/https-localhost')
const ca = readFileSync(join(fixtures, 'openssl_localhost_ca.pem'), 'utf8')
const cert = readFileSync(join(fixtures, 'openssl_localhost.crt'), 'utf8')
const key = readFileSync(join(fixtures, 'openssl_localhost.key'), 'utf8')

/** A proxy that knows only CONNECT, and keeps what passes through. */
class Tunnel {
  heads: string[] = []
  wire = ''
  refuse = false
  server: Server
  sockets = new Set<Socket>()

  constructor(secure = false) {
    const accept = (client: Socket) => {
      this.sockets.add(client)
      client.on('close', () => this.sockets.delete(client)).on('error', () => {})
      let head = ''
      const onHead = (chunk: Buffer) => {
        head += chunk.toString('latin1')
        if (!head.includes('\r\n\r\n')) return
        client.off('data', onHead)
        this.heads.push(head)
        const [method, target] = head.split(' ')
        if (method !== 'CONNECT' || this.refuse) return void client.end('HTTP/1.1 403 Forbidden\r\n\r\n')
        const at = target.lastIndexOf(':')
        const server = connectTcp(Number(target.slice(at + 1)), target.slice(0, at), () => client.write('HTTP/1.1 200 Connection established\r\n\r\n'))
        server.on('error', () => client.destroy()).on('close', () => client.destroy())
        client.on('close', () => server.destroy())
        client.on('data', (data) => { this.wire += data.toString('latin1'); server.write(data) })
        server.on('data', (data) => { this.wire += data.toString('latin1'); client.write(data) })
      }
      client.on('data', onHead)
    }
    this.server = secure ? createTlsServer({ cert, key }, accept) : createTcpServer(accept)
  }

  get port() { return (this.server.address() as AddressInfo).port }
  reset() { this.heads = []; this.wire = ''; this.refuse = false }
}

const listen = (server: Server) => new Promise<void>(resolve => server.listen(0, () => resolve()))
const tunnel = new Tunnel()
const secureTunnel = new Tunnel(true)
let connections = 0
const origin = createServer({ cert, key }, (req, res) => {
  let body = ''
  req.on('data', chunk => body += chunk)
  req.on('end', () => {
    if (req.url === '/moved') return void res.writeHead(302, { location: '/secret' }).end()
    if (req.url === '/gzip') return void res.writeHead(200, { 'content-encoding': 'gzip' }).end(gzipSync('secret, zipped'))
    if (req.url === '/chunks') {
      res.write('secret, ')
      return void setTimeout(() => res.end('in parts'), 20)
    }
    res.end(`secret ${req.method} ${req.url} ${req.headers.authorization ?? ''} ${body}`)
  })
}).on('secureConnection', () => connections++)
const plain = createHttpServer((req, res) => res.end(`plain ${req.url}`))
const url = (path: string) => `https://localhost:${(origin.address() as AddressInfo).port}${path}`

beforeAll(async () => { await Promise.all([origin, plain, tunnel.server, secureTunnel.server].map(server => listen(server as Server))) })
afterAll(() => {
  for (const proxy of [tunnel, secureTunnel]) {
    for (const socket of proxy.sockets) socket.destroy()
    proxy.server.close()
  }
  for (const server of [origin, plain]) { server.closeAllConnections(); server.close() }
})

/** The proxy was asked for the server, once per connection, and saw nothing that was said. */
function expectPrivate(proxy: Tunnel) {
  expect(proxy.heads.length).toBeGreaterThan(0)
  for (const head of proxy.heads) {
    expect(head).toStartWith(`CONNECT localhost:${(origin.address() as AddressInfo).port} HTTP/1.1\r\n`)
    expect(head).not.toContain('token')
  }
  expect(proxy.wire.length).toBeGreaterThan(500)
  for (const word of ['secret', 'token', 'HTTP/1.1', 'GET ', 'POST ']) expect(proxy.wire).not.toContain(word)
}

describe('fetch through a proxy', () => {
  const through = (proxy: Tunnel, secure = false) => ({ proxy: `${secure ? 'https' : 'http'}://localhost:${proxy.port}`, tls: { ca } })

  test('is encrypted from end to end', async () => {
    tunnel.reset()
    const response = await fetch(url('/a'), { method: 'POST', body: 'token in the body', headers: { authorization: 'token' }, ...through(tunnel) })
    expect(response.status).toBe(200)
    expect(await response.text()).toBe('secret POST /a token token in the body')
    expectPrivate(tunnel)
  })

  test('reads chunks and compressed replies, and follows redirects', async () => {
    tunnel.reset()
    expect(await (await fetch(url('/chunks'), through(tunnel))).text()).toBe('secret, in parts')
    expect(await (await fetch(url('/gzip'), through(tunnel))).text()).toBe('secret, zipped')
    const moved = await fetch(url('/moved'), through(tunnel))
    expect(moved.redirected).toBe(true)
    expect(moved.url).toBe(url('/secret'))
    expect(await moved.text()).toStartWith('secret GET /secret')
    expectPrivate(tunnel)
  })

  test('works when the connection to the proxy is encrypted as well', async () => {
    secureTunnel.reset()
    expect(await (await fetch(url('/b'), through(secureTunnel, true))).text()).toStartWith('secret GET /b')
    expectPrivate(secureTunnel)
  })

  test('refuses a server that nobody vouches for, before saying anything', async () => {
    tunnel.reset()
    const error = await fetch(url('/a'), { headers: { authorization: 'token' }, proxy: `http://localhost:${tunnel.port}` }).then(() => null, reason => reason)
    expect(error).toBeInstanceOf(Error)
    expect(tunnel.heads.length).toBe(1)
    expect(tunnel.wire).not.toContain('token')
    expect(tunnel.wire).not.toContain('GET ')
  })
})

describe('node:https through a proxy', () => {
  const read = (path: string, options: object) => new Promise<{ body: string, reused: boolean }>((resolve, reject) => {
    const req = request(url(path), options, (res) => {
      let body = ''
      res.setEncoding('utf8').on('data', chunk => body += chunk).on('end', () => resolve({ body, reused: req.reusedSocket })).on('error', reject)
    })
    req.on('error', reject).end()
  })

  test('is encrypted from end to end, and uses a tunnel again', async () => {
    tunnel.reset()
    connections = 0
    const agent = new Agent({ ca, keepAlive: true, proxyEnv: { HTTPS_PROXY: `http://localhost:${tunnel.port}` } } as object)
    try {
      expect((await read('/one', { agent, headers: { authorization: 'token' } })).body).toStartWith('secret GET /one token')
      await new Promise(resolve => setImmediate(resolve))
      expect((await read('/two', { agent })).body).toStartWith('secret GET /two')
      expect([tunnel.heads.length, connections]).toEqual([1, 1])
      expectPrivate(tunnel)
    }
    finally { agent.destroy() }
  })

  test('checks who answers', async () => {
    tunnel.reset()
    const agent = new Agent({ proxyEnv: { HTTPS_PROXY: `http://localhost:${tunnel.port}` } } as object)
    const error = await read('/', { agent, headers: { authorization: 'token' } }).then(() => null, reason => reason)
    expect(error?.code).toMatch(/^(UNABLE_TO_VERIFY_LEAF_SIGNATURE|UNABLE_TO_GET_ISSUER_CERT_LOCALLY|SELF_SIGNED_CERT_IN_CHAIN)$/)
    expect(tunnel.wire).not.toContain('token')
  })

  test('says so when the proxy refuses', async () => {
    tunnel.reset()
    tunnel.refuse = true
    const agent = new Agent({ ca, proxyEnv: { HTTPS_PROXY: `http://localhost:${tunnel.port}` } } as object)
    const error = await read('/', { agent }).then(() => null, reason => reason)
    expect(error?.code).toBe('ERR_PROXY_TUNNEL')
    expect(tunnel.wire).toBe('')
  })
})

test('plain http goes to the proxy with the whole address', async () => {
  const seen: string[] = []
  const proxy = createHttpServer((req, res) => {
    seen.push(req.url!)
    httpGet(req.url!, { agent: new HttpAgent() }, upstream => upstream.pipe(res))
  })
  await listen(proxy as Server)
  try {
    const target = `http://localhost:${(plain.address() as AddressInfo).port}/x`
    const response = await fetch(target, { proxy: `http://localhost:${(proxy.address() as AddressInfo).port}` })
    expect(await response.text()).toBe('plain /x')
    expect(seen).toEqual([target])
  }
  finally { proxy.closeAllConnections(); proxy.close() }
})
