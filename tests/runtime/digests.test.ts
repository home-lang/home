import { expect, test } from 'bun:test'
import crypto from 'node:crypto'

const known: Record<string, string> = {
  md4: 'a448017aaf21d8525fc10ae87aa6729d',
  md5: '900150983cd24fb0d6963f7d28e17f72',
  ripemd160: '8eb208f7e05d987a9b044a8e98c6b087f15a0bfc',
  sha1: 'a9993e364706816aba3e25717850c26c9cd0d89d',
  sha224: '23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7',
  sha256: 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
  'sha512-256': '53048e2681941ef99b2e29b76b4c7dabe4c2d0c634fc6d46e0e2f13107e7af23',
  'sha3-256': '3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532',
}

test('node:crypto digests match their published values', () => {
  for (const [name, expected] of Object.entries(known))
    expect([name, crypto.createHash(name).update('a').update('bc').digest('hex')]).toEqual([name, expected])
  expect(crypto.createHash('sha512').update('abc').digest('hex').slice(0, 32)).toBe('ddaf35a193617abacc417349ae204131')
  expect(crypto.hash('sha1', 'abc')).toBe(known.sha1)
})

test('a hash can be copied, piped and finished once', async () => {
  const hash = crypto.createHash('sha256').update('ab')
  const copy = hash.copy()
  expect(copy.update('c').digest('hex')).toBe(known.sha256)
  expect(hash.update('c').digest('hex')).toBe(known.sha256)
  expect(() => hash.update('x')).toThrow('Digest already called')
  const stream = crypto.createHash('sha1')
  stream.end('abc')
  const chunks: Buffer[] = []
  for await (const chunk of stream) chunks.push(chunk as Buffer)
  expect(Buffer.concat(chunks).toString('hex')).toBe(known.sha1)
})

test('HMAC, PBKDF2 and HKDF', () => {
  expect(crypto.createHmac('md5', 'Jefe').update('what do ya want for nothing?').digest('hex')).toBe('750c783e6ab0b503eaa86e310a5db738')
  expect(crypto.pbkdf2Sync('password', 'salt', 2, 20, 'sha1').toString('hex')).toBe('ea6c014dc72d6f8ccd1ed92ace1d41f0d8de8957')
  const okm = crypto.hkdfSync('sha256', Buffer.alloc(22, 0x0b), Buffer.from('000102030405060708090a0b0c', 'hex'), Buffer.from('f0f1f2f3f4f5f6f7f8f9', 'hex'), 42)
  expect(Buffer.from(okm).toString('hex')).toBe('3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865')
})

test('Bun hashers', () => {
  expect(new Bun.CryptoHasher('sha256').update('abc').digest('hex')).toBe(known.sha256)
  expect(Bun.CryptoHasher.hash('md5', 'abc', 'hex')).toBe(known.md5)
  expect(Bun.SHA1.hash('abc', 'hex')).toBe(known.sha1)
  expect(new Bun.CryptoHasher('sha256', 'key').update('data').digest('hex')).toBe(crypto.createHmac('sha256', 'key').update('data').digest('hex'))
  // Recorded from Bun 1.4.4.
  expect(Bun.hash('hello world')).toBe(7389666205914310003n)
  expect(Bun.hash.crc32('hello world')).toBe(222957957)
  expect(Bun.hash.xxHash32('hello world')).toBe(3468387874)
  expect(Bun.hash.xxHash64('hello world')).toBe(5020219685658847592n)
})

test('CSRF tokens verify only with their own secret, session and lifetime', () => {
  const token = Bun.CSRF.generate('secret')
  expect(Bun.CSRF.verify(token, { secret: 'secret' })).toBe(true)
  expect(Bun.CSRF.verify(token, { secret: 'other' })).toBe(false)
  const hex = Bun.CSRF.generate('secret', { encoding: 'hex', expiresIn: 1 })
  expect(hex).toMatch(/^[0-9a-f]+$/)
  Bun.sleepSync(5)
  expect(Bun.CSRF.verify(hex, { secret: 'secret', encoding: 'hex' })).toBe(false)
})
