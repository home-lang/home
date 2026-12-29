// TLS clients against `openssl s_server`, so that the runtime is not tested
// against itself. Also holds on Bun.
import type { ChildProcess } from 'node:child_process'
import { afterAll, beforeAll, describe, expect, test } from 'bun:test'
import { execFileSync, spawn } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import * as https from 'node:https'
import * as net from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import * as tls from 'node:tls'

const dir = mkdtempSync(join(tmpdir(), 'home-tls-'))
const at = (name: string): string => join(dir, name)
const servers: ChildProcess[] = []
let ca: string

function openssl(...args: string[]): void {
  execFileSync('openssl', args, { cwd: dir, stdio: 'ignore' })
}

function certificate(name: string, altNames: string): void {
  writeFileSync(at(`${name}.ext`), `subjectAltName=${altNames}\nbasicConstraints=CA:FALSE\n`)
  openssl('req', '-newkey', 'rsa:2048', '-nodes', '-keyout', `${name}.key`, '-out', `${name}.csr`, '-subj', `/CN=${name}`)
  openssl('x509', '-req', '-in', `${name}.csr`, '-CA', 'ca.pem', '-CAkey', 'ca.key', '-CAcreateserial', '-days', '30', '-extfile', `${name}.ext`, '-out', `${name}.pem`)
}

function freePort(): Promise<number> {
  return new Promise((resolve) => {
    const server = net.createServer().listen(0, '127.0.0.1', () => {
      const { port } = server.address() as net.AddressInfo
      server.close(() => resolve(port))
    })
  })
}

async function serve(name: string, ...options: string[]): Promise<number> {
  const port = await freePort()
  const child = spawn('openssl', ['s_server', '-accept', `127.0.0.1:${port}`, '-cert', at(`${name}.pem`), '-key', at(`${name}.key`), ...options], { stdio: ['pipe', 'pipe', 'ignore'] })
  servers.push(child)
  await new Promise<void>((resolve) => {
    let text = ''
    child.stdout!.on('data', (chunk) => {
      text += chunk
      if (text.includes('ACCEPT')) resolve()
    })
  })
  return port
}

type Outcome = { socket: tls.TLSSocket, error?: any }
function connected(options: tls.ConnectionOptions): Promise<Outcome> {
  return new Promise((resolve) => {
    const socket = tls.connect({ host: 'localhost', ...options })
    socket.once('secureConnect', () => resolve({ socket }))
    socket.once('error', error => resolve({ socket, error }))
  })
}

function echoed(socket: tls.TLSSocket, text: string): Promise<string> {
  return new Promise((resolve) => {
    let answer = ''
    socket.on('data', (chunk) => {
      answer += chunk
      if (answer.length >= text.length) resolve(answer)
    })
    socket.write(text)
  })
}

beforeAll(() => {
  openssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'ca.key', '-out', 'ca.pem', '-days', '30', '-subj', '/CN=Test Root')
  certificate('good', 'DNS:localhost,IP:127.0.0.1')
  certificate('other', 'DNS:example.test')
  ca = readFileSync(at('ca.pem'), 'utf8')
}, 30_000)

afterAll(() => {
  for (const server of servers) server.kill('SIGKILL')
  rmSync(dir, { recursive: true, force: true })
})

describe('what goes over the wire', () => {
  const secret = 'hunter2-secret'
  const clients: Record<string, (port: number) => void> = {
    'tls.connect': (port) => {
      const socket = tls.connect({ host: '127.0.0.1', port }).on('error', () => {})
      socket.write(secret)
    },
    'tls.connect over a socket': (port) => {
      const raw = net.connect(port, '127.0.0.1').on('error', () => {})
      tls.connect({ socket: raw, servername: 'localhost' }).on('error', () => {}).write(secret)
    },
    'https.request': (port) => {
      https.get({ host: '127.0.0.1', port, headers: { authorization: secret } }).on('error', () => {})
    },
    'wss': (port) => {
      const socket = new WebSocket(`wss://127.0.0.1:${port}/${secret}`)
      socket.onerror = () => {}
    },
    'Bun.connect': (port) => {
      Bun.connect({ hostname: '127.0.0.1', port, tls: true, socket: { open(socket) { socket.write(secret) }, data() {}, error() {} } }).catch(() => {})
    },
  }
  for (const [name, start] of Object.entries(clients)) {
    test(name, async () => {
      const first = await new Promise<Buffer>((resolve) => {
        const server = net.createServer((socket) => {
          socket.on('error', () => {})
          socket.once('data', (chunk) => {
            socket.destroy()
            server.close()
            resolve(chunk)
          })
        }).listen(0, '127.0.0.1', () => start((server.address() as net.AddressInfo).port))
      })
      // A handshake record holding a ClientHello.
      expect([first[0], first[5]]).toEqual([22, 1])
      expect(first.includes(secret)).toBe(false)
    })
  }
})

