import { afterAll, describe, expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const root = mkdtempSync(join(tmpdir(), 'home-require-esm-'))
afterAll(() => rmSync(root, { recursive: true, force: true }))
const files = {
  'named.mjs': 'const f = () => "f"; export default 1; export { f as "module.exports" }',
  'plain.mjs': 'export default 1; export const x = 2',
  'own.mjs': 'import { createRequire } from "node:module"; const require = createRequire(import.meta.url); const exports = 1, module = 2, __filename = 3, __dirname = 4; export const all = [require("node:path").sep, exports, module, __filename, __dirname].join()',
  'a.cjs': 'const f = require("./named.mjs"), p = require("./plain.mjs"), o = require("./own.mjs"); console.log(f(), f === require("./named.mjs"), p.default, p.x, o.all); import("./named.mjs").then(ns => console.log(ns.default, ns["module.exports"] === f))',
}
// Bun's bundler gives the namespace here, so only main's own test covers "module.exports" in a bundle.
Object.assign(files, { 'b.cjs': 'const p = require("./plain.mjs"), o = require("./own.mjs"); console.log(p.default, p.x, o.all)' })
for (const [name, content] of Object.entries(files)) writeFileSync(join(root, name), content)
const expected = 'f true 1 2 /,1,2,3,4\n1 true\n'
const run = (file: string) => {
  const { stdout, stderr } = Bun.spawnSync([process.execPath, file], { cwd: root })
  return stdout.toString() + stderr.toString()
}

describe('require() of an ES module', () => {
  test('gives what it exports as "module.exports"', () => {
    expect(run('a.cjs')).toBe(expected)
  })
  test('works in a bundle, whatever names the module declares', async () => {
    for (const target of ['bun', 'node'] as const) {
      const built = await Bun.build({ entrypoints: [join(root, 'b.cjs')], outdir: join(root, target), target })
      expect(built.success).toBe(true)
      expect(run(join(target, 'b.js'))).toBe('1 2 /,1,2,3,4\n')
    }
  })
})
