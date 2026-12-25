import { afterAll, expect, test } from 'bun:test'
import fs from 'node:fs'
import fsp from 'node:fs/promises'
import os from 'node:os'
import path from 'node:path'

const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'home-stats-'))
const file = path.join(directory, 'a.txt')
fs.writeFileSync(file, 'hello')
afterAll(() => fs.rmSync(directory, { recursive: true, force: true }))

const call = (run: (callback: (error: Error | null) => void) => void) =>
  new Promise<void>((resolve, reject) => { run(error => (error ? reject(error) : resolve())) })

test('stat results are Stats', async () => {
  const stats = fs.statSync(file)
  expect(stats).toBeInstanceOf(fs.Stats)
  expect(Object.keys(stats).join()).toBe('dev,ino,mode,nlink,uid,gid,rdev,size,blksize,blocks,atimeMs,mtimeMs,ctimeMs,birthtimeMs')
  expect([stats.isFile(), stats.isDirectory(), fs.statSync(directory).isDirectory(), stats.size]).toEqual([true, false, true, 5])
  expect(stats.mtime.getTime()).toBe(Math.trunc(stats.mtimeMs))
  expect(await fsp.stat(file)).toBeInstanceOf(fs.Stats)
  expect(await fsp.lstat(file)).toBeInstanceOf(fs.Stats)
  const big = fs.statSync(file, { bigint: true })
  expect([big.constructor.name, big.size, typeof big.mtimeNs]).toEqual(['BigIntStats', 5n, 'bigint'])
  expect(big.mtimeMs).toBe(big.mtimeNs / 1000000n)
  expect((await fsp.stat(file, { bigint: true })).size).toBe(5n)
  await expect(fsp.stat(path.join(directory, 'none'))).rejects.toMatchObject({ code: 'ENOENT', syscall: 'stat' })
})

test('timestamps can be set by path, link and descriptor', async () => {
  fs.utimesSync(file, 1000, 2000.5)
  expect([fs.statSync(file).atimeMs, fs.statSync(file).mtimeMs]).toEqual([1000000, 2000500])
  await call(done => fs.utimes(file, new Date(5000), '7', done))
  expect(fs.statSync(file).mtimeMs).toBe(7000)
  const descriptor = fs.openSync(file, 'r+')
  fs.futimesSync(descriptor, 10, 20)
  expect(fs.fstatSync(descriptor).mtimeMs).toBe(20000)
  await call(done => fs.futimes(descriptor, 11, 21, done))
  fs.closeSync(descriptor)
  const link = path.join(directory, 'link')
  fs.symlinkSync(file, link)
  await fsp.lutimes(link, 1, 3)
  expect([fs.lstatSync(link).mtimeMs, fs.statSync(file).mtimeMs]).toEqual([3000, 21000])
  expect(() => fs.utimesSync(file, NaN, 1)).toThrow('atime must be a number or a Date')
  expect(() => fs.utimesSync(path.join(directory, 'none'), 1, 1)).toThrow('ENOENT: no such file or directory, utime')
})

test('disposable directories and blobs', async () => {
  const made = fs.mkdtempDisposableSync(path.join(directory, 'q'))
  expect(fs.existsSync(made.path)).toBe(true)
  made.remove()
  expect(fs.existsSync(made.path)).toBe(false)
  const blob = await fs.openAsBlob(file, { type: 'text/x' })
  expect([blob.size, await blob.text()]).toEqual([5, 'hello'])
})

test('watchFile reports changes and missing files', async () => {
  const [now, before] = await new Promise<[fs.Stats, fs.Stats]>(resolve => {
    fs.watchFile(file, { interval: 20 }, (current, previous) => {
      fs.unwatchFile(file)
      resolve([current, previous])
    })
    setTimeout(() => fs.writeFileSync(file, 'longer text'), 60)
  })
  expect([now.size, before.size]).toEqual([11, 5])
  const none = path.join(directory, 'none')
  const missing = await new Promise<fs.Stats>(resolve => {
    fs.watchFile(none, { interval: 20 }, current => {
      fs.unwatchFile(none)
      resolve(current)
    })
  })
  expect([missing.size, missing.mtimeMs, missing.nlink]).toEqual([0, 0, 0])
})
