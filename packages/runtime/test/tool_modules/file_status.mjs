import assert from 'node:assert/strict'
import crypto from 'node:crypto'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-status-'))
try {
  const file = path.join(dir, 'a.txt')
  const link = path.join(dir, 'link')
  fs.writeFileSync(file, 'hello')
  fs.symlinkSync(file, link)
  fs.utimesSync(file, 1700000000.25, 1700000001.5)

  const stats = fs.statSync(file)
  assert.equal(stats.size, 5)
  assert.ok(stats instanceof fs.Stats)
  assert.ok(stats.isFile() && !stats.isDirectory() && !stats.isSymbolicLink())
  assert.equal(stats.atimeMs, 1700000000250)
  assert.equal(stats.mtimeMs, 1700000001500)
  assert.ok(stats.mtime instanceof Date)
  assert.equal(stats.mtime.getTime(), 1700000001500)
  assert.equal(stats.atime.getTime(), 1700000000250)
  assert.ok(stats.birthtime instanceof Date && stats.ctime instanceof Date)

  // Each answer stands on its own, whatever is asked next.
  const folder = fs.statSync(dir)
  assert.ok(folder.isDirectory())
  assert.equal(stats.size, 5)
  assert.equal(stats.mtimeMs, 1700000001500)
  assert.notEqual(folder.ino, stats.ino)

  assert.ok(fs.lstatSync(link).isSymbolicLink())
  assert.equal(fs.statSync(link).ino, stats.ino)

  const big = fs.statSync(file, { bigint: true })
  assert.equal(big.size, 5n)
  assert.equal(big.mtimeNs, 1700000001500000000n)
  assert.equal(big.mtimeMs, 1700000001500n)
  assert.equal(big.ino, BigInt(stats.ino))
  assert.ok(big.isFile())

  const missing = path.join(dir, 'missing')
  const below = path.join(file, 'below')
  assert.equal(fs.statSync(missing, { throwIfNoEntry: false }), undefined)
  assert.equal(fs.lstatSync(missing, { throwIfNoEntry: false }), undefined)
  assert.throws(() => fs.statSync(missing), { code: 'ENOENT', syscall: 'stat', path: missing })
  assert.throws(() => fs.lstatSync(missing), { code: 'ENOENT', syscall: 'lstat', path: missing })
  assert.throws(() => fs.statSync(below), { code: 'ENOTDIR', syscall: 'stat' })
  assert.equal((await fs.promises.stat(file)).size, 5)
}
finally {
  fs.rmSync(dir, { recursive: true, force: true })
}

const abc = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
assert.equal(Bun.CryptoHasher.hash('sha256', 'abc', 'hex'), abc)
assert.equal(new Bun.CryptoHasher('sha256').update('a').update('bc').digest('hex'), abc)

// Bytes count as they were when added, not as they are at the digest.
const bytes = new TextEncoder().encode('abc')
const hasher = new Bun.CryptoHasher('sha256').update(bytes)
bytes.fill(0)
assert.equal(hasher.digest('hex'), abc)

const first = new Bun.CryptoHasher('sha256').update('ab')
const second = first.copy()
assert.equal(first.update('c').digest('hex'), abc)
assert.equal(second.update('c').digest('hex'), abc)

// createHash is still a stream.
const stream = crypto.createHash('sha256')
assert.equal(typeof stream.pipe, 'function')
const digest = await new Promise((resolve, reject) => {
  stream.on('data', resolve).on('error', reject)
  stream.end('abc')
})
assert.equal(digest.toString('hex'), abc)
console.log('OK file status and hashes')
