import { afterAll, describe, expect, test } from 'bun:test'

const seen: Array<{ type: string | null, body: string }> = []
const server = Bun.serve({
  port: 0,
  async fetch(request) {
    seen.push({ type: request.headers.get('content-type'), body: await request.text() })
    switch (new URL(request.url).pathname) {
      case '/bytes': return new Response(new Uint8Array([1]))
      case '/html': return new Response('x', { headers: { 'Content-Type': 'text/html' } })
      case '/null': return new Response(null)
      case '/params': return new Response(new URLSearchParams('a=1'))
      case '/blob': return new Response(new Blob(['served'], { type: 'image/png' }))
      default: return new Response('text')
    }
  },
})
afterAll(() => server.stop(true))

describe('bodies', () => {
  test('a Blob contributes its bytes', async () => {
    const blob = new Blob(['h\u00e9', new Uint8Array([33])])
    expect(await new Response(blob).text()).toBe('h\u00e9!')
    expect(await new Request('http://a/', { method: 'POST', body: blob }).text()).toBe('h\u00e9!')
    expect(await new Response(blob.slice(0, 1)).text()).toBe('h')
    expect(await new Response(new File(['f1'], 'a.txt')).text()).toBe('f1')

    await fetch(server.url, { method: 'POST', body: blob })
    expect(seen.pop()!.body).toBe('h\u00e9!')
    await fetch(server.url, { method: 'POST', body: Bun.file(import.meta.path) })
    expect(seen.pop()!.body).toBe(await Bun.file(import.meta.path).text())
    expect(await (await fetch(new URL('/blob', server.url))).text()).toBe('served')
  })

  test('form data round-trips through a Response', async () => {
    const form = new FormData()
    form.append('field', 'value')
    const response = new Response(form)
    expect(response.headers.get('content-type')).toStartWith('multipart/form-data;')
    expect((await response.formData()).get('field')).toBe('value')
  })
})

describe('content types', () => {
  test('a string body does not add a header', async () => {
    const response = new Response('x', { headers: { a: 'b' } })
    expect(response.headers.has('content-type')).toBe(false)
    expect([...response.headers]).toEqual([['a', 'b']])
    expect(response.clone().headers.get('content-type')).toBeNull()
    expect((await response.blob()).type).toBe('text/plain;charset=utf-8')
    const request = new Request('http://a/', { method: 'POST', body: 'x' })
    expect(request.headers.get('content-type')).toBeNull()
    expect((await request.blob()).type).toBe('text/plain;charset=utf-8')
  })

  test('typed bodies set the header', () => {
    expect(new Response(new URLSearchParams('a=1')).headers.get('content-type')).toBe('application/x-www-form-urlencoded;charset=UTF-8')
    expect(new Response(new Blob(['x'], { type: 'image/png' })).headers.get('content-type')).toBe('image/png')
    expect(Response.json({}).headers.get('content-type')).toBe('application/json;charset=utf-8')
  })

  test('the server fills in what the body implies', async () => {
    const typeOf = async (path: string) => (await fetch(new URL(path, server.url))).headers.get('content-type')
    expect(await typeOf('/')).toBe('text/plain;charset=utf-8')
    expect(await typeOf('/bytes')).toBe('application/octet-stream')
    expect(await typeOf('/html')).toBe('text/html')
    expect(await typeOf('/null')).toBeNull()
    expect(await typeOf('/params')).toBe('application/x-www-form-urlencoded;charset=UTF-8')
    expect(await typeOf('/blob')).toBe('image/png')
  })

  test('fetch sends the type of a typed body only', async () => {
    const sent = async (body: BodyInit) => {
      await fetch(server.url, { method: 'POST', body })
      return seen.pop()!.type
    }
    expect(await sent('x')).toBeNull()
    expect(await sent(new Uint8Array(1))).toBeNull()
    expect(await sent(new URLSearchParams('a=1'))).toBe('application/x-www-form-urlencoded;charset=UTF-8')
    expect(await sent(new Blob(['x'], { type: 'image/png' }))).toBe('image/png')
  })
})
