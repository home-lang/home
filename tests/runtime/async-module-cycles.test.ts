import { describe, expect, test } from 'bun:test'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

describe('ECMA-262 async module cycle evaluation', () => {
  test('evaluates cyclic barrel graph that transitively imports a top-level await module', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-async-cycle-tla-dep-'))
    try {
      fs.writeFileSync(
        path.join(dir, 'signature.ts'),
        [
          'export const cryptoMod = await import("node:crypto")',
          'export function digest(s: string) { return cryptoMod.createHash("sha256").update(s).digest("hex").slice(0, 8) }',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(dir, 'dns-index.ts'),
        [
          'export * from "./delegation"',
          'export { digest } from "./signature"',
          'export const dnsTag = "dns-ready"',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(dir, 'delegation.ts'),
        [
          'import { digest } from "./dns-index"',
          'export function delegate(name: string) { return `${name}:${digest(name)}` }',
        ].join('\n'),
      )

      const mod = await import(pathToFileURL(path.join(dir, 'dns-index.ts')).href)
      expect(mod.dnsTag).toBe('dns-ready')
      expect(mod.delegate('example.com')).toStartWith('example.com:')
      expect(mod.delegate('example.com').length).toBe('example.com:'.length + 8)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('links a dynamic import to the suspended modules that wait for it', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-async-cycle-causal-'))
    try {
      const write = (name: string, lines: string[]) => fs.writeFileSync(path.join(dir, name), lines.join('\n'))
      write('order.ts', ['export const events: string[] = []'])
      // `user` depends on `base` directly and through `wrapper`, which waits for
      // `base` too, while the body of `base` waits for `user`.
      write('base.ts', [
        'import { events } from "./order"',
        'import { load } from "./load"',
        'export const early = 1',
        'export const loaded = await load("./user")',
        'events.push("base")',
      ])
      write('load.ts', [
        'export async function load(name: string) {',
        '  await new Promise(resolve => setTimeout(resolve, 2))',
        '  return (await import(name)).default',
        '}',
      ])
      write('wrapper.ts', ['import { events } from "./order"', 'import { early } from "./base"', 'export const wrapped = () => early', 'events.push("wrapper")'])
      write('user.ts', ['import { events } from "./order"', 'import { early } from "./base"', 'import "./wrapper"', 'events.push("user")', 'export default early + 1'])
      write('main.ts', ['import { loaded } from "./base"', 'import { wrapped } from "./wrapper"', 'export { events } from "./order"', 'export const result = [loaded, wrapped()]'])

      const main = await import(pathToFileURL(path.join(dir, 'main.ts')).href)
      expect(main.result).toEqual([2, 1])
      expect(main.events).toEqual(['user', 'base', 'wrapper'])
    }
    finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('evaluates mutual top-level await cycle in ECMA-262 post-order without deadlock', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-async-cycle-mutual-'))
    try {
      fs.writeFileSync(path.join(dir, 'order.ts'), 'export const events: string[] = []\n')
      fs.writeFileSync(
        path.join(dir, 'a.ts'),
        [
          'import { events } from "./order"',
          'import { fromB } from "./b"',
          'events.push("a-start")',
          'export const fromA = await Promise.resolve(`A(${fromB})`)',
          'events.push("a-end")',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(dir, 'b.ts'),
        [
          'import { events } from "./order"',
          'import { fromA } from "./a"',
          'events.push("b-start")',
          'export const fromB = await Promise.resolve("B")',
          'export function readA() { return fromA }',
          'events.push("b-end")',
        ].join('\n'),
      )

      const modA = await import(pathToFileURL(path.join(dir, 'a.ts')).href)
      const modB = await import(pathToFileURL(path.join(dir, 'b.ts')).href)
      const ord = await import(pathToFileURL(path.join(dir, 'order.ts')).href)
      expect(modA.fromA).toBe('A(B)')
      expect(modB.readA()).toBe('A(B)')
      expect(ord.events).toEqual(['b-start', 'b-end', 'a-start', 'a-end'])
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('starts independent async siblings concurrently so later sibling can resolve earlier await', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-async-siblings-'))
    try {
      fs.writeFileSync(
        path.join(dir, 'gate.ts'),
        'let unlock!: (v: string) => void; export const wait = new Promise<string>(r => { unlock = r }); export function release(v: string) { unlock(v) }\n',
      )
      fs.writeFileSync(path.join(dir, 'first.ts'), 'import { wait } from "./gate"; export const v = await wait\n')
      fs.writeFileSync(path.join(dir, 'second.ts'), 'import { release } from "./gate"; release("unblocked"); export const ok = true\n')
      fs.writeFileSync(path.join(dir, 'entry.ts'), 'import { v } from "./first"; import { ok } from "./second"; export const res = `${v}:${ok}`\n')

      const mod = await import(pathToFileURL(path.join(dir, 'entry.ts')).href)
      expect(mod.res).toBe('unblocked:true')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('propagates rejection across async module cycle', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-async-cycle-reject-'))
    try {
      fs.writeFileSync(path.join(dir, 'a.ts'), 'import { b } from "./b"; export const a = b\n')
      fs.writeFileSync(path.join(dir, 'b.ts'), 'import { a } from "./a"; await Promise.reject(new Error("boom-async-cycle")); export const b = a\n')

      await expect(import(pathToFileURL(path.join(dir, 'a.ts')).href)).rejects.toThrow('boom-async-cycle')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })
})
