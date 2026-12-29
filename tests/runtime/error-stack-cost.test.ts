import { afterAll, beforeAll, describe, expect, test } from 'bun:test'
import { mkdtempSync, readFile, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const missing = join(tmpdir(), 'home-no-such-file')

function readMissing() {
  try {
    readFileSync(missing)
  }
  catch (error) {
    return error as Error
  }
  throw new Error('the file exists')
}

function withPrepare<T>(run: (calls: () => number) => T): T {
  const before = Error.prepareStackTrace
  let calls = 0
  Error.prepareStackTrace = () => `prepared ${++calls}`
  try {
    return run(() => calls)
  }
  finally {
    Error.prepareStackTrace = before
  }
}

describe('the stack of a file error', () => {
  test('is worked out only when it is read', () => {
    withPrepare((calls) => {
      const error = readMissing()
      expect(calls()).toBe(0)
      expect(error.stack).toContain('prepared')
    })
  })

  test('names the code that asked for the file', () => {
    const error = readMissing()
    expect(error.stack).toContain('ENOENT')
    expect(error.stack).toContain('readMissing')
    expect(error.stack).toBe(error.stack!)
    expect(Object.keys(error)).not.toContain('stack')
    error.stack = 'mine'
    expect(error.stack).toBe('mine')
  })

  test('costs a read that succeeds nothing', async () => {
    const before = Error.prepareStackTrace
    let calls = 0
    Error.prepareStackTrace = () => `prepared ${++calls}`
    try {
      const text = await new Promise<string>((resolve, reject) => readFile(import.meta.path, 'utf8', (error, data) => error ? reject(error) : resolve(data)))
      expect(text).toContain('costs a read')
      expect(calls).toBe(0)
    }
    finally {
      Error.prepareStackTrace = before
    }
  })
})

describe('source positions', () => {
  let dir = ''
  beforeAll(() => { dir = mkdtempSync(join(tmpdir(), 'home-positions-')) })
  afterAll(() => rmSync(dir, { recursive: true, force: true }))

  test('stay right in a large file and on a long line', async () => {
    const file = join(dir, 'large.ts')
    const lines = Array.from({ length: 4000 }, (_, i) => `export const value${i}: number = ${i} as number`)
    lines.push('interface Shape { size: number }', 'export function late(shape: Shape): never { throw new Error(`late ${shape.size}`) }')
    const long = Array.from({ length: 3000 }, (_, i) => `const a${i}=${i}`).join(';')
    lines.push(`${long};export function wide(): never { throw new Error('wide') }`)
    writeFileSync(file, `${lines.join('\n')}\n`)
    const large = await import(file)
    const at = (run: () => never) => {
      try {
        run()
      }
      catch (error) {
        return /large\.ts:(\d+):(\d+)/.exec((error as Error).stack!)!.slice(1).map(Number)
      }
      return []
    }
    expect(at(() => large.late({ size: 1 }))[0]).toBe(4002)
    const [line, column] = at(() => large.wide())
    expect(line).toBe(4003)
    expect(Math.abs(column - long.length - 45)).toBeLessThan(25)
  })
})
