import { describe, expect, test } from 'bun:test'

describe('TS lexer/parser postfix non-null slash and arrow lookahead', () => {
  test('parses postfix non-null assertion before division with trailing slash or line comment', () => {
    const finite = (v: number | null): number | null => v
    const budget = 200
    const pct = Math.round((finite(50)! / budget) * 1000) / 10
    expect(pct).toBe(25)

    const opts: { windowSize?: number } = { windowSize: 100 }
    const half = (opts.windowSize! / 2) // trailing comment with slashes
    expect(half).toBe(50)

    const regexCheck = !/foo/.test('bar') && !!/bar/.test('bar')
    expect(regexCheck).toBe(true)
  })

  test('parses arrow functions with default parameter followed by generic function-typed parameter', () => {
    const live = () => ({ id: 1 })
    const liveBox = (
      instance = live(),
      extra: Record<string, (...args: any[]) => unknown> = {},
    ) => ({ id: instance.id, keys: Object.keys(extra) })
    expect(liveBox()).toEqual({ id: 1, keys: [] })
    expect(liveBox({ id: 2 }, { ping: () => 'pong' })).toEqual({ id: 2, keys: ['ping'] })
  })

  test('parses nested ternaries containing parenthesized comparisons and arrow functions', () => {
    const stmt = {
      all: (...args: number[]) => ['all', ...args],
      run: (...args: number[]) => ['run', ...args],
    }
    const pick = (isSelect: boolean, params: number[]) =>
      stmt
        ? (isSelect
            ? (params.length > 0 ? () => stmt.all(...params) : () => stmt.all())
            : (params.length > 0 ? () => stmt.run(...params) : () => stmt.run()))
        : null
    expect(pick(true, [1, 2])!()).toEqual(['all', 1, 2])
    expect(pick(false, [])!()).toEqual(['run'])
  })
})
