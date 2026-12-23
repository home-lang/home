import { describe, expect, test } from 'bun:test'
import crypto from 'node:crypto'

describe('ECDSA, scrypt, createSign/createVerify, and Bun.CryptoHasher ArrayBuffer', () => {
  test('ECDSA P-256 and P-384 key generation, PEM/DER/JWK roundtrip, DER & IEEE-P1363 sign/verify', () => {
    for (const [inputCurve, expectedCurve, sigLen] of [
      ['P-256', 'prime256v1', 64],
      ['P-384', 'secp384r1', 96],
    ] as const) {
      const { publicKey, privateKey } = crypto.generateKeyPairSync('ec', { namedCurve: inputCurve })
      expect(publicKey.type).toBe('public')
      expect(privateKey.type).toBe('private')
      expect(publicKey.asymmetricKeyType).toBe('ec')
      expect(publicKey.asymmetricKeyDetails).toEqual({ namedCurve: expectedCurve })

      const pubPem = publicKey.export({ type: 'spki', format: 'pem' }) as string
      const privPem = privateKey.export({ type: 'pkcs8', format: 'pem' }) as string
      const sec1Pem = privateKey.export({ type: 'sec1', format: 'pem' }) as string
      expect(pubPem).toContain('BEGIN PUBLIC KEY')
      expect(privPem).toContain('BEGIN PRIVATE KEY')
      expect(sec1Pem).toContain('BEGIN EC PRIVATE KEY')

      const pubFromPem = crypto.createPublicKey(pubPem)
      const privFromPkcs8 = crypto.createPrivateKey(privPem)
      const privFromSec1 = crypto.createPrivateKey(sec1Pem)
      const pubDerived = crypto.createPublicKey(privFromPkcs8)

      expect(pubFromPem.asymmetricKeyDetails).toEqual({ namedCurve: expectedCurve })
      expect(pubDerived.export({ type: 'spki', format: 'pem' })).toBe(pubPem)

      const msg = Buffer.from('ecdsa-payload-verification')
      const derSig = crypto.sign('sha256', msg, privFromPkcs8)
      expect(derSig[0]).toBe(0x30)
      expect(crypto.verify('sha256', msg, pubFromPem, derSig)).toBe(true)
      expect(crypto.verify('sha256', Buffer.from('tampered'), pubFromPem, derSig)).toBe(false)

      const p1363Sig = crypto.sign('sha256', msg, { key: privFromSec1, dsaEncoding: 'ieee-p1363' })
      expect(p1363Sig.byteLength).toBe(sigLen)
      expect(crypto.verify('sha256', msg, { key: pubFromPem, dsaEncoding: 'ieee-p1363' }, p1363Sig)).toBe(true)

      const jwk = privateKey.export({ format: 'jwk' })
      const fromJwk = crypto.createPrivateKey({ format: 'jwk', key: jwk })
      const jwkSig = crypto.sign('sha256', msg, fromJwk)
      expect(crypto.verify('sha256', msg, pubFromPem, jwkSig)).toBe(true)
    }
  })

  test('crypto.createSign and crypto.createVerify work with RSA-SHA256, RSA-SHA1, and ECDSA SHA256', () => {
    const rsa = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 })
    const rsaSig256 = crypto.createSign('RSA-SHA256').update('header.').update('payload').sign(rsa.privateKey, 'base64')
    expect(crypto.createVerify('RSA-SHA256').update('header.payload').verify(rsa.publicKey, rsaSig256, 'base64')).toBe(true)
    expect(crypto.createVerify('RSA-SHA256').update('header.wrong').verify(rsa.publicKey, rsaSig256, 'base64')).toBe(false)

    const rsaSig1 = crypto.createSign('RSA-SHA1').update('cloudfront-policy').sign(rsa.privateKey, 'base64')
    expect(crypto.createVerify('RSA-SHA1').update('cloudfront-policy').verify(rsa.publicKey, rsaSig1, 'base64')).toBe(true)

    const ec = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' })
    const ecSig = crypto.createSign('sha256').update('tuf-metadata').sign(ec.privateKey, 'hex')
    expect(crypto.createVerify('sha256').update('tuf-metadata').verify(ec.publicKey, ecSig, 'hex')).toBe(true)
  })

  test('crypto.scryptSync and crypto.scrypt match RFC 7914 vector', async () => {
    const syncOut = crypto.scryptSync('password', 'salt', 16, { N: 1024, r: 8, p: 1 })
    expect(syncOut.toString('hex')).toBe('16dbc8906763c7f048977a68f9d305f7')

    const asyncOut = await new Promise<Buffer>((resolve, reject) => {
      crypto.scrypt('password', 'salt', 16, { cost: 1024, blockSize: 8, parallelization: 1 }, (err, derived) => {
        if (err) reject(err)
        else resolve(derived)
      })
    })
    expect(asyncOut.toString('hex')).toBe('16dbc8906763c7f048977a68f9d305f7')
  })

  test('Bun.CryptoHasher.update accepts ArrayBuffer directly', () => {
    const ab = new ArrayBuffer(4)
    const digest = new Bun.CryptoHasher('sha256').update(ab).digest('hex')
    expect(digest).toBe('df3f619804a92fdb4057192dc43dd748ea778adc52bc498ce80524c014b81119')
  })
})
