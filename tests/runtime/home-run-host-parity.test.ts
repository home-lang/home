import { expect, test } from 'bun:test'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

const source = `
const piped = Bun.spawn(['/bin/sh', '-c', 'echo out; echo err >&2; exit 3'], { stdout: 'pipe', stderr: 'pipe' })
console.log((await new Response(piped.stdout).text()).trim(), (await new Response(piped.stderr).text()).trim(), await piped.exited)
const cat = Bun.spawn({ cmd: ['cat'], stdin: 'pipe', stdout: 'pipe' })
cat.stdin.write('abc')
cat.stdin.end()
console.log(await cat.stdout.text(), await cat.exited)
const killed = Bun.spawn(['sleep', '20'])
killed.kill(9)
console.log(await killed.exited, killed.signalCode)
const server = Bun.serve({ port: 0, fetch: () => new Response('served') })
console.log(await (await fetch(server.url)).text(), typeof Bun.gc)
server.stop(true)
console.log(process.argv.slice(2).join())
`

// Bun defines `bun run file` and `bun file` as the same operation.
test('home run <file> provides the same host as home <file>', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-run-host-'))
  try {
    const entry = path.join(dir, 'entry.ts')
    fs.writeFileSync(entry, source)
    const expected = ['out err 3', 'abc 0', '137 SIGKILL', 'served function', 'x,--y', ''].join('\n')
    for (const prefix of [[], ['run']]) {
      const result = spawnSync(process.execPath, [...prefix, entry, 'x', '--y'], { encoding: 'utf8', timeout: 30000 })
      expect(result.stderr).toBe('')
      expect(result.stdout).toBe(expected)
      expect(result.status).toBe(0)
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
})
