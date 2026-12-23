import { describe, expect, test } from 'bun:test'

describe('Bun.serve RFC 6455 WebSocket server and WebSocket client', () => {
  test('handles HTTP fallback, WebSocket upgrade with data, custom headers, text/binary echo, pub/sub, and clean close', async () => {
    const events: string[] = []
    let closeSyncObserved = false
    const server = Bun.serve({
      port: 0,
      hostname: '127.0.0.1',
      fetch(req, s) {
        const url = new URL(req.url)
        if (url.pathname === '/ws') {
          const ok = s.upgrade(req, {
            data: { token: req.headers.get('x-auth') || '' },
          })
          return ok ? undefined : new Response('upgrade failed', { status: 400 })
        }
        if (url.pathname === '/host-echo') {
          return Response.json({ host: req.headers.get('host'), url: req.url, ip: s.requestIP(req) })
        }
        return new Response('http-ok', { status: 200 })
      },
      websocket: {
        open(ws: any) {
          events.push(`open:${ws.data.token}`)
          ws.subscribe('room')
        },
        message(ws: any, msg: string | Buffer) {
          if (typeof msg === 'string') {
            if (msg === 'kick') {
              let closedBeforeReturn = false
              events.push('kicking')
              ws.close(1008, 'kicked')
              closedBeforeReturn = events.includes('close:1008:kicked')
              closeSyncObserved = closedBeforeReturn
              return
            }
            ws.send(`echo:${msg}`)
          } else {
            ws.send(Buffer.from(msg))
          }
        },
        close(_ws: any, code: number, reason: string) {
          events.push(`close:${code}:${reason}`)
        },
      },
    })

    try {
      expect(server.port).toBeGreaterThan(0)
      const httpRes = await fetch(`http://127.0.0.1:${server.port}/health`)
      expect(httpRes.status).toBe(200)
      expect(await httpRes.text()).toBe('http-ok')

      const hostRes = await fetch(`http://127.0.0.1:${server.port}/host-echo`, {
        headers: { Host: 'sub.localhost' },
      })
      expect(hostRes.status).toBe(200)
      const hostBody = await hostRes.json()
      expect(hostBody.host).toBe('sub.localhost')
      expect(hostBody.url).toBe('http://sub.localhost/host-echo')
      expect(hostBody.ip && typeof hostBody.ip.address).toBe('string')
      expect(hostBody.ip && hostBody.ip.port).toBeGreaterThan(0)

      const received: any[] = []
      const closed = new Promise<{ code: number, reason: string }>((resolve) => {
        const ws = new WebSocket(`ws://127.0.0.1:${server.port}/ws`, {
          headers: { 'x-auth': 'secret-token' },
        } as any)
        ws.binaryType = 'arraybuffer'
        ws.addEventListener('open', () => {
          ws.send('hello')
          ws.send(new Uint8Array([1, 2, 3, 4]))
          setTimeout(() => server.publish('room', 'broadcast-msg'), 20)
        })
        ws.addEventListener('message', (ev: any) => {
          if (typeof ev.data === 'string') {
            received.push(ev.data)
            if (ev.data === 'broadcast-msg') ws.send('kick')
          } else {
            received.push(Array.from(new Uint8Array(ev.data)))
          }
        })
        ws.addEventListener('close', (ev: any) => {
          resolve({ code: ev.code, reason: ev.reason })
        })
      })

      const closeInfo = await closed
      expect(received).toContain('echo:hello')
      expect(received).toContain('broadcast-msg')
      expect(received.some(x => Array.isArray(x) && x.join(',') === '1,2,3,4')).toBe(true)
      expect(closeInfo.code).toBe(1008)
      expect(closeInfo.reason).toBe('kicked')
      expect(events).toContain('open:secret-token')
      expect(closeSyncObserved).toBe(true)
    } finally {
      server.stop(true)
    }
  })

  test('client-initiated clean close delivers close code and reason to server', async () => {
    let serverClose: { code: number, reason: string } | null = null
    let resolveServerClose: () => void
    const serverClosedP = new Promise<void>(r => { resolveServerClose = r })
    const server = Bun.serve({
      port: 0,
      hostname: '127.0.0.1',
      fetch: (req, s) => (s.upgrade(req) ? undefined : new Response('ok')),
      websocket: {
        message() {},
        close(_ws: any, code: number, reason: string) {
          serverClose = { code, reason }
          resolveServerClose()
        },
      },
    })
    try {
      const ws = new WebSocket(`ws://127.0.0.1:${server.port}/`)
      await new Promise<void>(r => ws.addEventListener('open', () => r()))
      ws.close(1000, 'client-bye')
      await serverClosedP
      expect(serverClose).toEqual({ code: 1000, reason: 'client-bye' })
    } finally {
      server.stop(true)
    }
  })

  test('plain Bun.serve exposes server.requestIP(req) with real peer address and port', async () => {
    const server = Bun.serve({
      port: 0,
      hostname: '127.0.0.1',
      fetch(req, s) {
        return Response.json({ ip: s.requestIP(req) })
      },
    })
    try {
      const res = await fetch(`http://127.0.0.1:${server.port}/peer`)
      expect(res.status).toBe(200)
      const data = await res.json()
      expect(data.ip).toBeTruthy()
      expect(typeof data.ip.address).toBe('string')
      expect(data.ip.family).toBe('IPv4')
      expect(data.ip.port).toBeGreaterThan(0)
    } finally {
      server.stop(true)
    }
  })
})
