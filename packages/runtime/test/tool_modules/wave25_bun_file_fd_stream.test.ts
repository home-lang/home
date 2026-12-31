import { describe, expect, test } from 'bun:test'
import { dlopen, FFIType, ptr } from 'bun:ffi'
import { closeSync, mkdtempSync, openSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const isPosix = process.platform === 'darwin' || process.platform === 'linux'

function openLibc() {
  const path = process.platform === 'darwin' ? '/usr/lib/libSystem.B.dylib' : 'libc.so.6'
  return dlopen(path, {
    pipe: { args: [FFIType.ptr], returns: FFIType.i32 },
    write: { args: [FFIType.i32, FFIType.ptr, FFIType.u64], returns: FFIType.i64 },
    close: { args: [FFIType.i32], returns: FFIType.i32 },
    fcntl: { args: [FFIType.i32, FFIType.i32, FFIType.i32], returns: FFIType.i32 },
  })
}

const F_GETFD = 1
const F_GETFL = 3
const F_SETFL = 4
const O_NONBLOCK = process.platform === 'darwin' ? 0x0004 : 0x0800

describe('Bun.file(fd) async streaming and metadata', () => {
  test('regular-file fd reads text, bytes, slice, and keeps fd open', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-bun-file-fd-'))
    const filePath = join(dir, 'sample.txt')
    writeFileSync(filePath, '0123456789')
    try {
      const fd1 = openSync(filePath, 'r')
      try {
        const f = Bun.file(fd1)
        expect(f.name).toBeUndefined()
        expect(f.type).toBe('application/octet-stream')
        expect(f.size).toBe(10)
        expect(await f.exists()).toBe(true)
        expect(await f.text()).toBe('0123456789')
        expect(await f.exists()).toBe(true)
      } finally {
        closeSync(fd1)
      }

      const fd2 = openSync(filePath, 'r')
      try {
        expect(await Bun.file(fd2).slice(2, 5).text()).toBe('234')
      } finally {
        closeSync(fd2)
      }

      const emptyPath = join(dir, 'empty.txt')
      writeFileSync(emptyPath, '')
      const fd3 = openSync(emptyPath, 'r')
      try {
        expect(await Bun.file(fd3).text()).toBe('')
      } finally {
        closeSync(fd3)
      }
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('streams non-blocking POSIX pipe asynchronously without blocking timers', async () => {
    if (!isPosix) return
    const libc = openLibc()
    const fds = new Int32Array(2)
    expect(libc.symbols.pipe(ptr(fds))).toBe(0)
    const rfd = fds[0]!
    const wfd = fds[1]!
    const flags = libc.symbols.fcntl(rfd, F_GETFL, 0)
    expect(libc.symbols.fcntl(rfd, F_SETFL, flags | O_NONBLOCK)).toBe(0)

    try {
      const f = Bun.file(rfd)
      expect(f.name).toBeUndefined()
      expect(f.size).toBe(Infinity)
      expect(await f.exists()).toBe(true)

      const reader = f.stream().getReader()
      let timerTicks = 0
      const interval = setInterval(() => {
        timerTicks++
      }, 5)

      setTimeout(() => {
        const b = new Uint8Array([42, 43])
        libc.symbols.write(wfd, ptr(b), b.byteLength)
      }, 25)

      setTimeout(() => {
        const b = new Uint8Array([44])
        libc.symbols.write(wfd, ptr(b), b.byteLength)
        libc.symbols.close(wfd)
      }, 60)

      const received: number[] = []
      while (true) {
        const { done, value } = await reader.read()
        if (done) break
        for (const byte of value) received.push(byte)
      }
      clearInterval(interval)

      expect(received).toEqual([42, 43, 44])
      expect(timerTicks).toBeGreaterThanOrEqual(2)
      // Caller still owns rfd after EOF.
      expect(libc.symbols.fcntl(rfd, F_GETFD, 0)).toBeGreaterThanOrEqual(0)
    } finally {
      libc.symbols.close(rfd)
    }
  })

  test('streams blocking POSIX pipe asynchronously and cancel() leaves fd open', async () => {
    if (!isPosix) return
    const libc = openLibc()
    const fds = new Int32Array(2)
    expect(libc.symbols.pipe(ptr(fds))).toBe(0)
    const rfd = fds[0]!
    const wfd = fds[1]!

    try {
      const reader = Bun.file(rfd).stream().getReader()
      setTimeout(() => {
        const msg = new TextEncoder().encode('wake')
        libc.symbols.write(wfd, ptr(msg), msg.byteLength)
      }, 25)

      const first = await reader.read()
      expect(first.done).toBe(false)
      expect(new TextDecoder().decode(first.value)).toBe('wake')

      // Cancel while another read is pending; must resolve cleanly without closing rfd.
      const pending = reader.read()
      setTimeout(() => {
        void reader.cancel()
      }, 20)
      const second = await pending
      expect(second.done).toBe(true)
      expect(libc.symbols.fcntl(rfd, F_GETFD, 0)).toBeGreaterThanOrEqual(0)
    } finally {
      libc.symbols.close(rfd)
      libc.symbols.close(wfd)
    }
  })

  test('Bun.file(pipeFd).text() drains async pipe until write end closes', async () => {
    if (!isPosix) return
    const libc = openLibc()
    const fds = new Int32Array(2)
    expect(libc.symbols.pipe(ptr(fds))).toBe(0)
    const rfd = fds[0]!
    const wfd = fds[1]!

    try {
      setTimeout(() => {
        const p1 = new TextEncoder().encode('hello ')
        libc.symbols.write(wfd, ptr(p1), p1.byteLength)
      }, 20)
      setTimeout(() => {
        const p2 = new TextEncoder().encode('pipe')
        libc.symbols.write(wfd, ptr(p2), p2.byteLength)
        libc.symbols.close(wfd)
      }, 45)

      const text = await Bun.file(rfd).text()
      expect(text).toBe('hello pipe')
    } finally {
      libc.symbols.close(rfd)
    }
  })
})
