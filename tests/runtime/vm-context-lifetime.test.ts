import { expect, test } from 'bun:test'
import vm from 'node:vm'

// Each call makes a context and drops it while the caller is still running.
test('short-lived contexts leave the values of the running program alone', () => {
  let total = 0
  for (let i = 0; i < 200; i++) {
    const row = [{ i }, vm.runInNewContext('new Uint8Array([1, 2, 3])'), { i }] as const
    expect(row[0].i).toBe(i)
    expect(row[2].i).toBe(i)
    total += row[1].length
  }
  expect(total).toBe(600)
})

test('values outlive the context that made them', async () => {
  const kept = Array.from({ length: 40 }, (_, i) => vm.runInNewContext(`({ n: ${i}, read() { return [this.n].concat([1]) } })`))
  Bun.gc(true)
  for (let i = 0; i < 40; i++) vm.runInNewContext('Array.from({ length: 1000 }, (_, i) => ({ i }))')
  await Promise.resolve()
  Bun.gc(true)
  expect(kept.map(value => value.read()[0])).toEqual(kept.map((_, i) => i))
})

test('a compiled script runs in many new contexts', () => {
  const script = new vm.Script('counter = typeof counter === "undefined" ? 1 : counter + 1')
  for (let i = 0; i < 60; i++) expect(script.runInNewContext()).toBe(1)
})
