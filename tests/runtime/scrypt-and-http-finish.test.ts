import { expect, test } from 'bun:test'
import { scrypt, scryptSync } from 'node:crypto'
import { once } from 'node:events'
import { createServer } from 'node:http'
import type { AddressInfo } from 'node:net'

test('scrypt matches the RFC 7914 vectors', () => {
  expect(scryptSync('', '', 64, { N: 16, r: 1, p: 1 }).toString('hex')).toBe(
    '77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906',
  )
  expect(scryptSync('password', 'NaCl', 64, { cost: 1024, blockSize: 8, parallelization: 16 }).toString('hex')).toBe(
    'fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b3731622eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640',
  )
})

test('scrypt rejects parameters before doing any work', () => {
  const codeOf = (run: () => unknown) => {
    try {
      run()
    }
    catch (error) {
      return (error as { code?: string }).code
    }
    return undefined
  }
  expect(codeOf(() => scryptSync('p', 's', 64, { N: 1024, cost: 1024 } as any))).toBe('ERR_INCOMPATIBLE_OPTION_PAIR')
  expect(codeOf(() => scryptSync('p', 's', -1))).toBe('ERR_OUT_OF_RANGE')
  expect(codeOf(() => scryptSync(1 as any, 's', 64))).toBe('ERR_INVALID_ARG_TYPE')
  expect(codeOf(() => scrypt('p', 's', 64, null as any))).toBe('ERR_INVALID_ARG_TYPE')
  expect(() => scryptSync('p', 's', 64, { N: 2 ** 16, r: 8, p: 1 })).toThrow()
})

test('scrypt calls back once, after returning', async () => {
  const calls: unknown[][] = []
  await new Promise<void>((resolve) => {
    scrypt('p', 's', 16, { N: 16 }, (...args) => {
      calls.push(args)
      resolve()
    })
    expect(calls.length).toBe(0)
  })
  await new Promise(resolve => setImmediate(resolve))
  expect(calls.length).toBe(1)
  expect(calls[0][0] ?? null).toBeNull()
  expect((calls[0][1] as Buffer).equals(scryptSync('p', 's', 16, { N: 16 }))).toBe(true)
})

test('a response finishes for listeners added after end()', async () => {
  const seen: string[] = []
  const server = createServer((_req, res) => {
    res.end('done')
    res.on('finish', () => seen.push('finish'))
  })
  server.listen(0)
  await once(server, 'listening')
  try {
    const response = await fetch(`http://127.0.0.1:${(server.address() as AddressInfo).port}/`)
    expect(await response.text()).toBe('done')
    await new Promise(resolve => setTimeout(resolve, 20))
    expect(seen).toEqual(['finish'])
  }
  finally {
    server.close()
  }
})