describe('tls.connect', () => {
  for (const version of ['tls1_2', 'tls1_3']) {
    test(`talks ${version}`, async () => {
      const port = await serve('good', `-${version}`, '-rev', '-alpn', 'h2')
      const { socket, error } = await connected({ port, ca, ALPNProtocols: ['h2', 'http/1.1'] })
      expect(error).toBeUndefined()
      expect(socket.authorized).toBe(true)
      expect(socket.getProtocol()).toBe(version === 'tls1_2' ? 'TLSv1.2' : 'TLSv1.3')
      expect(socket.alpnProtocol).toBe('h2')
      const peer = socket.getPeerCertificate()
      expect(peer.subject.CN).toBe('good')
      expect(peer.issuer.CN).toBe('Test Root')
      expect(peer.subjectaltname).toBe('DNS:localhost, IP Address:127.0.0.1')
      expect(peer.fingerprint256).toMatch(/^(?:[0-9A-F]{2}:){31}[0-9A-F]{2}$/)
      expect(await echoed(socket, 'abc\n')).toBe('cba\n')
      socket.destroy()
    })
  }

  test('refuses who it does not know', async () => {
    const port = await serve('good', '-rev')
    const { error, socket } = await connected({ port })
    expect(error.code).toBe('UNABLE_TO_VERIFY_LEAF_SIGNATURE')
    expect(socket.authorized).toBe(false)
  })

  test('refuses a certificate for someone else', async () => {
    const port = await serve('other', '-rev')
    const { error } = await connected({ port, ca })
    expect(error.code).toBe('ERR_TLS_CERT_ALTNAME_INVALID')
  })

  test('goes on when told to, and says so', async () => {
    const port = await serve('good', '-rev')
    const { error, socket } = await connected({ port, rejectUnauthorized: false })
    expect(error).toBeUndefined()
    expect(socket.authorized).toBe(false)
    expect(await echoed(socket, 'abc\n')).toBe('cba\n')
    socket.destroy()
  })

  test('asks checkServerIdentity', async () => {
    const port = await serve('good', '-rev')
    const asked: string[] = []
    const { error } = await connected({
      port,
      ca,
      checkServerIdentity(host, peer) {
        asked.push(host, String(peer.subject.CN))
        return new Error('not today')
      },
    })
    expect(asked).toEqual(['localhost', 'good'])
    expect(error.message).toBe('not today')
  })
})

test('https.get', async () => {
  const port = await serve('good', '-www')
  const [status, body] = await new Promise<[number, string]>((resolve, reject) => {
    https.get({ host: 'localhost', port, ca, agent: false }, (response) => {
      let text = ''
      response.on('data', chunk => text += chunk)
      response.on('end', () => resolve([response.statusCode!, text]))
    }).on('error', reject)
  })
  expect(status).toBe(200)
  expect(body).toContain('s_server')
})

describe('a server asked to encrypt never answers in plain text', () => {
  const options = (): { key: string, cert: string } => ({ key: readFileSync(at('good.key'), 'utf8'), cert: readFileSync(at('good.pem'), 'utf8') })
  function plainAnswer(port: number): Promise<string> {
    return new Promise((resolve) => {
      let answer = ''
      const socket = net.connect(port, '127.0.0.1', () => socket.write('GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n'))
      socket.on('data', chunk => answer += chunk.toString('latin1'))
      socket.on('error', () => {})
      socket.on('close', () => resolve(answer))
    })
  }

  test('Bun.serve', async () => {
    let server
    // One that cannot encrypt refuses to start.
    try { server = Bun.serve({ port: 0, hostname: '127.0.0.1', tls: options(), fetch: () => new Response('visible') }) }
    catch { return }
    expect(await plainAnswer(server.port!)).not.toContain('visible')
    server.stop(true)
  })

  test('https.createServer', async () => {
    const server = https.createServer(options(), (_request, response) => response.end('visible'))
    try { server.listen(0, '127.0.0.1') }
    catch { return }
    await new Promise(resolve => server.once('listening', resolve))
    expect(await plainAnswer((server.address() as net.AddressInfo).port)).not.toContain('visible')
    server.close()
  })
})
