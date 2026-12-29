import { afterAll, describe, expect, test } from 'bun:test'
import { createServer } from 'node:net'

describe('fetch with a body that is still arriving', () => {
  let open = 0
  let arrived = 0
  const server = Bun.serve({
    port: 0,
    hostname: '127.0.0.1',
    async fetch(request) {
      const { pathname } = new URL(request.url)
      if (pathname === '/big') {
        return new Response(new ReadableStream({
          start(controller) {
            for (let i = 0; i < 48; i++) controller.enqueue(new Uint8Array(64 * 1024).fill(i))
            controller.close()
          },
        }))
      }
      if (pathname === '/slow') {
        arrived++
        await Bun.sleep(arrived <= 200 ? 1000 : 10)
        return new Response('slow')
      }
      let sending = true
      open++
      request.signal.addEventListener('abort', () => { sending = false })
      return new Response(new ReadableStream({
        async start(controller) {
          for (let i = 0; sending && i < 100; i++) {
            try { controller.enqueue(`event ${i}\n`) }
            catch { break }
            await Bun.sleep(100)
          }
          open--
        },
        cancel() { sending = false },
      }))
    },
  })
  afterAll(() => server.stop(true))
  const url = (path: string) => `http://127.0.0.1:${server.port}${path}`
  const closed = async () => {
    for (let i = 0; i < 40 && open > 0; i++) await Bun.sleep(50)
    return open === 0
  }

  test('answers at once and gives each part as it comes', async () => {
    const started = performance.now()
    const response = await fetch(url('/events'))
    expect(response.status).toBe(200)
    expect(performance.now() - started).toBeLessThan(2000)
    const reader = response.body!.getReader()
    let text = ''
    while (!text.includes('event 2')) text += new TextDecoder().decode((await reader.read()).value)
    expect(text).toStartWith('event 0\nevent 1\nevent 2\n')
    await reader.cancel()
    expect(await closed()).toBe(true)
  })

  test('ends the request and the read when it is aborted', async () => {
    const abort = new AbortController()
    const response = await fetch(url('/events'), { signal: abort.signal })
    const reading = response.text()
    setTimeout(() => abort.abort(new Error('enough')), 150)
    expect(await reading.then(() => 'finished', error => error.message)).toBe('enough')
    expect(await closed()).toBe(true)
  })

  test('keeps every byte of a body larger than it reads ahead', async () => {
    const bytes = new Uint8Array(await (await fetch(url('/big'))).arrayBuffer())
    expect(bytes.byteLength).toBe(48 * 64 * 1024)
    for (let i = 0; i < 48; i++) expect(bytes[i * 64 * 1024 + 7]).toBe(i)
  })

  test('lets more requests wait than can run at once', async () => {
    // A hundred at a time, as macOS drops connections once 128 of them wait to be accepted.
    const all: Promise<string>[] = []
    for (let sent = 100; sent <= 300; sent += 100) {
      for (let i = 0; i < 100; i++) all.push(fetch(url('/slow')).then(response => response.text()))
      while (sent < 300 && arrived < sent) await Bun.sleep(5)
    }
    const texts = await Promise.all(all)
    expect(texts.length).toBe(300)
    expect(texts.every(text => text === 'slow')).toBe(true)
  })

  test('reports a connection that breaks off', async () => {
    const broken = createServer((socket) => {
      socket.write('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n')
      setTimeout(() => socket.destroy(), 150)
    })
    await new Promise<void>(resolve => broken.listen(0, '127.0.0.1', resolve))
    try {
      const response = await fetch(`http://127.0.0.1:${(broken.address() as { port: number }).port}`)
      expect(response.status).toBe(200)
      expect(await response.text().then(() => 'finished', () => 'failed')).toBe('failed')
    }
    finally {
      broken.close()
    }
  })

  test('does not keep a program running for a body it ignores', async () => {
    const child = Bun.spawn([process.execPath, '-e', `const r = await fetch(${JSON.stringify(url('/big'))}); console.log(r.status)`], { stdout: 'pipe', stderr: 'inherit' })
    const timer = setTimeout(() => child.kill(), 8000)
    expect(await new Response(child.stdout).text()).toBe('200\n')
    expect(await child.exited).toBe(0)
    clearTimeout(timer)
  })
})
