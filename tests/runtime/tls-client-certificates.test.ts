// Who a TLS server lets in by its client certificate, for each kind of server, version and server
// name, and what NODE_EXTRA_CA_CERTS adds to the trusted roots. Everything here passes on Bun 1.4.4 as well.
import { afterEach, describe, expect, test } from 'bun:test'
import { spawn } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import tls from 'node:tls'

const pem = (name: string) => fs.readFileSync(path.join(import.meta.dir, 'fixtures/tls', `${name}.pem`), 'utf8')
const ca = pem('ca')
const identity = (name: string) => ({ key: pem(name), cert: pem(name) })
const server = identity('server')
const clients = { none: {}, untrusted: identity('untrusted'), trusted: identity('trusted') }
type Client = keyof typeof clients
type Version = 'TLSv1.2' | 'TLSv1.3'
type Options = Record<string, unknown>

const open: Array<() => void> = []
afterEach(() => {
  for (const close of open.splice(0)) close()
})

function serve(options: Options | Options[]): number {
  const made = Bun.serve({ port: 0, hostname: '127.0.0.1', tls: options as never, fetch: () => new Response('in') })
  open.push(() => made.stop(true))
  return made.port as number
}

interface Outcome { answer: string, session?: Buffer }
/** One request as `client`. Only the server can refuse: this side takes any certificate. */
function visit(port: number, servername: string, client: Client, version: Version, session?: Buffer): Promise<Outcome> {
  return new Promise((resolve) => {
    let received = ''
    let ticket: Buffer | undefined
    const socket = tls.connect({ port, host: '127.0.0.1', servername, rejectUnauthorized: false, minVersion: version, maxVersion: version, session, ...clients[client] })
    socket.on('secureConnect', () => socket.write(`GET / HTTP/1.1\r\nHost: ${servername}\r\nConnection: close\r\n\r\n`))
    socket.on('session', (value) => { ticket ??= value })
    socket.on('data', (chunk) => { received += chunk })
    socket.on('error', () => {})
    socket.on('close', () => resolve({ answer: received ? received.slice(received.indexOf('\r\n\r\n') + 4) : 'refused', session: ticket }))
  })
}
async function row(port: number, servername: string, version: Version) {
  const answers: string[] = []
  for (const client of Object.keys(clients) as Client[]) answers.push((await visit(port, servername, client, version)).answer)
  return answers.join(' | ')
}

const strict = { ca, requestCert: true }
const policies: Array<[string, Options, string]> = [
  ['ca', { ca }, 'in | in | in'],
  ['requestCert', strict, 'refused | refused | in'],
  ['requestCert, rejectUnauthorized: true', { ...strict, rejectUnauthorized: true }, 'refused | refused | in'],
  ['requestCert, rejectUnauthorized: false', { ...strict, rejectUnauthorized: false }, 'in | in | in'],
]

// The columns: no certificate, one of an unknown issuer, one that `ca` signed.
describe.each(['TLSv1.2', 'TLSv1.3'] as const)('%s', (version) => {
  test.each(policies)('Bun.serve with %s', async (_, policy, expected) => {
    const port = serve({ ...server, ...policy })
    expect(await row(port, 'localhost', version)).toBe(expected)
  })

  test.each(policies)('a serverName entry of Bun.serve with %s', async (_, policy, expected) => {
    const port = serve([server, { ...server, ...policy, serverName: 'gated.example' }])
    expect(await row(port, 'gated.example', version)).toBe(expected)
    expect(await row(port, 'localhost', version)).toBe('in | in | in')
  })

  test('what the default asks for holds for every entry', async () => {
    const port = serve([
      { ...server, ...strict },
      { ...server, serverName: 'same.example', ca },
      // Without the CA not even a trusted client gets in.
      { ...server, serverName: 'open.example' },
    ])
    expect(await row(port, 'localhost', version)).toBe('refused | refused | in')
    expect(await row(port, 'same.example', version)).toBe('refused | refused | in')
    expect(await row(port, 'open.example', version)).toBe('refused | refused | refused')
  })

  test.each(['GATED.example', 'gated.example.'])('an entry also stands for %s', async (name) => {
    const gated = { ...server, ...strict }
    expect(await row(serve([server, { ...gated, serverName: 'gated.example' }]), name, version)).toBe('refused | refused | in')
    expect(await row(serve([server, { ...gated, serverName: name }]), 'gated.example', version)).toBe('refused | refused | in')
  })

  test('a session of the default name does not open a gated one', async () => {
    const port = serve([server, { ...server, ...strict, serverName: 'gated.example' }])
    const { answer, session } = await visit(port, 'localhost', 'none', version)
    expect(answer).toBe('in')
    expect(session).toBeInstanceOf(Buffer)
    expect((await visit(port, 'gated.example', 'none', version, session)).answer).toBe('refused')
  })

  test.each(policies)('tls.createServer with %s', async (_, policy, expected) => {
    const listener = tls.createServer({ ...server, ...policy }, (socket) => {
      socket.on('error', () => {})
      socket.once('data', () => socket.end('\r\n\r\nin'))
    })
    listener.on('tlsClientError', () => {})
    open.push(() => listener.close())
    await new Promise<void>(resolve => listener.listen(0, '127.0.0.1', resolve))
    expect(await row((listener.address() as { port: number }).port, 'localhost', version)).toBe(expected)
  })
})

