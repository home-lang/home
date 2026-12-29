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

  test('reads only the part of a buffer it is given', () => {
    const bytes = new Uint8Array([1, 2, 3, 4])
    for (const part of [bytes.subarray(1, 3), new DataView(bytes.buffer, 1, 2), new Uint8Array([2, 3]).buffer, new Blob([new Uint8Array([2, 3])])])
      expect(Bun.hash(part)).toBe(18440399167193358283n)
    expect(() => Bun.hash(undefined as never)).toThrow('data must be a string')
  })
})
