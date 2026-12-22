import { describe, expect, test } from 'bun:test'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { CFunction, CString, dlopen, FFIType, linkSymbols, ptr, read, suffix, toArrayBuffer } from 'bun:ffi'

const LIBC_PATH = process.platform === 'darwin'
  ? 'libSystem.B.dylib'
  : process.platform === 'linux'
    ? 'libc.so.6'
    : ''

const LIBM_PATH = process.platform === 'darwin'
  ? 'libSystem.B.dylib'
  : process.platform === 'linux'
    ? 'libm.so.6'
    : ''

describe('bun:ffi native POSIX adapter', () => {
  test('exposes platform suffix, FFIType codes, ptr() offsets, CString, toArrayBuffer, and read.*', () => {
    expect(suffix).toBe(process.platform === 'darwin' ? 'dylib' : process.platform === 'win32' ? 'dll' : 'so')
    expect(FFIType.ptr).toBe(12)
    expect(FFIType.u64).toBe(8)
    expect(FFIType.bool).toBe(11)

    const buf = Buffer.alloc(32)
    buf.write('hello\0world\0', 0, 'utf8')
    const subView = new BigUint64Array(buf.buffer, buf.byteOffset + 16, 1)
    subView[0] = 0x123456789abcdef0n

    const baseAddr = ptr(buf)
    expect(typeof baseAddr).toBe('number')
    expect(baseAddr).toBeGreaterThan(0)
    expect(ptr(buf, 6)).toBe(baseAddr + 6)
    expect(ptr(subView)).toBe(baseAddr + 16)

    const cs = new CString(baseAddr)
    expect(cs.length).toBe(5)
    expect(String(cs)).toBe('hello')
    expect(`${new CString(baseAddr, 6)}`).toBe('world')

    const ab = toArrayBuffer(baseAddr, 0, 5)
    expect(ab instanceof ArrayBuffer).toBe(true)
    expect(ab.byteLength).toBe(5)
    expect(Buffer.from(ab).toString('utf8')).toBe('hello')

    expect(read.u8(baseAddr, 0)).toBe('h'.charCodeAt(0))
    expect(read.u64(baseAddr, 16)).toBe(0x123456789abcdef0n)
  })

  if (LIBC_PATH) {
    test('dlopen calls real libc functions, mutates TypedArray out-buffers in place, and handles NULL pointers', () => {
      const libc = dlopen(LIBC_PATH, {
        strlen: { args: [FFIType.ptr], returns: FFIType.u64 },
        strchr: { args: [FFIType.ptr, FFIType.i32], returns: FFIType.ptr },
        memcpy: { args: [FFIType.ptr, FFIType.ptr, FFIType.u64], returns: FFIType.ptr },
      })
      try {
        const src = Buffer.from('stacks-dtsx-ffi\0', 'utf8')
        expect(libc.symbols.strlen(src)).toBe(15n)

        const hit = libc.symbols.strchr(src, 'd'.charCodeAt(0))
        expect(hit).toBe(ptr(src) + 7)
        expect(libc.symbols.strchr(src, 'z'.charCodeAt(0))).toBeNull()

        // Verify live in-place mutation of sub-offset TypedArray views (mirrors zig-dtsx outMeta)
        const arena = Buffer.alloc(64)
        const dstView = new Uint8Array(arena.buffer, arena.byteOffset + 24, 16)
        const ret = libc.symbols.memcpy(dstView, src, 15n)
        expect(ret).toBe(ptr(dstView))
        expect(Buffer.from(dstView.subarray(0, 15)).toString('utf8')).toBe('stacks-dtsx-ffi')

        // CFunction & linkSymbols over resolved native symbol pointer
        const fn = CFunction({
          ptr: libc.symbols.strlen.ptr,
          args: [FFIType.cstring],
          returns: FFIType.u64_fast,
        })
        expect(fn('hello-cstring')).toBe(13)

        const linked = linkSymbols({
          fastLen: { ptr: libc.symbols.strlen.ptr, args: [FFIType.cstring], returns: FFIType.u64_fast },
        })
        expect(linked.symbols.fastLen('abcde')).toBe(5)
        linked.close()
      } finally {
        libc.close()
      }
    })

    test('dlopen supports f64 math trampolines and rejects missing symbols honestly', () => {
      const libm = dlopen(LIBM_PATH, {
        cos: { args: [FFIType.f64], returns: FFIType.f64 },
        fmod: { args: [FFIType.f64, FFIType.f64], returns: FFIType.f64 },
      })
      try {
        expect(Math.abs(libm.symbols.cos(0) - 1)).toBeLessThan(1e-12)
        expect(Math.abs(libm.symbols.fmod(7.5, 2.0) - 1.5)).toBeLessThan(1e-12)
      } finally {
        libm.close()
      }

      let missingErr: any = null
      try {
        dlopen(LIBC_PATH, {
          __home_definitely_nonexistent_ffi_symbol__: { args: [], returns: FFIType.void },
        })
      } catch (err) {
        missingErr = err
      }
      expect(missingErr).toBeInstanceOf(TypeError)
      expect(missingErr.code).toBe('ERR_INVALID_ARG_TYPE')
    })

    test('dlopen marshals >8 mixed-width stack arguments (i32, i16, bool, f64) accurately across C ABI', () => {
      const ccCheck = spawnSync('/usr/bin/cc', ['--version'], { stdio: 'ignore' })
      if (ccCheck.status !== 0) return

      const dir = mkdtempSync(join(tmpdir(), 'home-ffi-abi-'))
      try {
        const cFile = join(dir, 'abi_mix.c')
        const libFile = join(dir, `libabi_mix.${suffix}`)
        writeFileSync(
          cFile,
          `double home_test_mixed_13(
            int a0, int a1, int a2, int a3, int a4, int a5, int a6, int a7,
            int s_i32, short s_i16, _Bool s_bool, int s_last, double f0
          ) {
            return (double)(a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + s_i32 + s_i16 + (s_bool ? 100 : 0) + s_last) + f0;
          }
          `,
        )
        const build = spawnSync('/usr/bin/cc', ['-shared', '-fPIC', '-O2', cFile, '-o', libFile])
        expect(build.status).toBe(0)

        const lib = dlopen(libFile, {
          home_test_mixed_13: {
            args: [
              FFIType.i32, FFIType.i32, FFIType.i32, FFIType.i32,
              FFIType.i32, FFIType.i32, FFIType.i32, FFIType.i32,
              FFIType.i32, FFIType.i16, FFIType.bool, FFIType.i32, FFIType.f64,
            ],
            returns: FFIType.f64,
          },
        })
        try {
          const sum = lib.symbols.home_test_mixed_13(1, 2, 3, 4, 5, 6, 7, 8, 1000, -25, true, 500, 0.5)
          // 1+2+3+4+5+6+7+8 = 36; + 1000 - 25 + 100 + 500 + 0.5 = 1611.5
          expect(sum).toBe(1611.5)
        } finally {
          lib.close()
        }
      } finally {
        rmSync(dir, { recursive: true, force: true })
      }
    })
  }
})
