import { describe, expect, test } from 'bun:test'

describe('Bun.hash', () => {
  test('gives the values Bun gives', () => {
    const { hash } = Bun
    expect(hash('hello world')).toBe(0x668D5E431C3B2573n)
    expect(hash('é😀')).toBe(5016663505187484436n)
    expect(hash('abc', 5)).toBe(11844543068487992922n)
    expect(hash('abc', -1)).toBe(968329955423871777n)
    expect(hash.crc32('abc')).toBe(891568578)
    expect(hash.crc32('abc', 5)).toBe(871334697)
    expect(hash.xxHash64('', 16269921104521594740n)).toBe(3224619365169652240n)
    expect(hash.rapidhash('hello world')).toBe(0x58A89BDCEE89C08Cn)
  })

  test('hashes a string as its UTF-8, whatever its length', () => {
    const lone = `a${String.fromCharCode(0xD83D)}b`
    for (const text of ['', 'plain', 'é'.repeat(5000), '😀'.repeat(900), lone, `nul${String.fromCharCode(0)}nul`]) {
      const bytes = new TextEncoder().encode(text)
      expect(Bun.hash(text)).toBe(Bun.hash(bytes))
      expect(Bun.hash(text, 7n)).toBe(Bun.hash(bytes, 7n))
      expect(Bun.hash.crc32(text)).toBe(Bun.hash.crc32(bytes))
    }
  })

  test('reads only the part of a buffer it is given', () => {
    const bytes = new Uint8Array([1, 2, 3, 4])
    for (const part of [bytes.subarray(1, 3), new DataView(bytes.buffer, 1, 2), new Uint8Array([2, 3]).buffer, new Blob([new Uint8Array([2, 3])])])
      expect(Bun.hash(part)).toBe(18440399167193358283n)
    expect(() => Bun.hash(undefined as never)).toThrow('data must be a string')
  })
})
