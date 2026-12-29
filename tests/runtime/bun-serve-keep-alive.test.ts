// What Bun.serve does with a connection after its first response, seen from a plain socket. Also holds on Bun, except
// where it says so.
import { afterAll, describe, expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { connect } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const dir = mkdtempSync(join(tmpdir(), 'home-serve-again-'))
afterAll(() => rmSync(dir, { recursive: true, force: true }))

const serve = (fetch: (request: Request) => Response | Promise<Response>) => Bun.serve({ port: 0, fetch })
const get = (path: string, more = '') => `GET ${path} HTTP/1.1\r\nHost: localhost\r\n${more}\r\n`

function open(port: number) {
  const socket = connect(port, '127.0.0.1')
  const client = {
    text: '',
    closed: false,
    socket,
    async until(done: () => boolean) {
      const last = Date.now() + 5000
      while (!done()) {
        if (Date.now() > last) throw new Error(`Still waiting. Got ${JSON.stringify(client.text)}`)
        await Bun.sleep(2)
      }
    },
    count: (part: string) => client.text.split(part).length - 1,
  }
  socket.on('data', chunk => client.text += chunk.toString('latin1'))
  socket.on('error', () => {})
  socket.on('close', () => client.closed = true)
  return client
}

/** All that a server says until it hangs up. */
async function exchange(port: number, request: string) {
  const client = open(port)
  client.socket.write(request)
  await client.until(() => client.closed)
  return client.text
}

describe('a connection of Bun.serve', () => {
  test('answers one request after another, whatever the kind of response', async () => {
    writeFileSync(join(dir, 'file.txt'), '<file>'.repeat(50_000))
    using server = serve((request) => {
      const { pathname } = new URL(request.url)
      if (pathname === '/file') return new Response(Bun.file(join(dir, 'file.txt')))
      if (pathname === '/empty') return new Response(null, { status: 204 })
      if (pathname === '/stream') {
        return new Response(new ReadableStream({
          async start(controller) {
            for (const part of ['<str', 'eam>']) { controller.enqueue(part); await Bun.sleep(1) }
            controller.close()
          },
        }))
      }
      return new Response(`<${pathname}>`)
    })
    const client = open(server.port!)
    client.socket.write(get('/a'))
    await client.until(() => client.text.endsWith('</a>'))
    client.socket.write(get('/file'))
    await client.until(() => client.count('<file>') === 50_000)
    client.socket.write(get('/stream'))
    await client.until(() => client.text.endsWith('0\r\n\r\n'))
    client.socket.write(`HEAD /b HTTP/1.1\r\nHost: localhost\r\n\r\n`)
    await client.until(() => client.count('HTTP/1.1 200') === 4)
    client.socket.write(get('/c'))
    await client.until(() => client.text.endsWith('</c>'))
    expect(client.closed).toBe(false)
    client.socket.destroy()
  })

  // Bun answers none of them once a handler has to wait.
  test.skipIf(typeof Home === 'undefined')('keeps the order of requests that come at once', async () => {
    using server = serve(async (request) => {
      const { pathname } = new URL(request.url)
      if (pathname === '/1') await Bun.sleep(30)
      return new Response(`<${pathname}:${await request.text()}>`)
    })
    const client = open(server.port!)
    client.socket.write([
      get('/1'),
      'POST /2 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello',
      'POST /3 HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n',
      get('/4'),
    ].join(''))
    await client.until(() => client.text.includes('</4:>'))
    expect(client.text.match(/<[^>]*>/g)).toEqual(['</1:>', '</2:hello>', '</3:abcde>', '</4:>'])
    client.socket.destroy()
  })

  test('takes a request that comes in pieces', async () => {
    using server = serve(async request => new Response(`<${await request.text()}>`))
    const client = open(server.port!)
    for (const round of ['one', 'two']) {
      for (const piece of ['PO', 'ST / HTTP/1.1\r\nHost: localhost\r', '\nContent-Length: 3\r\n\r', '\n', round.slice(0, 1), round.slice(1)]) {
        client.socket.write(piece)
        await Bun.sleep(3)
      }
      await client.until(() => client.text.endsWith(`<${round}>`))
    }
    client.socket.destroy()
  })

  test('closes when either side asks for it', async () => {
    using server = serve(request => new Response('<end>', { headers: request.url.endsWith('/server') ? { Connection: 'close' } : {} }))
    for (const request of [get('/client', 'Connection: close\r\n'), get('/server')]) {
      const text = await exchange(server.port!, request)
      expect(text).toEndWith('<end>')
      if (request.includes('/server')) expect(text).toMatch(/\r\nconnection: close\r\n/i)
    }
    expect(await exchange(server.port!, 'GET / HTTP/1.0\r\nHost: localhost\r\n\r\n')).toEndWith('<end>')
  })

  test('refuses what could be read as two different requests', async () => {
    const seen: string[] = []
    using server = serve((request) => { seen.push(new URL(request.url).pathname); return new Response('ok') })
    const hidden = get('/hidden')
    for (const lines of [
      `Content-Length: ${hidden.length}\r\nContent-Length: 0`,
      'Content-Length: nonsense',
      `Content-Length: +${hidden.length}`,
      `Content-Length : ${hidden.length}`,
    ]) {
      const text = await exchange(server.port!, `POST /odd HTTP/1.1\r\nHost: localhost\r\n${lines}\r\n\r\n${hidden}`)
      expect(text).toStartWith('HTTP/1.1 400')
    }
    expect(seen).toEqual([])
  })

  test('does not end a body as if it were complete when its stream fails', async () => {
    using server = serve(() => new Response(new ReadableStream({
      start(controller) {
        controller.enqueue('<part>')
        setTimeout(() => controller.error(new Error('no more')), 5)
      },
    })))
    const text = await exchange(server.port!, get('/'))
    expect(text).toContain('<part>')
    expect(text).not.toContain('\r\n0\r\n')
  })

  test('is not left behind by a server that stops', async () => {
    const server = serve(() => new Response('<ok>'))
    const client = open(server.port!)
    client.socket.write(get('/'))
    await client.until(() => client.text.endsWith('<ok>'))
    server.stop(true)
    await client.until(() => client.closed)
  })
})
