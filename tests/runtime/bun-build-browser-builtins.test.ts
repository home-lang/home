import { afterAll, describe, expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const dir = mkdtempSync(join(tmpdir(), 'browser-builtins-'))
afterAll(() => rmSync(dir, { recursive: true, force: true }))

let count = 0
async function build(source: string, target: 'browser' | 'bun' = 'browser') {
  const entry = join(dir, `entry${count++}.ts`)
  writeFileSync(entry, source)
  const result = await Bun.build({ entrypoints: [entry], target, throw: false })
  return { ...result, success: result.success, code: result.success ? await result.outputs[0].text() : '' }
}

// Runs a bundle the way a browser would: with no `require`.
async function run(code: string) {
  expect(code).not.toMatch(/\bfrom\s*"(?:node:)?[a-z_]+"/)
  const url = `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`
  return (await import(url)).default
}

describe('Bun.build for browsers', () => {
  test('bundles working versions of the modules Bun has polyfills for', async () => {
    const { code, success } = await build(`
      import path from 'path'
      import { join } from 'node:path'
      import { Buffer } from 'buffer'
      import { EventEmitter } from 'node:events'
      import * as qs from 'querystring'
      import { inherits, format } from 'util'
      const seen: string[] = []
      const emitter = new EventEmitter()
      emitter.on('x', (value: string) => seen.push(value))
      emitter.emit('x', 'heard')
      export default [
        join('a', '..', 'b'), path.basename('/x/y.ts', '.ts'), Buffer.from('home').toString('hex'),
        seen[0], qs.stringify({ a: 1, b: 'c d' }), typeof inherits, format('%s-%d', 'n', 4),
      ]
    `)
    expect(success).toBe(true)
    expect(await run(code)).toEqual(['b', 'y', '686f6d65', 'heard', 'a=1&b=c%20d', 'function', 'n-4'])
  })

  test('fs and other node: modules are empty', async () => {
    const { code, success } = await build(`
      import { readFileSync } from 'fs'
      import { spawn } from 'node:child_process'
      export default [typeof readFileSync, typeof spawn]
    `)
    expect(success).toBe(true)
    expect(await run(code)).toEqual(['undefined', 'undefined'])
  })

  test('refuses modules a browser cannot have', async () => {
    const cases = [
      ['import { spawn } from "child_process"; spawn()', 'Browser build cannot import Node.js builtin: "child_process". To use Node.js builtins, set target to \'node\' or \'bun\''],
      ['console.log(require("worker_threads"))', 'Browser build cannot require() Node.js builtin: "worker_threads". To use Node.js builtins, set target to \'node\' or \'bun\''],
      ['import("http2").then(console.log)', 'Browser build cannot import() Node.js builtin: "http2". To use Node.js builtins, set target to \'node\' or \'bun\''],
      ['import { Database } from "bun:sqlite"; new Database()', 'Browser build cannot import Bun builtin: "bun:sqlite". When bundling for Bun, set target to \'bun\''],
    ]
    for (const [source, message] of cases) {
      const { success, logs } = await build(source)
      expect(success).toBe(false)
      expect(logs[0].message).toBe(message)
    }
  })

  test('leaves a guarded require for run time, and builtins alone for Bun', async () => {
    expect((await build('try { require("child_process") } catch {}')).success).toBe(true)
    expect((await build('import { readFileSync } from "node:fs"; export default readFileSync', 'bun')).code).toMatch(/from "(?:node:)?fs"/)
  })
})
