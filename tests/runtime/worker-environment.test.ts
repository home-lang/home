import { expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

test('a worker sees only the environment it was given', async () => {
  const folder = mkdtempSync(join(tmpdir(), 'worker-env-'))
  try {
    writeFileSync(join(folder, '.env'), 'FROM_FILE=secret\n')
    writeFileSync(join(folder, 'worker.cjs'), 'require("node:worker_threads").parentPort.postMessage([process.env.ONLY, process.env.NUMBER, process.env.FROM_PARENT, process.env.FROM_FILE].map(String))')
    writeFileSync(join(folder, 'main.mjs'), `
      import { Worker } from 'node:worker_threads'
      const ask = env => new Promise((resolve, reject) => {
        const worker = new Worker('./worker.cjs', env ? { env } : {})
        worker.once('error', reject)
        worker.once('message', async (value) => { await worker.terminate(); resolve(value) })
      })
      console.log(JSON.stringify([await ask({ ONLY: 'this', NUMBER: 5 }), await ask()]))
    `)
    const child = Bun.spawn([process.execPath, 'main.mjs'], { cwd: folder, env: { PATH: process.env.PATH, HOME: process.env.HOME, FROM_PARENT: 'yes' }, stdout: 'pipe', stderr: 'inherit' })
    expect(JSON.parse(await new Response(child.stdout).text())).toEqual([
      ['this', '5', 'undefined', 'undefined'],
      ['undefined', 'undefined', 'yes', 'secret'],
    ])
  }
  finally {
    rmSync(folder, { recursive: true, force: true })
  }
})
