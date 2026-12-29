// An open file and its path have to tell the same story. On Linux the dates of an open file were from 1970.
import { expect, test } from 'bun:test'
import { closeSync, fstat, fstatSync, mkdtempSync, openSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { open } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { promisify } from 'node:util'

test('fstat gives what stat gives', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-fstat-'))
  const path = join(dir, 'file')
  writeFileSync(path, 'some text')
  const fd = openSync(path, 'r')
  const handle = await open(path, 'r')
  try {
    const expected = statSync(path)
    const keys = ['dev', 'ino', 'mode', 'nlink', 'uid', 'gid', 'size', 'blksize', 'blocks', 'mtimeMs', 'ctimeMs', 'birthtimeMs'] as const
    expect(Date.now() - expected.mtimeMs).toBeLessThan(60_000)
    for (const stat of [fstatSync(fd), await promisify(fstat)(fd), await handle.stat()]) {
      for (const key of keys) expect([key, stat[key]]).toEqual([key, expected[key]])
      expect(stat.mtime).toEqual(expected.mtime)
    }
    expect(fstatSync(fd, { bigint: true }).mtimeNs).toBe(statSync(path, { bigint: true }).mtimeNs)
  }
  finally {
    await handle.close()
    closeSync(fd)
    rmSync(dir, { recursive: true, force: true })
  }
})
