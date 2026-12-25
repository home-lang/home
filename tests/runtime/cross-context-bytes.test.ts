import { expect, test } from 'bun:test'
import { createHash } from 'node:crypto'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { types } from 'node:util'
import vm from 'node:vm'

// "hi", made in another context, where `instanceof ArrayBuffer` is false.
const bytes = 'new Uint8Array([104, 105])'
const sources: [string, () => any][] = [
  ['ArrayBuffer', () => vm.runInNewContext(`${bytes}.buffer`)],
  ['Uint8Array', () => vm.runInNewContext(bytes)],
]

test('well-known symbols are the same in every context', () => {
  for (const name of ['iterator', 'asyncIterator', 'toStringTag', 'toPrimitive', 'hasInstance', 'species'] as const)
    expect(vm.runInNewContext(`Symbol.${name}`)).toBe(Symbol[name])
  expect([...vm.runInNewContext('new Set([1, 2])')]).toEqual([1, 2])
  expect(Object.prototype.toString.call(vm.runInNewContext('new Map()'))).toBe('[object Map]')
})

for (const [name, make] of sources) {
  test(`${name} from another context is bytes to the web APIs`, async () => {
    expect(await new Response(make()).text()).toBe('hi')
    expect(await new Request('http://localhost', { method: 'POST', body: make() }).text()).toBe('hi')
    expect(await new Blob([make()]).text()).toBe('hi')
    expect(new TextDecoder().decode(make())).toBe('hi')
    expect(Buffer.from(await crypto.subtle.digest('SHA-1', make())).toString('hex')).toBe(createHash('sha1').update('hi').digest('hex'))
  })

  test(`${name} from another context is bytes to Bun and Node APIs`, async () => {
    expect(Buffer.from(make()).toString()).toBe('hi')
    expect(Bun.hash(make())).toBe(Bun.hash('hi'))
    expect(Bun.spawnSync({ cmd: ['cat'], stdin: make() }).stdout.toString()).toBe('hi')
    const file = join(tmpdir(), `cross-context-${process.pid}-${name}`)
    try {
      await Bun.write(file, make())
      expect(await Bun.file(file).text()).toBe('hi')
    } finally {
      await Bun.file(file).delete()
    }
  })
}

test('only a buffer passes for one', () => {
  expect(types.isArrayBuffer(new ArrayBuffer(1))).toBe(true)
  expect(types.isArrayBuffer(new SharedArrayBuffer(1))).toBe(false)
  expect(types.isAnyArrayBuffer(new SharedArrayBuffer(1))).toBe(true)
  for (const value of [new Uint8Array(1), { byteLength: 1 }, Object.create(ArrayBuffer.prototype), null, 'hi'])
    expect(types.isAnyArrayBuffer(value)).toBe(false)
})
