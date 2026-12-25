import { describe, expect, test } from 'bun:test'
import * as jsc from 'bun:jsc'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import v8 from 'node:v8'

const MB = 1024 * 1024

describe('memory is measured', () => {
  test('process.memoryUsage follows real allocation', () => {
    const before = process.memoryUsage()
    expect(Object.keys(before)).toEqual(['rss', 'heapTotal', 'heapUsed', 'external', 'arrayBuffers'])
    const held = new Uint8Array(64 * MB).fill(1)
    const after = process.memoryUsage()
    expect(after.rss - before.rss).toBeGreaterThan(32 * MB)
    expect(process.memoryUsage.rss()).toBeGreaterThan(32 * MB)
    expect(held[5]).toBe(1)
  })

  test('the heap grows with live objects and shrinks after a collection', async () => {
    Bun.gc(true)
    const empty = jsc.heapSize()
    let held: object[] | null = Array.from({ length: 100_000 }, (_, i) => ({ i, text: `item ${i}` }))
    const full = Bun.gc(true) as unknown as number
    expect(full).toBeGreaterThan(empty + MB)
    expect(held.length).toBe(100_000)
    held = null
    // The stack is scanned conservatively, so leave the frames that built the
    // objects before collecting them.
    await new Promise(resolve => setTimeout(resolve, 1))
    expect(jsc.fullGC()).toBeLessThan(full)
  })

  test('a collection keeps everything the running code still uses', () => {
    const make = (n: number) => ({ n, list: [n, `v${n}`] })
    const closure = (value => () => value.list[1])(make(3))
    const sum = [make(1).n + ((Bun.gc(true), 10)) + make(5).n, closure()]
    expect(sum).toEqual([16, 'v3'])
  })

  test('resourceUsage and cpuUsage advance', () => {
    const first = process.resourceUsage(), cpu = process.cpuUsage()
    let n = 0
    const end = performance.now() + 60
    while (performance.now() < end) n += Math.sqrt(n + 1)
    const second = process.resourceUsage()
    expect(second.userCPUTime).toBeGreaterThan(first.userCPUTime)
    expect(process.cpuUsage(cpu).user).toBeGreaterThan(0)
    expect(second.maxRSS * 1024).toBeGreaterThan(4 * MB)
    expect(second.maxRSS * 1024).toBeLessThan(os.totalmem())
    expect(second.minorPageFault).toBeGreaterThan(0)
  })

  test('bun:jsc counts live objects by class', () => {
    class Distinctive { value = 1 }
    const held = Array.from({ length: 321 }, () => new Distinctive())
    const stats = jsc.heapStats()
    expect(stats.heapSize).toBeGreaterThan(10_000)
    expect(stats.objectCount).toBeGreaterThan(321)
    expect(stats.globalObjectCount).toBeGreaterThanOrEqual(1)
    expect(stats.objectTypeCounts.Function).toBeGreaterThan(100)
    expect(held.length).toBe(321)
    const memory = jsc.memoryUsage()
    expect(memory.peak).toBeGreaterThanOrEqual(memory.current)
    expect(memory.current).toBeGreaterThan(MB)
  })

  test('v8 statistics and snapshots describe this heap', async () => {
    const heap = v8.getHeapStatistics()
    expect(heap.used_heap_size).toBeGreaterThan(10_000)
    expect(heap.heap_size_limit).toBeLessThanOrEqual(os.totalmem())
    expect(v8.getHeapSpaceStatistics().find(space => space.space_name === 'old_space')!.space_size).toBeGreaterThan(10_000)
    const file = path.join(os.tmpdir(), `process-memory-${process.pid}.heapsnapshot`)
    try {
      expect(v8.writeHeapSnapshot(file)).toBe(file)
      const { snapshot, nodes } = JSON.parse(fs.readFileSync(file, 'utf8'))
      expect(nodes.length).toBe(snapshot.node_count * snapshot.meta.node_fields.length)
      expect(snapshot.node_count).toBeGreaterThan(500)
    }
    finally { fs.rmSync(file, { force: true }) }
    let size = 0
    for await (const chunk of v8.getHeapSnapshot()) size += chunk.length
    expect(size).toBeGreaterThan(10_000)
  })
})

describe('structured serialization', () => {
  class Point { x = 1; get y() { return 2 } }
  const codecs: [string, (value: any) => any][] = [
    ['node:v8', value => v8.deserialize(v8.serialize(value))],
    ['bun:jsc', value => jsc.deserialize(jsc.serialize(value))],
    ['bun:jsc nodebuffer', value => jsc.deserialize(jsc.serialize(value, { binaryType: 'nodebuffer' }))],
  ]
  for (const [name, clone] of codecs) {
    test(`${name} keeps types, identity and cycles`, () => {
      const source: any = { map: new Map([[1, new Date(5)]]), set: new Set(['a']), big: -(1n << 5000n), re: /a\/b/gi, undef: undefined, point: new Point(), long: Array.from({ length: 150_000 }, (_, i) => i) }
      source.self = source
      source.again = source.re
      const copy = clone(source)
      expect(copy.map.get(1).getTime()).toBe(5)
      expect(copy.set.has('a')).toBe(true)
      expect(copy.big).toBe(-(1n << 5000n))
      expect(String(copy.re)).toBe('/a\\/b/gi')
      expect('undef' in copy).toBe(true)
      expect(copy.point).toEqual({ x: 1 })
      expect(copy.point.constructor).toBe(Object)
      expect(copy.long.length).toBe(150_000)
      expect(copy.self).toBe(copy)
      expect(copy.again).toBe(copy.re)
    })

    test(`${name} keeps errors and rejects what cannot be cloned`, () => {
      const copy = clone(new RangeError('out', { cause: { code: 4 } }))
      expect(copy).toBeInstanceOf(RangeError)
      expect(copy.message).toBe('out')
      for (const value of [() => 1, Symbol('s'), Promise.resolve(), new WeakMap()]) expect(() => clone(value)).toThrow()
    })
  }
})

test('Bun.gc() asks for a collection, and Bun.gc(true) waits for one', async () => {
  const collected: number[] = []
  const registry = new FinalizationRegistry<number>((id) => collected.push(id))
  ;(() => {
    for (let i = 0; i < 100; i++) registry.register({ i }, i)
  })()
  const started = performance.now()
  for (let i = 0; i < 2000; i++) expect(typeof Bun.gc()).toBe('number')
  expect(performance.now() - started).toBeLessThan(2000)
  for (let i = 0; i < 20 && collected.length < 50; i++) await Bun.sleep(10)
  expect(collected.length).toBeGreaterThanOrEqual(50)
})
