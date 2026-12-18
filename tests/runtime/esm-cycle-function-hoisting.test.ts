import { describe, expect, test } from 'bun:test'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

describe('ESM circular exported function hoisting', () => {
  test('hoists export function, export default function, and re-exported function declarations across cycles while keeping ESM eval order', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-esm-cycle-hoist-'))
    try {
      fs.writeFileSync(
        path.join(dir, 'order.ts'),
        'export const log: string[] = []\n',
      )
      fs.writeFileSync(
        path.join(dir, 'index.ts'),
        [
          'export * from "./dep"',
          'import { log } from "./order"',
          'log.push("index-body")',
          'export function fillString(ch: string, n: number): string { return ch.repeat(n) }',
          'export default function defFn(): string { return "def-ok" }',
          'function localHelper(): string { return "helper-ok" }',
          'export { localHelper as aliasedHelper }',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(dir, 'dep.ts'),
        [
          'import defFn, { aliasedHelper, fillString } from "./index"',
          'import { log } from "./order"',
          'log.push("dep-body")',
          'export const initFromCycle = `${fillString("a", 3)}:${defFn()}:${aliasedHelper()}`',
        ].join('\n'),
      )

      const mod = await import(pathToFileURL(path.join(dir, 'index.ts')).href)
      const orderMod = await import(pathToFileURL(path.join(dir, 'order.ts')).href)
      expect(mod.initFromCycle).toBe('aaa:def-ok:helper-ok')
      expect(orderMod.log).toEqual(['dep-body', 'index-body'])
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('supports 3-hop circular module graph calling hoisted exported functions from multiple ancestors', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-esm-cycle-3hop-'))
    try {
      fs.writeFileSync(
        path.join(dir, 'a.ts'),
        'export * from "./b"\nexport function fromA(): string { return "A" }\n',
      )
      fs.writeFileSync(
        path.join(dir, 'b.ts'),
        'export * from "./c"\nexport function fromB(): string { return "B" }\n',
      )
      fs.writeFileSync(
        path.join(dir, 'c.ts'),
        'import { fromA } from "./a"\nimport { fromB } from "./b"\nexport const combined = fromA() + "+" + fromB()\n',
      )

      const mod = await import(pathToFileURL(path.join(dir, 'a.ts')).href)
      expect(mod.combined).toBe('A+B')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('hoists functions re-exported via sibling export * before earlier cyclic dependency runs', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-esm-cycle-star-'))
    try {
      fs.writeFileSync(
        path.join(dir, 'order.ts'),
        'export const order: string[] = []\n',
      )
      fs.writeFileSync(
        path.join(dir, 'index.ts'),
        [
          'export * from "./random"',
          'export * from "./buffer"',
          'import { order } from "./order"',
          'order.push("index")',
          'export function fillString(ch: string, n: number): string { return ch.repeat(n) }',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(dir, 'buffer.ts'),
        [
          'import { order } from "./order"',
          'order.push("buffer")',
          'export function createBuffer(s = ""): { data: string } { return { data: s } }',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(dir, 'hash.ts'),
        [
          'import { createBuffer, fillString } from "./index"',
          'import { order } from "./order"',
          'order.push("hash")',
          'export function hashInit(): string { return createBuffer(fillString("x", 4)).data }',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(dir, 'random.ts'),
        [
          'import { hashInit } from "./hash"',
          'import { order } from "./order"',
          'order.push("random")',
          'export const seeded = hashInit()',
        ].join('\n'),
      )

      const mod = await import(pathToFileURL(path.join(dir, 'index.ts')).href)
      const orderMod = await import(pathToFileURL(path.join(dir, 'order.ts')).href)
      expect(mod.seeded).toBe('xxxx')
      expect(orderMod.order).toEqual(['hash', 'random', 'buffer', 'index'])
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('pre-instantiates non-hoisting ESM modules entered via cyclic export * barrels', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-esm-cycle-const-entry-'))
    try {
      fs.writeFileSync(
        path.join(dir, 'md5.ts'),
        'import { createBuffer } from "./utils"\nexport const md5 = { create: () => createBuffer("md5-ok") }\n',
      )
      fs.writeFileSync(
        path.join(dir, 'hash-index.ts'),
        'export * from "./md5"\nexport function shaInit() { return "sha" }\n',
      )
      fs.writeFileSync(
        path.join(dir, 'utils.ts'),
        'import { shaInit } from "./hash-index"\nexport const hashTag = shaInit()\nexport function createBuffer(s: string) { return `${hashTag}:${s}` }\n',
      )

      const mod = await import(pathToFileURL(path.join(dir, 'md5.ts')).href)
      expect(mod.md5.create()).toBe('sha:md5-ok')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })
})
