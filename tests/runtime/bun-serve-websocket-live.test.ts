import { afterAll, describe, expect, test } from 'bun:test'
import { connect } from 'node:net'

// A server with WebSockets has to stay a full HTTP server: pages, live streams
// and uploads share its port with the sockets.
describe('Bun.serve with websocket', () => {
  const log: unknown[] = []
  const server = Bun.serve({
    port: 0,
    hostname: '127.0.0.1',
    async fetch(request, srv) {
      const { pathname } = new URL(request.url)
      if (pathname === '/ws') {
        log.push('before')
        const upgraded = srv.upgrade(request, { data: { name: 'a' } })
        log.push(`after ${upgraded}`)
        return upgraded ? undefined : new Response('no', { status: 400 })
      }
      if (pathname === '/echo') return new Response(await request.text())
      if (pathname === '/slow') {
        await Bun.sleep(200)
        return new Response('slow')
      }
      if (pathname === '/stream') {
        return new Response(new ReadableStream({
          async start(controller) {
            for (let i = 0; i < 3; i++) {
              controller.enqueue(`${i}\n`)
              await Bun.sleep(200)
            }
            controller.close()
          },
        }))
      }
      return new Response('page')
    },
    websocket: {
      open(ws) {
        ws.subscribe('all')
        log.push('open', ws.send('hello'), ws.getBufferedAmount())
      },
      message(ws, message) {
        log.push(message, server.subscriberCount('all'), server.publish('all', 'news'))
        ws.send(message)
      },
      close(_, code) { log.push(`close ${code}`, server.subscriberCount('all')) },
    },
  })
  afterAll(() => server.stop(true))

  // A plain socket, so what is measured is the server and not `fetch`.
  const raw = (parts: string[], gap = 0) => new Promise<Array<{ at: number, text: string }>>((resolve, reject) => {
    const started = performance.now()
    const received: Array<{ at: number, text: string }> = []
    const socket = connect(server.port!, '127.0.0.1', async () => {
      for (const part of parts) {
        socket.write(part)
        if (gap) await Bun.sleep(gap)
      }
    })
    socket.on('data', data => received.push({ at: performance.now() - started, text: data.toString() }))
    socket.on('end', () => resolve(received))
    socket.on('error', reject)
  })

  test('opens before anything arrives, then reports sizes, topics and the close code', async () => {
    const received: unknown[] = []
    await new Promise<void>((resolve, reject) => {
      const ws = new WebSocket(`ws://127.0.0.1:${server.port}/ws`)
      ws.onopen = () => ws.send('question')
      ws.onerror = () => reject(new Error('The socket failed.'))
      ws.onmessage = ({ data }) => {
        received.push(data)
        if (data === 'question') ws.close()
      }
      ws.onclose = () => setTimeout(resolve, 100)
    })
    expect(received).toEqual(['hello', 'news', 'question'])
    expect(log).toEqual(['before', 'open', 5, 0, 'after true', 'question', 1, 4, 'close 1005', 0])
  })

  test('sends a stream as it is written', async () => {
    const received = await raw(['GET /stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'])
    const at = (text: string) => received.find(part => part.text.includes(text))!.at
    expect(at('2\n') - at('0\n')).toBeGreaterThan(250)
  })

  test('answers many requests at once', async () => {
    const started = performance.now()
    const all = await Promise.all(Array.from({ length: 100 }, () => raw(['GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'])))
    expect(all.every(parts => parts.map(part => part.text).join('').endsWith('slow'))).toBe(true)
    expect(performance.now() - started).toBeLessThan(5000)
  })

  test('reads a chunked upload that arrives in pieces', async () => {
    const received = await raw(['POST /echo HTTP/1.1\r\nHost: x\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel', 'lo\r\n6;a=b\r', '\n world\r\n0\r\n', '\r\n'], 20)
    expect(received.map(part => part.text).join('')).toEndWith('hello world')
  })

  test('refuses an upgrade the client did not ask for', async () => {
    expect((await raw(['GET /ws HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n']))[0]!.text).toStartWith('HTTP/1.1 400')
  })
})
