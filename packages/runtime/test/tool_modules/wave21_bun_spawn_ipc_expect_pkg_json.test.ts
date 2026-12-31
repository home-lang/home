import { describe, expect, test } from 'bun:test'
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Wave 21: Bun.spawn IPC, expect customMessage, and Bun package.json resolution', () => {
  test('Bun.spawn supports bidirectional IPC with default advanced serialization', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave21-ipc-adv-'))
    try {
      const worker = join(dir, 'worker.ts')
      writeFileSync(worker, [
        'if (typeof process.send !== "function") throw new Error("missing process.send")',
        'process.on("message", (msg: unknown) => {',
        '  if (msg instanceof Map) {',
        '    process.send({ echoed: msg.get("cmd"), isMap: true, big: 42n })',
        '  } else if (msg === "stop") {',
        '    process.send("captured")',
        '    process.disconnect?.()',
        '  }',
        '})',
        'process.send("ready")',
      ].join('\n'))

      const received: unknown[] = []
      const ready = Promise.withResolvers<void>()
      const echoed = Promise.withResolvers<{ echoed: string, isMap: boolean, big: bigint }>()
      const captured = Promise.withResolvers<void>()

      const proc = Bun.spawn([process.execPath, worker], {
        stdout: 'pipe',
        stderr: 'pipe',
        ipc(message, subprocess) {
          expect(subprocess).toBe(proc)
          received.push(message)
          if (message === 'ready') ready.resolve()
          else if (message === 'captured') captured.resolve()
          else if (message && typeof message === 'object' && 'echoed' in message) {
            echoed.resolve(message as { echoed: string, isMap: boolean, big: bigint })
          }
        },
      })

      expect(proc.connected).toBe(true)
      expect(proc.killed).toBe(false)
      await ready.promise
      proc.send(new Map([['cmd', 'start']]))
      const reply = await echoed.promise
      expect(reply.echoed).toBe('start')
      expect(reply.isMap).toBe(true)
      expect(reply.big).toBe(42n)

      proc.send('stop')
      await captured.promise
      const exitCode = await proc.exited
      expect(exitCode).toBe(0)
      expect(proc.connected).toBe(false)
      expect(received[0]).toBe('ready')
      expect(received[received.length - 1]).toBe('captured')
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('Bun.spawn supports explicit json IPC serialization and queued parent sends', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave21-ipc-json-'))
    try {
      const worker = join(dir, 'worker.ts')
      writeFileSync(worker, [
        'process.on("message", (msg: { seq: number }) => {',
        '  process.send({ ack: msg.seq })',
        '  if (msg.seq === 2) process.disconnect?.()',
        '})',
      ].join('\n'))

      const acks: number[] = []
      const done = Promise.withResolvers<void>()
      const proc = Bun.spawn([process.execPath, worker], {
        serialization: 'json',
        stdout: 'pipe',
        stderr: 'pipe',
        ipc(message) {
          const obj = message as { ack: number }
          acks.push(obj.ack)
          if (obj.ack === 2) done.resolve()
        },
      })

      // Send before child connects to verify parent outbound queueing
      proc.send({ seq: 1 })
      proc.send({ seq: 2 })
      await done.promise
      expect(await proc.exited).toBe(0)
      expect(acks).toEqual([1, 2])
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('Bun.spawn tracks killed state and disconnects cleanly', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave21-ipc-kill-'))
    try {
      const worker = join(dir, 'worker.ts')
      writeFileSync(worker, [
        'process.on("message", () => {})',
        'process.send?.("up")',
        'setInterval(() => {}, 1000)',
      ].join('\n'))

      const up = Promise.withResolvers<void>()
      const proc = Bun.spawn([process.execPath, worker], {
        stdout: 'pipe',
        stderr: 'pipe',
        ipc(message) {
          if (message === 'up') up.resolve()
        },
      })
      await up.promise
      proc.disconnect()
      expect(proc.connected).toBe(false)
      proc.kill('SIGKILL')
      await proc.exited
      expect(proc.killed).toBe(true)
      expect(() => proc.send('late')).toThrow('after the process has exited')
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('expect(actual, customMessage) includes custom message on sync, negated, and async failures', async () => {
    let syncErr: Error | undefined
    try {
      expect(1, 'stderr: startup failed').toBe(0)
    } catch (e) {
      syncErr = e as Error
    }
    expect(syncErr).toBeDefined()
    expect(syncErr!.message).toContain('stderr: startup failed')
    expect(syncErr!.message).toContain('Expected 1 to be 0')

    let notErr: Error | undefined
    try {
      expect('ok', 'should not match ok').not.toBe('ok')
    } catch (e) {
      notErr = e as Error
    }
    expect(notErr).toBeDefined()
    expect(notErr!.message).toContain('should not match ok')

    let emptyErr: Error | undefined
    try {
      expect(1, '').toBe(2)
    } catch (e) {
      emptyErr = e as Error
    }
    expect(emptyErr).toBeDefined()
    expect(emptyErr!.message).toStartWith('Expected 1 to be 2')

    let resolvesErr: Error | undefined
    try {
      await expect(Promise.resolve(1), 'async detail').resolves.toBe(2)
    } catch (e) {
      resolvesErr = e as Error
    }
    expect(resolvesErr).toBeDefined()
    expect(resolvesErr!.message).toContain('async detail')

    let rejectsErr: Error | undefined
    try {
      await expect(Promise.resolve('ok'), 'expected rejection detail').rejects.toThrow()
    } catch (e) {
      rejectsErr = e as Error
    }
    expect(rejectsErr).toBeDefined()
    expect(rejectsErr!.message).toContain('expected rejection detail')
  })

  test('import.meta.resolve resolves <pkg>/package.json when exports omits it, while blocking other unexported subpaths', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave21-pkg-json-'))
    try {
      const pkgDir = join(dir, 'node_modules', 'demo-hono')
      mkdirSync(pkgDir, { recursive: true })
      writeFileSync(join(pkgDir, 'package.json'), JSON.stringify({
        name: 'demo-hono',
        version: '4.13.12',
        exports: { '.': './index.js' },
      }))
      writeFileSync(join(pkgDir, 'index.js'), 'export const ok = true\n')
      writeFileSync(join(pkgDir, 'secret.js'), 'export const secret = true\n')
      const probe = join(dir, 'probe.ts')
      writeFileSync(probe, [
        'import { fileURLToPath } from "node:url"',
        'const pkgPath = fileURLToPath(import.meta.resolve("demo-hono/package.json"))',
        'let blockedCode = ""',
        'try {',
        '  import.meta.resolve("demo-hono/secret.js")',
        '} catch (e: any) {',
        '  blockedCode = String(e?.code || e?.message || "err")',
        '}',
        'console.log(JSON.stringify({ pkgPath, blockedCode }))',
      ].join('\n'))

      const run = Bun.spawnSync([process.execPath, probe], {
        cwd: dir,
        stdout: 'pipe',
        stderr: 'pipe',
      })
      expect(run.exitCode, run.stderr.toString()).toBe(0)
      const parsed = JSON.parse(run.stdout.toString().trim()) as { pkgPath: string, blockedCode: string }
      expect(parsed.pkgPath).toEndWith('/node_modules/demo-hono/package.json')
      expect(parsed.blockedCode).toBe('ERR_PACKAGE_PATH_NOT_EXPORTED')
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
