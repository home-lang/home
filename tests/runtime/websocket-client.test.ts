import { afterAll, beforeEach, describe, expect, test } from 'bun:test'
import { createServer } from 'node:net'

describe('WebSocket client', () => {
  let served: unknown[] = []
  let headers: Record<string, string> = {}
  const server = Bun.serve({
    port: 0,
    hostname: '127.0.0.1',
    fetch(request, srv) {
      headers = Object.fromEntries(request.headers)
      if (new URL(request.url).pathname === '/no') return new Response('no', { status: 403 })
      return srv.upgrade(request) ? undefined : new Response('no', { status: 400 })
    },
    websocket: {
      open(ws) {
        ws.send('one')
        ws.send('two')
      },
      message(ws, message) {
        served.push(typeof message === 'string' ? message : [...message])
        if (message === 'jobs') queueMicrotask(() => served.push('job'))
      },
      ping(_, data) { served.push(`ping ${data}`) },
      pong(_, data) { served.push(`pong ${data}`) },
      close(_, code, reason) { served.push(`close ${code} ${reason}`) },
    },
  })
  afterAll(() => server.stop(true))
  beforeEach(async () => {
    // The last test's sockets are still saying goodbye.
    await Bun.sleep(50)
    served = []
  })

  const url = `ws://127.0.0.1:${server.port}/ws`
  const opened = async (...args: ConstructorParameters<typeof WebSocket> | []) => {
    const ws = new WebSocket(...(args.length ? args : [url]) as [string])
    await new Promise<void>((resolve, reject) => {
      ws.onopen = () => resolve()
      ws.onerror = () => reject(new Error('The socket failed.'))
    })
    return ws
  }
  const watch = (ws: WebSocket) => {
    const log: string[] = []
    ws.addEventListener('open', () => log.push(`open ${ws.readyState}`))
    ws.addEventListener('message', event => log.push(`message ${event.data}`))
    ws.addEventListener('error', event => log.push(`error ${event instanceof ErrorEvent} ${(event as ErrorEvent).message} ${ws.readyState}`))
    ws.addEventListener('close', event => log.push(`close ${event instanceof CloseEvent} ${event.code} ${JSON.stringify(event.reason)} ${event.wasClean} ${ws.readyState}`))
    return log
  }

  test('keeps what arrives with the handshake for a listener added after open', async () => {
    for (let round = 0; round < 10; round++) {
      const ws = await opened()
      const received: unknown[] = []
      await new Promise<void>((resolve) => {
        ws.onmessage = ({ data }) => { if (received.push(data) === 2) resolve() }
        setTimeout(resolve, 1000)
      })
      expect(received).toEqual(['one', 'two'])
      ws.close()
    }
  })

  test('runs the promise jobs of one event before the next', async () => {
    const ws = new WebSocket(url)
    const order: string[] = []
    ws.addEventListener('message', ({ data }) => {
      order.push(data)
      void Promise.resolve().then(() => undefined).then(() => order.push(`${data} job`))
    })
    await Bun.sleep(150)
    expect(order).toEqual(['one', 'one job', 'two', 'two job'])
    ws.send('jobs')
    ws.send('after')
    await Bun.sleep(150)
    expect(served).toEqual(['jobs', 'job', 'after'])
    ws.close()
  })

  test('sets the target and runs on-handlers in turn with the listeners', async () => {
    const ws = new WebSocket(url)
    const log: unknown[] = []
    ws.addEventListener('open', () => log.push('before'))
    ws.onopen = () => log.push('replaced')
    ws.addEventListener('open', () => log.push('after'))
    ws.onopen = function (event) { log.push(event.target === ws, event.currentTarget === ws, this === ws) }
    let origin = ''
    ws.onmessage = (event) => { origin = event.origin }
    await Bun.sleep(150)
    expect(log).toEqual(['before', true, true, true, 'after'])
    expect(origin).toBe(`ws://127.0.0.1:${server.port}`)
    ws.onmessage = null
    expect(ws.onmessage).toBeNull()
    expect([ws.OPEN, WebSocket.CLOSED, Object.prototype.toString.call(ws), ws.binaryType]).toEqual([1, 3, '[object WebSocket]', 'nodebuffer'])
    ws.close()
  })

  test('sends every kind of data, pings and pongs', async () => {
    const ws = await opened()
    ws.send(new Blob(['blob']))
    ws.send('text')
    ws.send(new Uint8Array([0, 1, 2, 3, 4, 5, 6]).subarray(1, 6))
    ws.send(new Uint8Array([7]).buffer)
    ws.ping('hi')
    ws.pong('ho')
    await Bun.sleep(150)
    ws.close(4000, 'bye')
    expect(ws.readyState).toBe(2)
    await Bun.sleep(100)
    expect(served).toEqual([[98, 108, 111, 98], 'text', [1, 2, 3, 4, 5], [7], 'ping hi', 'pong ho', 'close 4000 bye'])
  })

  test('closes after the call that asked for it', async () => {
    const ws = await opened()
    const log = watch(ws)
    ws.close(4000, 'bye')
    log.push(`called ${ws.readyState}`)
    await Bun.sleep(100)
    expect(log).toEqual(['called 2', 'close true 4000 "bye" true 3'])
    expect(() => new WebSocket(url).close(3000, 'x'.repeat(124))).toThrow('123')

    const ended = await opened()
    const ending = watch(ended)
    ended.terminate()
    await Bun.sleep(100)
    expect(ending).toEqual(['close true 1006 "" false 3'])
  })

  test('says why a connection failed', async () => {
    const early = new WebSocket(url)
    const refused = new WebSocket('ws://127.0.0.1:1')
    const forbidden = new WebSocket(`ws://127.0.0.1:${server.port}/no`)
    const logs = [early, refused, forbidden].map(watch)
    early.close()
    expect(early.readyState).toBe(2)
    expect(() => new WebSocket(url).send('early')).toThrow()
    await Bun.sleep(300)
    const failed = (address: string, why: string) => [`error true WebSocket connection to '${address}' failed: ${why} 3`, 'close true 1006 "" false 3']
    expect(logs[0]).toEqual(failed(url, 'WebSocket is closed before the connection is established'))
    expect(logs[1]).toEqual(failed('ws://127.0.0.1:1/', 'Failed to connect'))
    expect(logs[2]).toEqual(failed(`ws://127.0.0.1:${server.port}/no`, 'Expected 101 status code: 403'))
  })

  test('sends its headers and protocols, and nothing that could forge one', async () => {
    const ws = await opened(url.replace('ws:', 'http:'), { headers: { 'authorization': 'Bearer x', 'X-A': '1' }, protocols: ['p1', 'p2'] } as never)
    expect(ws.url).toBe(url)
    expect(headers).toMatchObject({ 'authorization': 'Bearer x', 'x-a': '1', 'sec-websocket-protocol': 'p1, p2', 'host': `127.0.0.1:${server.port}` })
    ws.close()
    expect(() => new WebSocket(url, { headers: { a: 'x\r\nInjected: 1' } } as never)).toThrow(TypeError)
    for (const [address, protocols] of [['nope'], ['ftp://x'], [`${url}#part`], [url, ['a', 'a']], [url, 'a b']] as Array<[string, string?]>)
      expect(() => new WebSocket(address, protocols)).toThrow()
  })

  test('encrypts a wss: connection from its first byte', async () => {
    let first = -1
    const listener = createServer(socket => socket.once('data', (data) => {
      first = data[0]!
      socket.destroy()
    }))
    await new Promise<void>(resolve => listener.listen(0, '127.0.0.1', () => resolve()))
    const { port } = listener.address() as { port: number }
    const ws = new WebSocket(`wss://127.0.0.1:${port}/`, { headers: { authorization: 'secret' } } as never)
    await new Promise<void>((resolve) => { ws.onclose = () => resolve() })
    listener.close()
    // 22 opens a TLS handshake; a request sent in the clear opens with G.
    expect(first).toBe(22)
  })
})
