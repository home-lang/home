import { afterAll, describe, expect, test } from 'bun:test'
import { createSocket } from 'node:dgram'
import { randomFillSync } from 'node:crypto'
import { connect, createServer } from 'node:net'
import { brotliCompressSync, gzipSync, zstdCompressSync } from 'node:zlib'

const text = 'content '.repeat(100)
const requests: string[] = []
const server = Bun.serve({
  port: 0,
  async fetch(request) {
    const url = new URL(request.url)
    requests.push(`${request.method} ${url.pathname}`)
    const encoded = (encoding: string, body: any) => new Response(body, { headers: { 'content-encoding': encoding } })
    switch (url.pathname) {
      case '/br': return encoded('br', brotliCompressSync(text))
      case '/gzip': return encoded('gzip', gzipSync(text))
      case '/zstd': return encoded('zstd', zstdCompressSync(text))
      case '/unknown': return encoded('own', text)
      case '/to': return new Response(null, { status: Number(url.searchParams.get('status')), headers: { location: '/echo?a=1' } })
      case '/away': return Response.redirect(`http://localhost:${server.port}/headers`, 302)
      case '/near': return Response.redirect('/headers', 302)
      case '/loop': return new Response(null, { status: 302, headers: { location: '/loop' } })
      case '/headers': return Response.json([request.headers.get('authorization'), request.headers.get('cookie'), request.headers.get('x-own')])
      default: return new Response(`${request.method} ${url.search} ${await request.text()}`)
    }
  },
})
afterAll(() => server.stop(true))
const base = `http://127.0.0.1:${server.port}`

describe('fetch', () => {
  test('decodes what it knows, with one request', async () => {
    for (const path of ['/br', '/gzip', '/zstd']) {
      requests.length = 0
      const response = await fetch(base + path)
      expect(await response.text()).toBe(text)
      expect(requests).toEqual([`GET ${path}`])
    }
    const unknown = await fetch(`${base}/unknown`)
    expect([unknown.headers.get('content-encoding'), await unknown.text()]).toEqual(['own', text])
  })

  test('follows redirects with the right method and body', async () => {
    const post = (status: number) => fetch(`${base}/to?status=${status}`, { method: 'POST', body: 'body' })
    for (const status of [301, 302, 303]) expect(await (await post(status)).text()).toBe('GET ?a=1 ')
    for (const status of [307, 308]) expect(await (await post(status)).text()).toBe('POST ?a=1 body')
    const response = await fetch(`${base}/to?status=302`)
    expect([response.url, response.redirected]).toEqual([`${base}/echo?a=1`, true])
    expect((await fetch(`${base}/echo`)).redirected).toBe(false)
    expect((await fetch(`${base}/to?status=302`, { redirect: 'manual' })).status).toBe(302)
    expect(async () => await fetch(`${base}/loop`)).toThrow()
  })

  test('sends bodies that are streams or forms', async () => {
    const stream = () => new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('one '))
        setTimeout(() => {
          controller.enqueue(new TextEncoder().encode('two'))
          controller.close()
        }, 1)
      },
    })
    expect(await (await fetch(`${base}/echo`, { method: 'POST', body: stream() })).text()).toBe('POST  one two')
    expect(await (await fetch(new Request(`${base}/echo`, { method: 'POST', body: stream() }))).text()).toBe('POST  one two')
    async function* parts() {
      yield 'a'
      yield 'b'
    }
    expect(await (await fetch(`${base}/echo`, { method: 'POST', body: parts() as any })).text()).toBe('POST  ab')
    const form = new FormData()
    form.append('file', new Blob(['data']), 'name.txt')
    expect(await (await fetch(new Request(`${base}/echo`, { method: 'POST', body: form }))).text()).toContain('filename="name.txt"')
    const used = new Request(`${base}/echo`, { method: 'POST', body: 'x' })
    await used.text()
    expect(async () => await fetch(used)).toThrow()
  })

  test('keeps credentials from other origins', async () => {
    const headers = { authorization: 'secret', cookie: 'a=b', 'x-own': '1' }
    expect(await (await fetch(`${base}/near`, { headers })).json()).toEqual(['secret', 'a=b', '1'])
    expect(await (await fetch(`${base}/away`, { headers })).json()).toEqual([null, null, '1'])
  })
})

describe('a view on part of a buffer', () => {
  const part = () => new Uint8Array(Buffer.from('abcdef')).subarray(2, 5)
  test('is what a TCP socket sends', async () => {
    const { promise, resolve } = Promise.withResolvers<string>()
    const listener = createServer(socket => socket.on('data', data => resolve(data.toString()))).listen(0, '127.0.0.1', () => {
      const client = connect((listener.address() as any).port, '127.0.0.1', () => client.end(part()))
    })
    expect(await promise).toBe('cde')
    listener.close()
  })
  test('is what a UDP socket sends', async () => {
    const { promise, resolve } = Promise.withResolvers<string>()
    const receiver = createSocket('udp4').on('message', message => resolve(message.toString()))
    receiver.bind(0, '127.0.0.1', () => {
      const sender = createSocket('udp4')
      sender.send(part(), receiver.address().port, '127.0.0.1', () => sender.close())
    })
    expect(await promise).toBe('cde')
    receiver.close()
  })
  test('is what randomFillSync fills', () => {
    const whole = new Uint8Array(96)
    randomFillSync(whole.subarray(32, 64))
    expect(whole.subarray(0, 32).every(byte => byte === 0)).toBe(true)
    expect(whole.subarray(64).every(byte => byte === 0)).toBe(true)
    expect(whole.subarray(32, 64).some(byte => byte !== 0)).toBe(true)
  })
})
