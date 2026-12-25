import { expect, test } from 'bun:test'

const load = (body: string, type = 'text/javascript') => import(`data:${type},${body}`)

test('imports JavaScript from a data: URL', async () => {
  expect((await load('export default 1+1')).default).toBe(2)
  expect((await load('export%20const%20a%20%3D%20%22x%20y%22')).a).toBe('x y')
  expect((await load('export default "é"', 'text/javascript;charset=utf-8')).default).toBe('é')
  expect((await load(btoa('export default "encoded"'), 'text/javascript;base64')).default).toBe('encoded')
  expect((await load('export default await 7')).default).toBe(7)
})

test('imports TypeScript and JSON from a data: URL', async () => {
  expect((await load('export default (1 as number)', 'application/typescript')).default).toBe(1)
  const json = await import('data:application/json,{"a":[1,2]}', { with: { type: 'json' } })
  expect(json.default).toEqual({ a: [1, 2] })
})

test('one data: URL is one module', async () => {
  const url = 'data:text/javascript,export default {}'
  expect((await import(url)).default).toBe((await import(url)).default)
})

test('a data: module can import another', async () => {
  const inner = 'data:text/javascript,export default 5'
  expect((await load(encodeURIComponent(`import five from "${inner}"; export default five + 1`))).default).toBe(6)
})

test('errors reach the importer', async () => {
  expect(load('throw new Error("inside")')).rejects.toThrow('inside')
  expect(load('export default (')).rejects.toThrow()
  expect(import.meta.resolve('data:text/javascript,1')).toBe('data:text/javascript,1')
})