describe('NODE_EXTRA_CA_CERTS', () => {
  const broken = '-----BEGIN CERTIFICATE-----\nbm90IGEgY2VydGlmaWNhdGU=\n-----END CERTIFICATE-----\n'

  /** What a new process, which reads the file once, makes of a server that `ca` signed. */
  async function trusts(bundle: string) {
    const port = serve(server)
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-extra-ca-'))
    open.push(() => fs.rmSync(dir, { recursive: true, force: true }))
    fs.writeFileSync(path.join(dir, 'extra.pem'), bundle)
    fs.writeFileSync(path.join(dir, 'entry.mjs'), `
      import tls from 'node:tls'
      const connect = () => new Promise((resolve) => {
        const socket = tls.connect({ port: ${port}, host: '127.0.0.1', servername: 'localhost' }, () => { resolve('trusted'); socket.destroy() })
        socket.on('error', error => resolve(error.code))
      })
      const request = () => fetch('https://localhost:${port}/').then(() => 'trusted', error => error.code)
      console.log([await connect(), await request(), tls.getCACertificates('extra').length].join(' '))
    `)
    const child = spawn(process.execPath, ['entry.mjs'], { cwd: dir, env: { ...process.env, NODE_EXTRA_CA_CERTS: 'extra.pem' } })
    const output = { stdout: '', stderr: '' }
    child.stdout.on('data', (chunk) => { output.stdout += chunk })
    child.stderr.on('data', (chunk) => { output.stderr += chunk })
    const code = await new Promise(resolve => child.on('close', resolve))
    return { code, stdout: output.stdout.trim(), warnings: output.stderr.match(/^Warning: [Ii]gnoring extra certs from `extra\.pem`, load failed: /gm)?.length ?? 0 }
  }

  test('adds the certificates of a good file', async () => {
    expect(await trusts(ca)).toEqual({ code: 0, stdout: 'trusted trusted 1', warnings: 0 })
  })

  test('lists them as OpenSSL writes them, and the bundled roots as they are in Node', () => {
    const forms = (type: 'bundled' | 'default') => [...new Set(tls.getCACertificates(type).map(text => `${text.split('\n')[1].length}${text.endsWith('\n') ? ' with a last newline' : ''}`))]
    expect(forms('bundled')).toEqual(['72'])
    const before = tls.getCACertificates('default')
    try {
      tls.setDefaultCACertificates([tls.rootCertificates[0], ca])
      expect(forms('default')).toEqual(['64 with a last newline'])
    }
    finally { tls.setDefaultCACertificates(before) }
  })

  test.each([
    ['behind', ca + broken],
    ['before', broken + ca],
  ])('adds none of a file with a broken certificate %s a good one, and says so once', async (_, bundle) => {
    expect(await trusts(bundle)).toEqual({ code: 0, stdout: 'UNABLE_TO_VERIFY_LEAF_SIGNATURE UNABLE_TO_VERIFY_LEAF_SIGNATURE 0', warnings: 1 })
  })
})

test('gives the certificates of a connection anew each time it is asked', async () => {
  const mine = await new Promise<tls.TLSSocket>((resolve) => {
    const made = tls.createServer({ ...server, ca, requestCert: true }, resolve)
    made.listen(0, '127.0.0.1', () => {
      const socket = tls.connect({ port: (made.address() as { port: number }).port, host: '127.0.0.1', servername: 'localhost', ca, ...clients.trusted })
      socket.on('error', () => {})
      open.push(() => { socket.destroy(); made.close() })
    })
  })
  for (const read of [() => mine.getPeerCertificate(), () => mine.getPeerCertificate(true), () => mine.getCertificate() as tls.PeerCertificate]) {
    const first = read()
    const { fingerprint256, raw, subject } = read()
    first.raw.fill(0)
    first.subject.CN = 'someone else'
    expect(read().raw.equals(raw)).toBe(true)
    expect(read().subject).toEqual(subject)
    expect(read().fingerprint256).toBe(fingerprint256)
  }
  expect((mine.getPeerCertificate(true) as tls.DetailedPeerCertificate).issuerCertificate.fingerprint256).toBe(new (await import('node:crypto')).X509Certificate(ca).fingerprint256)
  mine.destroy()
})
