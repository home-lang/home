import { describe, expect, test } from 'bun:test'
import { createRequire } from 'node:module'
import readline from 'node:readline'
import { PassThrough, Writable } from 'node:stream'

describe('node:readline terminal keypress tracking', () => {
  test('updates line and cursor on keypress events and before output write', () => {
    const input = new PassThrough()
    const observed: Array<{ line: string, cursor: number }> = []
    const sink = new Writable({
      write(_chunk, _enc, done) {
        observed.push({ line: rl.line, cursor: rl.cursor })
        done()
      },
    })

    const rl = readline.createInterface({
      input,
      output: sink,
      terminal: true,
      prompt: '',
      tabSize: 2,
    })

    input.emit('keypress', 'x', { name: 'x' })
    expect(rl.line).toBe('x')
    expect(rl.cursor).toBe(1)
    expect(observed[observed.length - 1]).toEqual({ line: 'x', cursor: 1 })

    input.emit('keypress', 'y', { name: 'y' })
    expect(rl.line).toBe('xy')
    expect(rl.cursor).toBe(2)

    // Escape must not mutate line or cursor.
    input.emit('keypress', 'escape', { name: 'escape' })
    expect(rl.line).toBe('xy')
    expect(rl.cursor).toBe(2)

    // Tab without completer inserts '\t', and Ctrl+H deletes left.
    input.emit('keypress', '\t', { name: 'tab' })
    expect(rl.line).toBe('xy\t')
    expect(rl.cursor).toBe(3)
    rl.write(null, { ctrl: true, name: 'h' })
    expect(rl.line).toBe('xy')
    expect(rl.cursor).toBe(2)

    // Left cursor movement and mid-line insertion / backspace.
    input.emit('keypress', '', { name: 'left' })
    expect(rl.cursor).toBe(1)
    input.emit('keypress', 'z', { name: 'z' })
    expect(rl.line).toBe('xzy')
    expect(rl.cursor).toBe(2)
    input.emit('keypress', '', { name: 'backspace' })
    expect(rl.line).toBe('xy')
    expect(rl.cursor).toBe(1)

    const lines: string[] = []
    rl.on('line', line => lines.push(line))
    input.emit('keypress', '', { name: 'return' })
    expect(lines).toEqual(['xy'])
    expect(rl.line).toBe('')
    expect(rl.cursor).toBe(0)

    // Raw data written to input in terminal mode is decoded once via keypress.
    input.write('hello\r\n')
    expect(lines).toEqual(['xy', 'hello'])
    expect(rl.line).toBe('')
    expect(rl.cursor).toBe(0)

    rl.close()
  })
})

describe('module-not-found diagnostic wording', () => {
  test('includes Cannot find module for dynamic import, require, require.resolve, and import.meta.resolve', async () => {
    const missing = '@home-wave17-missing-scope/no-such-pkg'
    const req = createRequire(import.meta.url)

    let importErr: any = null
    try {
      await import(missing)
    } catch (err) {
      importErr = err
    }
    expect(importErr).toBeTruthy()
    expect(importErr.code).toBe('ERR_MODULE_NOT_FOUND')
    expect(String(importErr.message)).toContain(`Cannot find module '${missing}'`)

    let reqErr: any = null
    try {
      req(missing)
    } catch (err) {
      reqErr = err
    }
    expect(reqErr).toBeTruthy()
    expect(reqErr.code).toBe('MODULE_NOT_FOUND')
    expect(String(reqErr.message)).toContain(`Cannot find module '${missing}'`)

    let resolveErr: any = null
    try {
      req.resolve(missing)
    } catch (err) {
      resolveErr = err
    }
    expect(resolveErr).toBeTruthy()
    expect(resolveErr.code).toBe('MODULE_NOT_FOUND')
    expect(String(resolveErr.message)).toContain(`Cannot find module '${missing}'`)
    expect(() => req.resolve('no-such-pkg-home-wave17')).toThrow("Cannot find package 'no-such-pkg-home-wave17'")

    let metaErr: any = null
    try {
      import.meta.resolve(missing)
    } catch (err) {
      metaErr = err
    }
    expect(metaErr).toBeTruthy()
    expect(metaErr.code).toBe('ERR_MODULE_NOT_FOUND')
    expect(String(metaErr.message)).toContain(`Cannot find module '${missing}'`)

    let metaRelErr: any = null
    try {
      import.meta.resolve('./definitely-missing-wave17-file.ts')
    } catch (err) {
      metaRelErr = err
    }
    expect(metaRelErr).toBeTruthy()
    expect(metaRelErr.code).toBe('ERR_MODULE_NOT_FOUND')
    expect(String(metaRelErr.message)).toContain("Cannot find module './definitely-missing-wave17-file.ts'")
  })
})
