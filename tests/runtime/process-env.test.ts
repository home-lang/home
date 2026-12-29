import { afterEach, expect, test } from 'bun:test'
import { execFileSync } from 'node:child_process'

const zone = process.env.TZ
afterEach(() => {
  if (zone === undefined) delete process.env.TZ
  else process.env.TZ = zone
  delete process.env.HOME_ENV_CASE
})

const summer = new Date(Date.UTC(2026, 6, 15, 20, 5))

test('a new TZ moves Date and Intl at once', () => {
  for (const [name, hour] of [['Asia/Tokyo', 5], ['America/New_York', 16], ['Europe/Vienna', 22]] as const) {
    process.env.TZ = name
    expect(summer.getHours()).toBe(hour)
    expect(Intl.DateTimeFormat().resolvedOptions().timeZone).toBe(name)
  }
})

test('an unknown TZ changes nothing, and deleting it goes back to the first zone', () => {
  delete process.env.TZ
  const first = Intl.DateTimeFormat().resolvedOptions().timeZone
  process.env.TZ = 'Asia/Tokyo'
  process.env.TZ = 'Mars/Olympus'
  expect(summer.getHours()).toBe(5)
  expect(process.env.TZ).toBe('Mars/Olympus')
  delete process.env.TZ
  expect(process.env.TZ).toBeUndefined()
  expect(Intl.DateTimeFormat().resolvedOptions().timeZone).toBe(first)
})

test('variables are text, whatever is assigned', () => {
  const env = process.env as Record<string, unknown>
  for (const value of [1, true, null, undefined]) {
    env.HOME_ENV_CASE = value
    expect(env.HOME_ENV_CASE).toBe(String(value))
  }
  Object.assign(env, { HOME_ENV_CASE: 2 })
  expect(env.HOME_ENV_CASE).toBe('2')
  expect(() => { env.HOME_ENV_CASE = Symbol('x') }).toThrow(TypeError)
  expect(() => { env[Symbol.for('x') as never] = 1 }).toThrow(TypeError)
  expect(env.HOME_ENV_CASE).toBe('2')
})

test('the environment lists, copies and reaches a child process', () => {
  process.env.HOME_ENV_CASE = 'here'
  expect(Object.keys(process.env)).toContain('HOME_ENV_CASE')
  expect({ ...process.env }.HOME_ENV_CASE).toBe('here')
  expect(structuredClone(process.env).HOME_ENV_CASE).toBe('here')
  expect(JSON.parse(JSON.stringify(process.env)).HOME_ENV_CASE).toBe('here')
  const printed = (options: object) => execFileSync('/bin/sh', ['-c', 'echo "$HOME_ENV_CASE"'], options).toString().trim()
  expect(printed({})).toBe('here')
  expect(printed({ env: process.env })).toBe('here')
  expect(delete process.env.HOME_ENV_CASE).toBe(true)
  expect('HOME_ENV_CASE' in process.env).toBe(false)
  const child = Object.create(process.env)
  child.HOME_ENV_CASE = 6
  expect(process.env.HOME_ENV_CASE).toBeUndefined()
})
