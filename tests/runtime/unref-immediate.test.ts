import { expect, test } from 'bun:test'

function run(source: string) {
  const { stdout, exitCode } = Bun.spawnSync({ cmd: [process.execPath, '-e', source], stdout: 'pipe', stderr: 'inherit' })
  expect(exitCode).toBe(0)
  return stdout.toString().trim().split('\n').join(' ')
}

test('an unreferenced immediate does not run on its own', () => {
  expect(run(`setImmediate(() => console.log('ran')).unref()`)).toBe('')
})

test('an unreferenced immediate runs while something else is pending', () => {
  expect(run(`setImmediate(() => console.log('ran')).unref(); setImmediate(() => console.log('other'))`)).toBe('ran other')
  expect(run(`setImmediate(() => console.log('ran')).unref(); setTimeout(() => console.log('other'), 5)`)).toBe('ran other')
})

test('an unreferenced immediate runs while a server is listening', () => {
  expect(run(`const server = Bun.serve({ port: 0, fetch: () => new Response() }); setImmediate(() => { console.log('ran'); server.stop(true) }).unref()`)).toBe('ran')
})
