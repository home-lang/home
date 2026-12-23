import { describe, expect, test } from 'bun:test'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

describe('ESM live bindings, function identity, Function.prototype.toString, and anonymous default exports', () => {
  test('anonymous export default function, async function, generator, and class execute cleanly', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-anon-default-'))
    try {
      const fnPath = path.join(dir, 'anon-fn.ts')
      const asyncPath = path.join(dir, 'anon-async.ts')
      const genPath = path.join(dir, 'anon-gen.ts')
      const clsPath = path.join(dir, 'anon-cls.ts')

      fs.writeFileSync(
        fnPath,
        'export default function (this: { offset: number }, x: number): number { return this.offset + x; }\n',
      )
      fs.writeFileSync(
        asyncPath,
        'export default async function (x: number): Promise<number> { return x * 2; }\n',
      )
      fs.writeFileSync(
        genPath,
        'export default function* (n: number): Generator<number> { for (let i = 0; i < n; i++) yield i; }\n',
      )
      fs.writeFileSync(
        clsPath,
        'export default class { value: number; constructor(v: number) { this.value = v; } }\n',
      )

      const fnMod = await import(pathToFileURL(fnPath).href)
      expect(fnMod.default.call({ offset: 10 }, 5)).toBe(15)

      const asyncMod = await import(pathToFileURL(asyncPath).href)
      expect(await asyncMod.default(7)).toBe(14)

      const genMod = await import(pathToFileURL(genPath).href)
      expect([...genMod.default(3)]).toEqual([0, 1, 2])

      const clsMod = await import(pathToFileURL(clsPath).href)
      const inst = new clsMod.default(42)
      expect(inst.value).toBe(42)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('live ESM bindings observe export let primitive and function mutations across static imports and re-exports', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-live-esm-'))
    try {
      const prefixPath = path.join(dir, 'prefix.ts')
      const localePath = path.join(dir, 'locale.ts')
      const defaultLocalePath = path.join(dir, 'defaultLocale.ts')
      const indexPath = path.join(dir, 'index.ts')
      const consumerPath = path.join(dir, 'consumer.ts')

      fs.writeFileSync(
        prefixPath,
        [
          'export let prefixExponent: number | undefined',
          'export default function computePrefix(x: number): string {',
          '  prefixExponent = x >= 1000 ? 3 : 0',
          '  return String(x >= 1000 ? x / 1000 : x)',
          '}',
        ].join('\n'),
      )
      fs.writeFileSync(
        localePath,
        [
          'import computePrefix, { prefixExponent } from "./prefix.ts"',
          'export default function makeFormatter(unit: string) {',
          '  return function formatValue(x: number): string {',
          '    const body = computePrefix(x)',
          '    const suffix = prefixExponent === 3 ? "k" : ""',
          '    return `${body}${suffix}${unit}`',
          '  }',
          '}',
        ].join('\n'),
      )
      fs.writeFileSync(
        defaultLocalePath,
        [
          'import makeFormatter from "./locale.ts"',
          'export let format: (x: number) => string',
          'export default function setDefaultLocale(unit: string) {',
          '  const next = makeFormatter(unit)',
          '  format = next',
          '  return { format: next }',
          '}',
          'setDefaultLocale("$")',
        ].join('\n'),
      )
      fs.writeFileSync(
        indexPath,
        'export { default as setDefaultLocale, format } from "./defaultLocale.ts"\n',
      )
      fs.writeFileSync(
        consumerPath,
        [
          'import { format, setDefaultLocale } from "./index.ts"',
          'export function runCheck() {',
          '  const before = format(999500)',
          '  const beforeRef = format',
          '  const next = setDefaultLocale("€")',
          '  const afterRef = format',
          '  const after = format(999500)',
          '  const sameAsReturned = format === next.format',
          '  const changed = beforeRef !== afterRef',
          '  return { before, after, sameAsReturned, changed }',
          '}',
        ].join('\n'),
      )

      const consumer = await import(pathToFileURL(consumerPath).href)
      expect(consumer.runCheck()).toEqual({
        before: '999.5k$',
        after: '999.5k€',
        sameAsReturned: true,
        changed: true,
      })
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('re-exported functions preserve strict reference identity, strict-mode this=undefined, and Function.prototype.toString source', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-fn-identity-'))
    try {
      const bisectPath = path.join(dir, 'bisect.ts')
      const indexPath = path.join(dir, 'index.ts')
      const runtimeSrcPath = path.join(dir, 'runtime-src.ts')
      const consumerPath = path.join(dir, 'consumer.ts')

      fs.writeFileSync(
        bisectPath,
        [
          'function makeBisector() {',
          '  function right(this: unknown, n: number) { return { self: this, n }; }',
          '  return { right };',
          '}',
          'const b = makeBisector()',
          'export const bisectRight = b.right',
          'export default bisectRight',
        ].join('\n'),
      )
      fs.writeFileSync(
        indexPath,
        'export { default as bisect, bisectRight } from "./bisect.ts"\n',
      )
      fs.writeFileSync(
        runtimeSrcPath,
        'export function createHelper(x: number): number { return x + 41; }\n',
      )
      fs.writeFileSync(
        consumerPath,
        [
          'import { bisect, bisectRight } from "./index.ts"',
          'import { createHelper } from "./runtime-src.ts"',
          'export function verify() {',
          '  const identical = bisect === bisectRight',
          '  const callRes = bisectRight(7)',
          '  const fnSource = createHelper.toString()',
          '  const compiled = new Function(`var createHelper = ${fnSource}; return createHelper(1);`)()',
          '  return { identical, callThis: callRes.self, callN: callRes.n, hasNativeCode: fnSource.includes("[native code]"), compiled }',
          '}',
        ].join('\n'),
      )

      const consumer = await import(pathToFileURL(consumerPath).href)
      expect(consumer.verify()).toEqual({
        identical: true,
        callThis: undefined,
        callN: 7,
        hasNativeCode: false,
        compiled: 42,
      })
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('shadowed parameters, var/let/const declarations, catch, loops, and object methods never corrupt live imports', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-shadow-live-'))
    try {
      const depPath = path.join(dir, 'dep.ts')
      const modPath = path.join(dir, 'mod.ts')

      fs.writeFileSync(
        depPath,
        [
          'export let val = 10',
          'export function setVal(n: number) { val = n }',
          'export function tag(strings: TemplateStringsArray, v: number) { return `${strings[0]}${v}:${String(this)}`; }',
          'export class Base<T> { item: T; constructor(item: T) { this.item = item; } }',
        ].join('\n'),
      )
      fs.writeFileSync(
        modPath,
        [
          'import { val, setVal, tag, Base } from "./dep.ts"',
          'export class Derived extends Base<number> {}',
          'export function checkAll() {',
          '  setVal(25)',
          '  const shorthand = { val }',
          '  const objMethod = { val() { return val } }',
          '  const paramShadow = (val: number, fallback = val) => val + fallback',
          '  const defaultUsesOuter = (x = val) => x',
          '  const varHoist = () => { if (false) { var val = 99 } return typeof val }',
          '  const blockShadow = () => { let inner = 0; { let val = 3; inner = val; } return [inner, val]; }',
          '  const catchShadow = () => { try { throw 7 } catch (val) { return [val, (() => val)()] } }',
          '  const renamed = ({ val: local }: { val: number }) => [local, val]',
          '  const tagged = tag`v=${val}`',
          '  const inst = new Derived(val)',
          '  return {',
          '    shorthand: shorthand.val,',
          '    objMethod: objMethod.val(),',
          '    paramShadow: paramShadow(4),',
          '    defaultUsesOuter: defaultUsesOuter(),',
          '    varHoist: varHoist(),',
          '    blockShadow: blockShadow(),',
          '    catchShadow: catchShadow(),',
          '    renamed: renamed({ val: 1 }),',
          '    tagged,',
          '    instItem: inst.item,',
          '  }',
          '}',
        ].join('\n'),
      )

      const mod = await import(pathToFileURL(modPath).href)
      expect(mod.checkAll()).toEqual({
        shorthand: 25,
        objMethod: 25,
        paramShadow: 8,
        defaultUsesOuter: 25,
        varHoist: 'undefined',
        blockShadow: [3, 25],
        catchShadow: [7, 7],
        renamed: [1, 25],
        tagged: 'v=25:undefined',
        instItem: 25,
      })
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('destructured exports expose live bindings for every declared identifier', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-destruct-export-'))
    try {
      const srcPath = path.join(dir, 'src.ts')
      fs.writeFileSync(
        srcPath,
        [
          'export const { a, b: renamed } = { a: 1, b: 2 }',
          'export const [first, second] = [3, 4]',
        ].join('\n'),
      )
      const mod = await import(pathToFileURL(srcPath).href)
      expect([mod.a, mod.renamed, mod.first, mod.second]).toEqual([1, 2, 3, 4])
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })
})
