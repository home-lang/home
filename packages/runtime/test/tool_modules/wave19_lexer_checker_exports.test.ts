import { describe, expect, test } from 'bun:test'
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Wave 19 lexer, checker, and package.json wildcard exports', () => {
  test('contextual/type keywords before division do not scan as regex literals', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave19-lex-'))
    try {
      const file = join(dir, 'number.js')
      writeFileSync(
        file,
        'export class NumberHelper{static percentage(number){return number/100}static ratio(string,type,boolean,any){return string/2+type/2+boolean/2+any/2}}\n',
      )
      const mod = await import(file)
      expect(mod.NumberHelper.percentage(250)).toBe(2.5)
      expect(mod.NumberHelper.ratio(10, 20, 30, 40)).toBe(50)
      const built = await Bun.build({ entrypoints: [file], target: 'bun' })
      expect(built.success).toBe(true)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('import.meta.resolve falls back to real package.json when wildcard exports target is absent', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave19-pkg-'))
    try {
      const starPkg = join(dir, 'node_modules', '@scope', 'actions')
      mkdirSync(join(starPkg, 'dist'), { recursive: true })
      writeFileSync(
        join(starPkg, 'package.json'),
        JSON.stringify({
          name: '@scope/actions',
          type: 'module',
          exports: {
            '.': { bun: './dist/index.js', import: './dist/index.js', default: './dist/index.js' },
            './*': { bun: './dist/*.js', import: './dist/*.js', default: './dist/*.js' },
          },
        }),
      )
      writeFileSync(
        join(starPkg, 'dist', 'index.js'),
        'export function pkgUrl() { return import.meta.resolve("@scope/actions/package.json"); }\n',
      )

      const blockedPkg = join(dir, 'node_modules', '@scope', 'blocked')
      mkdirSync(blockedPkg, { recursive: true })
      writeFileSync(
        join(blockedPkg, 'package.json'),
        JSON.stringify({
          name: '@scope/blocked',
          type: 'module',
          exports: { '.': './index.js', './package.json': null },
        }),
      )
      writeFileSync(join(blockedPkg, 'index.js'), 'export const ok = true;\n')

      const entry = join(dir, 'entry.mjs')
      writeFileSync(
        entry,
        `import { pkgUrl } from '@scope/actions';
export const resolved = pkgUrl();
export const hidden = import.meta.resolve('@scope/blocked/package.json');
`,
      )
      const mod = await import(entry)
      expect(mod.resolved.endsWith('/node_modules/@scope/actions/package.json')).toBe(true)
      // Bun finds the manifest even when the package maps it to null.
      expect(mod.hidden.endsWith('/node_modules/@scope/blocked/package.json')).toBe(true)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('home tsc handles cross-file inherited generic classes with default type parameters', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave19-tsc-'))
    try {
      writeFileSync(
        join(dir, 'tsconfig.json'),
        JSON.stringify({
          compilerOptions: {
            target: 'ES2022',
            module: 'ESNext',
            moduleResolution: 'bundler',
            strict: true,
            noEmit: true,
            types: [],
          },
        }),
      )
      writeFileSync(
        join(dir, 'base.ts'),
        `export class QueryBuilder<T = any, U = T> {
  value!: T
  extra!: U
  static make<X = number>(): QueryBuilder<X> { return new QueryBuilder<X>() }
}
export class ModelBase<T = string> extends QueryBuilder<T> {
  tag!: T
}
export class UserModel extends ModelBase {
  name!: string
}
`,
      )
      writeFileSync(
        join(dir, 'entry.ts'),
        `import * as M from './base'
export const u: typeof M.UserModel = M.UserModel
export const m: typeof M.ModelBase = M.ModelBase
`,
      )
      const res = Bun.spawnSync([process.execPath, 'tsc', '--noEmit', '-p', join(dir, 'tsconfig.json')])
      expect(res.exitCode).toBe(0)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
