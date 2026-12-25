import { afterAll, describe, expect, test } from 'bun:test'
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const directory = mkdtempSync(join(tmpdir(), 'home-archive-'))
afterAll(() => rmSync(directory, { recursive: true, force: true }))
const contents = { 'hello.txt': 'Hello', 'data/bytes.bin': new Uint8Array([0, 255, 1]), 'data/blob.txt': new Blob(['blob']) }

describe('Bun.Archive', () => {
  test('round trip through bytes', async () => {
    const archive = new Bun.Archive(await new Bun.Archive(contents).bytes())
    const files = await archive.files()
    expect([...files.keys()].sort()).toEqual(['data/blob.txt', 'data/bytes.bin', 'hello.txt'])
    expect(await files.get('hello.txt')!.text()).toBe('Hello')
    expect(await files.get('data/bytes.bin')!.bytes()).toEqual(new Uint8Array([0, 255, 1]))
    expect([...(await archive.files('data/*')).keys()].sort()).toEqual(['data/blob.txt', 'data/bytes.bin'])
  })
  test('gzip', async () => {
    const bytes = await new Bun.Archive(contents, { compress: 'gzip', level: 9 }).bytes()
    expect([bytes[0], bytes[1]]).toEqual([0x1F, 0x8B])
    expect(await (await new Bun.Archive(bytes).files()).get('hello.txt')!.text()).toBe('Hello')
  })
  test('extracts to disk, and tar reads and writes the same format', async () => {
    const target = join(directory, 'out')
    expect(await new Bun.Archive(contents).extract(target)).toBeGreaterThanOrEqual(3)
    expect(readFileSync(join(target, 'data/blob.txt'), 'utf8')).toBe('blob')
    const path = join(directory, 'a.tar.gz')
    await Bun.write(path, new Bun.Archive(contents, { compress: 'gzip' }))
    expect(Bun.spawnSync(['tar', '-tzf', path]).stdout.toString()).toContain('hello.txt')
    writeFileSync(join(directory, 'from-tar.txt'), 'system')
    const made = Bun.spawnSync(['tar', '-cf', '-', '-C', directory, 'from-tar.txt']).stdout
    expect(await (await new Bun.Archive(made).files()).get('from-tar.txt')!.text()).toBe('system')
  })
  test('nothing escapes the target', async () => {
    const target = join(directory, 'inside')
    await new Bun.Archive({ '../escaped.txt': 'x', 'kept.txt': 'y' }).extract(target).catch(() => {})
    expect(existsSync(join(directory, 'escaped.txt'))).toBe(false)
  })
  test('what is not an archive', async () => {
    expect(() => new (Bun.Archive as any)()).toThrow()
    expect(new Bun.Archive(new TextEncoder().encode('not a tar')).files()).rejects.toThrow()
  })
})
