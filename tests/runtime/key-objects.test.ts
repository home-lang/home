import { expect, test } from 'bun:test'
import crypto from 'node:crypto'
import { types } from 'node:util'

test('secret keys', () => {
  const key = crypto.createSecretKey('abcdef', 'hex')
  expect(key).toBeInstanceOf(crypto.KeyObject)
  expect(types.isKeyObject(key)).toBe(true)
  expect([key.type, key.symmetricKeySize, Object.keys(key)]).toEqual(['secret', 3, []])
  expect(key.export().toString('hex')).toBe('abcdef')
  expect(key.export({ format: 'jwk' })).toEqual({ kty: 'oct', k: 'q83v' })
  expect(key.equals(crypto.createSecretKey(Buffer.from('abcdef', 'hex')))).toBe(true)
  expect(key.equals(crypto.createSecretKey(Buffer.from('00', 'hex')))).toBe(false)
  expect(crypto.createHmac('sha1', key).update('a').digest('hex')).toBe('76b8baee82eaff2d5e4670dca6a782c55dd50b5f')
  const cipher = crypto.createCipheriv('aes-128-cbc', crypto.createSecretKey(Buffer.alloc(16)), Buffer.alloc(16))
  expect(cipher.update('a', 'utf8', 'hex') + cipher.final('hex')).toBe('8e4a3d4beb92d54c7e95f67d41daed59')
})

test('generated secret keys', async () => {
  expect(crypto.generateKeySync('hmac', { length: 65 }).symmetricKeySize).toBe(8)
  const key = await new Promise<crypto.KeyObject>((resolve, reject) => {
    crypto.generateKey('aes', { length: 256 }, (error, made) => (error ? reject(error) : resolve(made)))
  })
  expect(key.symmetricKeySize).toBe(32)
  expect(() => crypto.generateKeySync('aes', { length: 100 })).toThrow('must be one of: 128, 192, 256')
})

for (const [kind, options] of [['ec', { namedCurve: 'P-256' }], ['ed25519', {}], ['x25519', {}], ['rsa', { modulusLength: 2048 }]] as const) {
  test(`${kind} key pairs are KeyObjects`, () => {
    const { publicKey, privateKey } = crypto.generateKeyPairSync(kind as 'ec', options as { namedCurve: string })
    expect(publicKey).toBeInstanceOf(crypto.KeyObject)
    expect([publicKey.type, privateKey.type, privateKey.asymmetricKeyType]).toEqual(['public', 'private', kind])
    expect(Object.keys(privateKey)).toEqual([])
    expect(publicKey.equals(crypto.createPublicKey(privateKey))).toBe(true)
    expect(publicKey.equals(privateKey)).toBe(false)
    const pem = privateKey.export({ format: 'pem', type: 'pkcs8' })
    expect(crypto.createPrivateKey(pem).equals(privateKey)).toBe(true)
    expect(() => privateKey.export(undefined as never)).toThrow('The "options" argument must be of type object')
  })
}

test('keys convert to and from CryptoKey', async () => {
  const imported = await crypto.subtle.importKey('raw', Buffer.from('abcd', 'hex'), { name: 'HMAC', hash: 'SHA-256' }, true, ['sign'])
  expect(crypto.KeyObject.from(imported).export().toString('hex')).toBe('abcd')
  const { publicKey, privateKey } = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify'])
  expect(publicKey).toBeInstanceOf(CryptoKey)
  const key = crypto.KeyObject.from(privateKey)
  expect([key.type, key.asymmetricKeyType]).toEqual(['private', 'ec'])
  const signature = crypto.sign('sha256', Buffer.from('message'), { key, dsaEncoding: 'ieee-p1363' })
  expect(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, publicKey, signature, Buffer.from('message'))).toBe(true)
  const secret = crypto.createSecretKey(Buffer.alloc(3)).toCryptoKey({ name: 'HMAC', hash: 'SHA-256' }, true, ['sign'])
  expect([secret.type, secret.algorithm]).toEqual(['secret', { name: 'HMAC', hash: { name: 'SHA-256' }, length: 24 }])
})

test('random helpers', async () => {
  const filled = await new Promise<Uint8Array>((resolve, reject) => {
    crypto.randomFill(new Uint8Array(4), 2, 1, (error, buffer) => (error ? reject(error) : resolve(buffer)))
  })
  expect([filled[0], filled[1], filled[3]]).toEqual([0, 0, 0])
  expect(await new Promise(resolve => { crypto.randomInt(3, (_, value) => resolve(value >= 0 && value < 3)) })).toBe(true)
  expect(() => crypto.randomInt(5, 3)).toThrow('It must be greater than the value of "min" (5). Received 3')
  expect(() => crypto.randomBytes(-1)).toThrow('The value of "size" is out of range')
  expect(crypto.getRandomValues(new Uint16Array(9))).toHaveLength(9)
  expect(() => crypto.getRandomValues(new Float32Array(2) as never)).toThrow('integer-type TypedArray')
  expect(globalThis.crypto).toBeInstanceOf(Crypto)
  expect(() => new Crypto()).toThrow('Illegal constructor')
  expect(crypto.timingSafeEqual(new ArrayBuffer(2) as never, new Uint8Array(2))).toBe(true)
})

test('getCipherInfo', () => {
  expect(crypto.getCipherInfo('aes-256-gcm')).toEqual({ mode: 'gcm', name: 'id-aes256-gcm', nid: 901, blockSize: 1, ivLength: 12, keyLength: 32 })
  expect(crypto.getCipherInfo('AES-256-CBC')!.keyLength).toBe(32)
  expect(crypto.getCipherInfo('aes-256-ctr', { keyLength: 3 })).toBeUndefined()
  expect(crypto.getCipherInfo('nope')).toBeUndefined()
})
