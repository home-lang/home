import { expect, test } from 'bun:test'
import { unlinkSync, writeFileSync } from 'node:fs'
import { connect } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const MB = 1024 * 1024

/** Asks for a path and reads nothing until `read` is called. */
function stalledRequest(port: number, path: string) {
  const socket = connect(port, '127.0.0.1')
  let bytes = 0
  const closed = new Promise<void>(resolve => socket.on('close', () => resolve()))
  socket.on('error', () => {})
  socket.on('connect', () => {
    socket.pause()
    socket.write(`GET ${path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n`)
  })
  return {
    close: () => socket.destroy(),
    async read() {
      socket.on('data', (chunk: Uint8Array) => { bytes += chunk.byteLength })
      socket.resume()
      await closed
      return bytes
    },
  }
}

async function serving(fetch: (path: string) => Response, run: (port: number) => Promise<void>) {
  const server = Bun.serve({ port: 0, hostname: '127.0.0.1', fetch: r => fetch(new URL(r.url).pathname) })
  try { await run(server.port!) }
  finally { server.stop(true) }
}

test('a client that does not read keeps nobody else waiting', async () => {
  await serving(path => new Response(path === '/large' ? new Uint8Array(16 * MB) : 'ok'), async (port) => {
    const slow = stalledRequest(port, '/large')
    await Bun.sleep(100)
    const started = performance.now()
    for (let i = 0; i < 5; i++) expect(await fetch(`http://127.0.0.1:${port}/`).then(r => r.text())).toBe('ok')
    expect(performance.now() - started).toBeLessThan(2000)
    expect(await slow.read()).toBeGreaterThan(16 * MB)
  })
})

test('a file reaches a client that starts reading late', async () => {
  const file = join(tmpdir(), `home-slow-client-${process.pid}`)
  writeFileSync(file, new Uint8Array(8 * MB))
  try {
    await serving(() => new Response(Bun.file(file)), async (port) => {
      const slow = stalledRequest(port, '/')
      await Bun.sleep(100)
      expect(await slow.read()).toBeGreaterThan(8 * MB)
    })
  }
  finally { unlinkSync(file) }
})

test('a streamed body is read no faster than its client takes it', async () => {
  let made = 0
  const endless = () => new ReadableStream({
    async pull(controller) {
      await Bun.sleep(0)
      made += 64 * 1024
      controller.enqueue(new Uint8Array(64 * 1024))
    },
  })
  await serving(() => new Response(endless()), async (port) => {
    const slow = stalledRequest(port, '/')
    await Bun.sleep(700)
    const before = made
    await Bun.sleep(300)
    expect(before).toBeGreaterThan(0)
    expect(made - before).toBeLessThan(256 * 1024)
    slow.close()
  })
})

test('many requests at once are all answered', async () => {
  await serving(() => new Response('ok'), async (port) => {
    const answers = await Promise.all(Array.from({ length: 300 }, () => fetch(`http://127.0.0.1:${port}/`).then(r => r.text())))
    expect(answers.filter(answer => answer === 'ok').length).toBe(300)
  })
})
