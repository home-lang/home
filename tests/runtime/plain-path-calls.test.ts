import { describe, expect, test } from 'bun:test'
import { existsSync, lstatSync, mkdtempSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, posix } from 'node:path'
import { fileURLToPath } from 'node:url'

// The calls nearly every program makes, with the input nearly all of them give,
// take a shorter way. The answers have to be those of the long one.
describe('plain paths', () => {
  test('take a path apart', () => {
    for (const [path, dir, base, ext] of [
      ['/a/b.ts', '/a', 'b.ts', '.ts'],
      ['/a/b/', '/a', 'b', ''],
      ['/a', '/', 'a', ''],
      ['//a', '//', 'a', ''],
      ['a/b', 'a', 'b', ''],
      ['a', '.', 'a', ''],
      ['/', '/', '', ''],
      ['', '.', '', ''],
      ['/a/.env', '/a', '.env', ''],
      ['/a/..', '/a', '..', ''],
      ['/a/...', '/a', '...', '.'],
      ['/a.b/c', '/a.b', 'c', ''],
      ['/a/b.', '/a', 'b.', '.'],
      ['/é/👍.x.ts', '/é', '👍.x.ts', '.ts'],
    ]) {
      expect([path, posix.dirname(path), posix.basename(path), posix.extname(path)]).toEqual([path, dir, base, ext])
    }
    expect(posix.basename('/a/b.ts', '.ts')).toBe('b')
    expect(posix.basename('/a/.ts', '.ts')).toBe('.ts')
    expect(posix.basename('.ts', '.ts')).toBe('')
    expect(posix.basename('/a/b.ts', 'xxb.ts')).toBe('b.ts')
  })

  test('put paths together', () => {
    expect(posix.join('/a', 'b', '', 'c.ts')).toBe('/a/b/c.ts')
    expect(posix.join('/a/b', '../c')).toBe('/a/c')
    expect(posix.join('a', './b/')).toBe('a/b/')
    expect(posix.join('', '')).toBe('.')
    expect(posix.normalize('/a/.cache/b')).toBe('/a/.cache/b')
    expect(posix.normalize('/a/./b//c/..')).toBe('/a/b')
    expect(posix.resolve('/a', '/b/.c')).toBe('/b/.c')
    expect(posix.resolve('/a', '/b/')).toBe('/b')
    expect(posix.resolve('/a', '/b/..')).toBe('/')
    expect(posix.resolve('/a/b', '../c')).toBe('/a/c')
    expect(posix.relative('/a', '/a/b/c')).toBe('b/c')
    expect(posix.relative('/a', '/ab')).toBe('../ab')
    expect(posix.relative('/', '/a')).toBe('a')
    expect(() => posix.join('/a', 1 as never)).toThrow()
  })

  test('turn a file URL into a path', () => {
    expect(fileURLToPath('file:///a/.b/c.ts')).toBe('/a/.b/c.ts')
    expect(fileURLToPath('file:///a/../b')).toBe('/b')
    expect(fileURLToPath('file:///a%20b?q#h')).toBe('/a b')
    expect(fileURLToPath('file:///')).toBe('/')
    expect(fileURLToPath(new URL('file:///a/b'))).toBe('/a/b')
    expect(() => fileURLToPath('file:///a%2Fb')).toThrow()
    expect(() => fileURLToPath('file://host/a')).toThrow()
    expect(() => fileURLToPath('https://host/a')).toThrow()
  })
})

describe('the folder the program is in', () => {
  test('follows chdir, and stays when that fails', () => {
    const before = process.cwd()
    const folder = realpathSync(mkdtempSync(join(tmpdir(), 'cwd-')))
    try {
      process.chdir(folder)
      expect(process.cwd()).toBe(folder)
      expect(() => process.chdir(join(folder, 'missing'))).toThrow()
      expect(process.cwd()).toBe(folder)
      expect(posix.resolve('x')).toBe(`${folder}/x`)
    }
    finally {
      process.chdir(before)
      rmSync(folder, { recursive: true, force: true })
    }
    expect(process.cwd()).toBe(before)
  })
})

describe('what a file is', () => {
  const folder = mkdtempSync(join(tmpdir(), 'stat-'))
  const file = join(folder, 'file')
  writeFileSync(file, 'four')
  symlinkSync(file, join(folder, 'link'))

  test('reads the same for every way to ask', () => {
    const plain = statSync(file)
    expect(plain.size).toBe(4)
    expect(plain.isFile()).toBe(true)
    expect(Math.abs(plain.mtime.getTime() - plain.mtimeMs)).toBeLessThan(1.5)
    expect(Object.keys(plain)).toEqual(expect.arrayContaining(['dev', 'mode', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'ino', 'size', 'blocks', 'atimeMs', 'mtimeMs', 'ctimeMs', 'birthtimeMs']))
    expect(statSync(Buffer.from(file)).ino).toBe(plain.ino)
    expect(statSync(new URL(`file://${file}`)).ino).toBe(plain.ino)
    expect(statSync(file, { bigint: true }).size).toBe(4n)
    expect(lstatSync(join(folder, 'link')).isSymbolicLink()).toBe(true)
    expect(statSync(join(folder, 'link')).isFile()).toBe(true)
  })

  test('says what is wrong', () => {
    const missing = join(folder, 'missing')
    expect(existsSync(missing)).toBe(false)
    expect(statSync(missing, { throwIfNoEntry: false })).toBe(undefined as never)
    expect(() => statSync(missing)).toThrow('ENOENT')
    expect(() => statSync(`${file}\0`)).toThrow()
    expect(() => statSync(1 as never)).toThrow()
    rmSync(folder, { recursive: true, force: true })
  })
})
