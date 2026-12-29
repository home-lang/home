// A program may take the iterator away from arrays, as Node's own tests do. The event loop has to go on without it.
import { expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const program = `
  const Iterator = Object.getPrototypeOf([][Symbol.iterator]())
  delete Array.prototype[Symbol.iterator]
  delete Iterator.next
  setTimeout(() => console.log('still going'), 5)
`

test('the event loop does without array iterators', async () => {
  const folder = mkdtempSync(join(tmpdir(), 'no-array-iterator-'))
  try {
    writeFileSync(join(folder, 'program.cjs'), program)
    const child = Bun.spawn({ cmd: [process.execPath, join(folder, 'program.cjs')], stdout: 'pipe', stderr: 'pipe' })
    const [out, err, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited])
    expect(err).toBe('')
    expect(out.trim()).toBe('still going')
    expect(code).toBe(0)
  }
  finally {
    rmSync(folder, { recursive: true, force: true })
  }
})
