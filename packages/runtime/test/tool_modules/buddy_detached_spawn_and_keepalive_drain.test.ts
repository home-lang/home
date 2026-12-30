import { describe, expect, test } from 'bun:test'
import { spawn } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import http from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Detached spawn lifecycle and HTTP keep-alive drain cleanup', () => {
  test('child_process.spawn with detached:true and stdio:ignore emits exit and close with real exit codes', async () => {
    const run = (code: number) => new Promise<{ exitCode: number | null, closeCode: number | null, signal: NodeJS.Signals | null }>((resolve, reject) => {
      const child = spawn('sh', ['-c', `exit ${code}`], { detached: true, stdio: 'ignore' })
      let exitCode: number | null = null
      child.once('error', reject)
      child.once('exit', (c) => { exitCode = c })
      child.once('close', (c, sig) => resolve({ exitCode, closeCode: c, signal: sig }))
    })

    expect(await run(0)).toEqual({ exitCode: 0, closeCode: 0, signal: null })
    expect(await run(7)).toEqual({ exitCode: 7, closeCode: 7, signal: null })
  })

  test('detached shell child runs in its own process group and terminates cleanly via process.kill(-pid, SIGKILL)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-detached-pg-'))
    try {
      const started = join(dir, 'started')
      const fellThrough = join(dir, 'fell-through')
      const child = spawn(
        `touch "${started}" && sleep 60 && touch "${fellThrough}"`,
        [],
        { shell: true, detached: true, stdio: 'ignore' },
      )
      const closed = new Promise<{ code: number | null, signal: NodeJS.Signals | null }>((resolve, reject) => {
        child.once('error', reject)
        child.once('close', (code, signal) => resolve({ code, signal }))
      })

      for (let i = 0; i < 300 && !existsSync(started); i++) {
        await Bun.sleep(10)
      }
      expect(existsSync(started)).toBe(true)
      expect(typeof child.pid).toBe('number')

      process.kill(-child.pid!, 'SIGKILL')
      const res = await closed
      expect(res.code).toBeNull()
      expect(res.signal).toBe('SIGKILL')
      expect(existsSync(fellThrough)).toBe(false)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('detached child with unref() allows parent process to exit while detached child stays alive', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-detached-unref-'))
    let grandchildPid = 0
    try {
      const launcher = join(dir, 'launcher.mjs')
      const pidFile = join(dir, 'grandchild.pid')
      writeFileSync(launcher, [
        'import { spawn } from "node:child_process";',
        'import { writeFileSync } from "node:fs";',
        'const child = spawn("sh", ["-c", "sleep 30"], { detached: true, stdio: "ignore" });',
        `writeFileSync(${JSON.stringify(pidFile)}, String(child.pid));`,
        'child.unref();',
      ].join('\n'))

      const run = Bun.spawnSync([process.execPath, launcher], {
        cwd: dir,
        stdout: 'pipe',
        stderr: 'pipe',
      })
      expect(run.exitCode, run.stderr.toString()).toBe(0)
      grandchildPid = Number(readFileSync(pidFile, 'utf8').trim())
      expect(grandchildPid).toBeGreaterThan(0)
      // Verify grandchild survived parent exit
      expect(() => process.kill(grandchildPid, 0)).not.toThrow()
    } finally {
      if (grandchildPid > 0) {
        try { process.kill(-grandchildPid, 'SIGKILL') } catch {}
        try { process.kill(grandchildPid, 'SIGKILL') } catch {}
      }
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('Bun.spawn with detached:true and stdio:ignore awaits real non-zero exit code', async () => {
    const proc = Bun.spawn(['sh', '-c', 'sleep 0.05; exit 7'], {
      detached: true,
      stdout: 'ignore',
      stderr: 'ignore',
    })
    const code = await proc.exited
    expect(code).toBe(7)
    expect(proc.exitCode).toBe(7)
  })

  test('HTTP keep-alive ServerResponse cleans up socket drain listeners on response end', async () => {
    let maxDrainListeners = 0
    let lastSocket: any = null
    const chunk = Buffer.alloc(64 * 1024, 0x61)
    const server = http.createServer((_req, res) => {
      lastSocket = res.socket
      res.writeHead(200, { 'content-type': 'application/octet-stream', 'content-length': String(chunk.byteLength) })
      res.write(chunk)
      res.end()
      if (res.socket && typeof res.socket.listenerCount === 'function') {
        maxDrainListeners = Math.max(maxDrainListeners, res.socket.listenerCount('drain'))
      }
    })
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
    const addr = server.address() as { port: number }
    const agent = new http.Agent({ keepAlive: true, maxSockets: 1 })
    try {
      for (let i = 0; i < 15; i++) {
        await new Promise<void>((resolve, reject) => {
          const req = http.get({ host: '127.0.0.1', port: addr.port, path: `/r/${i}`, agent }, (res) => {
            res.resume()
            res.once('end', resolve)
          })
          req.once('error', reject)
        })
      }
      expect(maxDrainListeners).toBeLessThanOrEqual(2)
      if (lastSocket && typeof lastSocket.listenerCount === 'function') {
        expect(lastSocket.listenerCount('drain')).toBe(0)
      }
    } finally {
      agent.destroy()
      await new Promise<void>(resolve => server.close(() => resolve()))
    }
  })
})
