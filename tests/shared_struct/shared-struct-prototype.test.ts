import { describe, expect, test } from 'bun:test'
import { dlopen, FFIType, ptr } from 'bun:ffi'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { Worker } from 'node:worker_threads'

// RFC D014 / #812 prototype:
// Two JS Worker threads and one Home-native OS thread concurrently mutate a
// single SharedArrayBuffer-backed `SharedCounterStruct` under the same atomic
// mutex word at byte offset 12, verifying zero lost updates.

const REPO_ROOT = resolve(import.meta.dir, '../..')
const SHARED_STRUCT_ZIG = join(REPO_ROOT, 'packages/threading/src/shared_struct.zig')

const WORKER_SCRIPT = `
const { parentPort, workerData } = require('node:worker_threads');
const { sab, iterations, deltaA, deltaB } = workerData;
const headerI32 = new Int32Array(sab, 0, 4);
const fieldsI64 = new BigInt64Array(sab, 16, 3);
const dA = BigInt(deltaA);
const dB = BigInt(deltaB);

for (let i = 0; i < iterations; i++) {
  // Acquire shared mutex at header.lock (Int32 index 3 == byte offset 12)
  while (Atomics.compareExchange(headerI32, 3, 0, 1) !== 0) {
    // Backoff while Home-native thread or peer worker holds lock
  }
  const a = fieldsI64[0];
  const b = fieldsI64[1];
  const ops = fieldsI64[2];
  fieldsI64[0] = a + dA;
  fieldsI64[1] = b + dB;
  fieldsI64[2] = ops + 1n;
  Atomics.store(headerI32, 3, 0);
}
parentPort.postMessage('done');
`

function buildSharedStructLib(dir: string): string {
  const ext = process.platform === 'darwin' ? 'dylib' : 'so'
  const outLib = join(dir, `libhome_shared_struct.${ext}`)
  const proc = Bun.spawnSync(
    ['zig', 'build-lib', '-dynamic', '-lc', `-femit-bin=${outLib}`, SHARED_STRUCT_ZIG],
    { cwd: REPO_ROOT, stdout: 'pipe', stderr: 'pipe' },
  )
  if (proc.exitCode !== 0) {
    throw new Error(`zig build-lib failed: ${proc.stderr.toString()}`)
  }
  return outLib
}

function runJsWorker(sab: SharedArrayBuffer, iterations: number, deltaA: number, deltaB: number): Promise<void> {
  return new Promise<void>((res, rej) => {
    const worker = new Worker(WORKER_SCRIPT, {
      eval: true,
      workerData: { sab, iterations, deltaA, deltaB },
    })
    worker.once('message', () => {
      worker.terminate().then(() => res(), rej)
    })
    worker.once('error', (err) => {
      worker.terminate().finally(() => rej(err))
    })
  })
}

describe('RFC D014 / #812: shared objects across JS workers and Home-native threads', () => {
  test('two JS workers and one Home-native thread mutate one shared struct under a mutex with zero lost updates', async () => {
    const tmp = mkdtempSync(join(tmpdir(), 'home-812-shared-struct-'))
    try {
      const libPath = buildSharedStructLib(tmp)
      const lib = dlopen(libPath, {
        home_shared_struct_init: {
          args: [FFIType.ptr],
          returns: FFIType.i32,
        },
        home_shared_struct_spawn_mutator: {
          args: [FFIType.ptr, FFIType.u32, FFIType.i64, FFIType.i64],
          returns: FFIType.ptr,
        },
        home_shared_struct_join: {
          args: [FFIType.ptr],
          returns: FFIType.i32,
        },
      })
      try {
        // Canonical D014 layout: 16-byte SharedHeader + 3 x i64 payload fields = 40 bytes
        const sab = new SharedArrayBuffer(40)
        const rawBytes = new Uint8Array(sab)
        const sabPtr = ptr(rawBytes)
        expect(sabPtr).not.toBe(0)

        expect(lib.symbols.home_shared_struct_init(sabPtr)).toBe(0)

        const iterations = 40_000
        const w1Done = runJsWorker(sab, iterations, 2, 3)
        const w2Done = runJsWorker(sab, iterations, 5, 7)

        // Launch 1 real Home-native OS thread mutating the exact same SharedArrayBuffer memory
        const nativeHandle = lib.symbols.home_shared_struct_spawn_mutator(sabPtr, iterations, 11n, 13n)
        expect(nativeHandle).not.toBe(0)

        await Promise.all([w1Done, w2Done])
        expect(lib.symbols.home_shared_struct_join(nativeHandle)).toBe(0)

        const headerU32 = new Uint32Array(sab, 0, 4)
        const fieldsI64 = new BigInt64Array(sab, 16, 3)

        expect(headerU32[0]).toBe(0x484F4D45) // "HOME"
        expect(headerU32[2]).toBe(1) // refcount restored to 1 after native thread join
        expect(headerU32[3]).toBe(0) // mutex unlocked
        expect(fieldsI64[0]).toBe(BigInt(iterations) * BigInt(2 + 5 + 11))
        expect(fieldsI64[1]).toBe(BigInt(iterations) * BigInt(3 + 7 + 13))
        expect(fieldsI64[2]).toBe(BigInt(iterations) * 3n)
      }
      finally {
        lib.close()
      }
    }
    finally {
      rmSync(tmp, { recursive: true, force: true })
    }
  })
})
