// A program started through a package script can still talk to its parent. Also holds on Bun.
import { afterAll, expect, test } from 'bun:test'
import { mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const root = realpathSync(mkdtempSync(join(tmpdir(), 'home-script-ipc-')))
afterAll(() => rmSync(root, { recursive: true, force: true }))

test('messages pass through `run`', async () => {
  writeFileSync(join(root, 'package.json'), JSON.stringify({ name: 'x', scripts: { talk: `"${process.execPath}" child.ts` } }))
  writeFileSync(join(root, 'child.ts'), `process.on('message', (message: any) => {
  process.send!({ echo: message })
  process.disconnect!()
})
process.send!('ready')
`)
  const messages: unknown[] = []
  const child = Bun.spawn([process.execPath, 'run', 'talk'], {
    cwd: root, stdio: ['ignore', 'pipe', 'pipe'],
    ipc(message, subprocess) {
      messages.push(message)
      if (message === 'ready') subprocess.send({ n: 1 })
    },
  })
  const late = setTimeout(() => child.kill(), 4000)
  const code = await child.exited
  clearTimeout(late)
  expect(messages).toEqual(['ready', { echo: { n: 1 } }])
  expect(code).toBe(0)
})
