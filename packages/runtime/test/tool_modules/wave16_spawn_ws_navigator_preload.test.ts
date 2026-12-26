import { describe, expect, test } from 'bun:test'
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Wave 16 runtime fixes: Bun.spawn ReadableStream, WebSocket binaryType, navigator, ESM resolveModule', () => {
  test('Bun.spawn stdout and stderr are instanceof ReadableStream and drain cleanly', async () => {
    const child = Bun.spawn([
      process.execPath,
      '-e',
      'console.log("stream-out-ok"); console.error("stream-err-ok");',
    ], { stdout: 'pipe', stderr: 'pipe' })

    expect(child.stdout instanceof ReadableStream).toBe(true)
    expect(child.stderr instanceof ReadableStream).toBe(true)

    // Verify third-party Response implementations (like happy-dom) that gate
    // on `body instanceof ReadableStream` drain stdout/stderr cleanly.
    async function readIfReadableStream(body: unknown): Promise<string> {
      if (!(body instanceof ReadableStream)) return String(body)
      const reader = body.getReader()
      const chunks: Uint8Array[] = []
      while (true) {
        const { done, value } = await reader.read()
        if (done) break
        if (value) chunks.push(value)
      }
      const total = chunks.reduce((n, c) => n + c.byteLength, 0)
      const merged = new Uint8Array(total)
      let off = 0
      for (const c of chunks) {
        merged.set(c, off)
        off += c.byteLength
      }
      return new TextDecoder().decode(merged)
    }

    const [stdout, stderr, exitCode] = await Promise.all([
      readIfReadableStream(child.stdout),
      new Response(child.stderr).text(),
      child.exited,
    ])
    expect(exitCode).toBe(0)
    expect(stdout).toContain('stream-out-ok')
    expect(stderr).toContain('stream-err-ok')
  })

  test('WebSocket defaults binaryType to nodebuffer and delivers binary frames as Buffer/ArrayBufferView', async () => {
    const server = Bun.serve({
      port: 0,
      hostname: '127.0.0.1',
      fetch(req, srv) {
        if (srv.upgrade(req)) return
        return new Response('ok')
      },
      websocket: {
        message(ws, msg) {
          ws.send(msg)
        },
      },
    })

    try {
      const ws = new WebSocket(`ws://127.0.0.1:${server.port}`)
      expect(ws.binaryType).toBe('nodebuffer')
      await new Promise<void>((resolve, reject) => {
        ws.addEventListener('open', () => resolve(), { once: true })
        ws.addEventListener('error', () => reject(new Error('ws error')), { once: true })
      })

      const received = new Promise<Uint8Array>((resolve, reject) => {
        const t = setTimeout(() => reject(new Error('binary timeout')), 3000)
        ws.addEventListener('message', (ev) => {
          clearTimeout(t)
          expect(ArrayBuffer.isView(ev.data)).toBe(true)
          const view = ev.data as ArrayBufferView
          resolve(new Uint8Array(view.buffer, view.byteOffset, view.byteLength))
        }, { once: true })
      })

      ws.send(new Uint8Array([9, 8, 7, 6]))
      const bytes = await received
      expect(Array.from(bytes)).toEqual([9, 8, 7, 6])
      ws.close()
    } finally {
      server.stop(true)
    }
  })

  test('globalThis.navigator is defined with standard runtime properties', () => {
    expect(typeof navigator).toBe('object')
    expect(typeof navigator.userAgent).toBe('string')
    expect(navigator.hardwareConcurrency).toBeGreaterThanOrEqual(1)
    expect(typeof navigator.maxTouchPoints).toBe('number')
  })

  test('Home.resolveModule resolves ESM-only packages via exports.import', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave16-esm-resolve-'))
    try {
      const pkgDir = join(dir, 'node_modules', 'esm-only-preload')
      mkdirSync(pkgDir, { recursive: true })
      writeFileSync(join(pkgDir, 'package.json'), JSON.stringify({
        name: 'esm-only-preload',
        type: 'module',
        exports: { '.': { import: './index.mjs' } },
      }))
      writeFileSync(join(pkgDir, 'index.mjs'), 'export const loaded = true;\n')
      const resolved = (globalThis as any).Home.resolveModule('esm-only-preload', join(dir, 'bunfig.toml'))
      expect(realpathSync(resolved)).toBe(realpathSync(join(pkgDir, 'index.mjs')))
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
