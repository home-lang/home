import { describe, expect, test } from 'bun:test'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

describe('tsconfig extends with package-local paths without baseUrl', () => {
  test('resolves child paths relative to child tsconfig directory when parent only had paths without baseUrl', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-tsconfig-extends-paths-'))
    try {
      fs.mkdirSync(path.join(dir, 'packages/core/src'), { recursive: true })
      fs.mkdirSync(path.join(dir, 'packages/app/src'), { recursive: true })
      fs.mkdirSync(path.join(dir, 'packages/inherit/src'), { recursive: true })

      fs.writeFileSync(
        path.join(dir, 'tsconfig.json'),
        JSON.stringify({
          compilerOptions: {
            paths: {
              '@demo/core': ['./packages/core/src'],
            },
          },
        }),
      )
      fs.writeFileSync(
        path.join(dir, 'packages/app/tsconfig.json'),
        JSON.stringify({
          extends: '../../tsconfig.json',
          compilerOptions: {
            paths: {
              '@demo/core': ['../core/src'],
            },
          },
        }),
      )
      fs.writeFileSync(
        path.join(dir, 'packages/inherit/tsconfig.json'),
        JSON.stringify({
          extends: '../../tsconfig.json',
          compilerOptions: { noEmit: true },
        }),
      )
      fs.writeFileSync(path.join(dir, 'packages/core/src/index.ts'), 'export const answer = 42\n')
      fs.writeFileSync(
        path.join(dir, 'packages/app/src/entry.ts'),
        'import { answer } from "@demo/core"\nexport const value = answer + 1\n',
      )
      fs.writeFileSync(
        path.join(dir, 'packages/inherit/src/entry.ts'),
        'import { answer } from "@demo/core"\nexport const value = answer + 2\n',
      )

      const appMod = await import(pathToFileURL(path.join(dir, 'packages/app/src/entry.ts')).href)
      expect(appMod.value).toBe(43)

      const inheritMod = await import(pathToFileURL(path.join(dir, 'packages/inherit/src/entry.ts')).href)
      expect(inheritMod.value).toBe(44)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })
})
