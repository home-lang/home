import { afterEach, beforeEach, expect, jest, test } from 'bun:test'

beforeEach(() => { jest.useFakeTimers() })
afterEach(() => { jest.useRealTimers() })

test('a timer that has fired can be refreshed', () => {
  const calls: string[] = []
  const timer = setTimeout((word: string) => { calls.push(word) }, 1000, 'hello')
  jest.advanceTimersByTime(1000)
  timer.refresh()
  jest.advanceTimersByTime(999)
  expect(calls).toEqual(['hello'])
  jest.advanceTimersByTime(1)
  expect(calls).toEqual(['hello', 'hello'])
})

test('a cleared timer stays cleared, even after it has fired', () => {
  let calls = 0
  const waiting = setTimeout(() => { calls++ }, 1000)
  clearTimeout(waiting)
  waiting.refresh()
  const fired = setTimeout(() => { calls++ }, 1000)
  jest.advanceTimersByTime(1000)
  clearTimeout(fired)
  fired.refresh()
  jest.advanceTimersByTime(5000)
  expect(calls).toBe(1)
})
