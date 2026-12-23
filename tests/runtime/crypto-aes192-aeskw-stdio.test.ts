import { describe, expect, test } from 'bun:test'

describe('WebCrypto AES-192-GCM, empty-plaintext AES-GCM, RFC 3394 AES-KW, and stdio EventEmitter', () => {
  test('AES-GCM encrypts and decrypts empty plaintext cleanly', async () => {
    const key = await crypto.subtle.importKey('raw', new Uint8Array(32), { name: 'AES-GCM' }, false, ['encrypt', 'decrypt'])
    const iv = new Uint8Array(12)
    const ct = await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, new Uint8Array(0))
    expect(ct.byteLength).toBe(16)
    const pt = await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, key, ct)
    expect(pt.byteLength).toBe(0)
  })

  test('AES-192-GCM encrypt/decrypt roundtrips with AAD and rejects tampering', async () => {
    const rawKey = new Uint8Array(24)
    for (let i = 0; i < 24; i++) rawKey[i] = i + 1
    const key = await crypto.subtle.importKey('raw', rawKey, { name: 'AES-GCM' }, true, ['encrypt', 'decrypt'])
    const iv = new Uint8Array(12)
    iv[11] = 7
    const aad = new TextEncoder().encode('tenant:42')
    const msg = new TextEncoder().encode('aes-192 payload')
    const ct = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: aad }, key, msg)
    const pt = await crypto.subtle.decrypt({ name: 'AES-GCM', iv, additionalData: aad }, key, ct)
    expect(new TextDecoder().decode(pt)).toBe('aes-192 payload')

    const tampered = new Uint8Array(ct)
    tampered[0] ^= 0xff
    await expect(crypto.subtle.decrypt({ name: 'AES-GCM', iv, additionalData: aad }, key, tampered)).rejects.toThrow()
  })

  test('RFC 3394 AES-256-KW wrapKey/unwrapKey matches RFC vector and detects tampering', async () => {
    const kekBytes = new Uint8Array(32)
    for (let i = 0; i < 32; i++) kekBytes[i] = i
    const dekBytes = new Uint8Array([
      0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff,
      0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    ])
    const expectedHex = '28c9f404c4b810f4cbccb35cfb87f8263f5786e2d80ed326cbc7f0e71a99f43bfb988b9b7a02dd21'

    const kek = await crypto.subtle.importKey('raw', kekBytes, { name: 'AES-KW' }, false, ['wrapKey', 'unwrapKey'])
    const dek = await crypto.subtle.importKey('raw', dekBytes, { name: 'AES-GCM' }, true, ['encrypt', 'decrypt'])
    const wrapped = await crypto.subtle.wrapKey('raw', dek, kek, { name: 'AES-KW' })
    expect(Buffer.from(wrapped).toString('hex')).toBe(expectedHex)

    const unwrapped = await crypto.subtle.unwrapKey('raw', wrapped, kek, { name: 'AES-KW' }, { name: 'AES-GCM' }, true, ['encrypt', 'decrypt'])
    const rawOut = await crypto.subtle.exportKey('raw', unwrapped)
    expect(Buffer.from(rawOut).toString('hex')).toBe(Buffer.from(dekBytes).toString('hex'))

    const bad = new Uint8Array(wrapped)
    bad[0] ^= 0x80
    await expect(
      crypto.subtle.unwrapKey('raw', bad, kek, { name: 'AES-KW' }, { name: 'AES-GCM' }, true, ['encrypt']),
    ).rejects.toThrow()
  })

  test('process.stdout and process.stderr support EventEmitter listeners', () => {
    expect(typeof process.stdout.on).toBe('function')
    expect(typeof process.stdout.off).toBe('function')
    expect(typeof process.stderr.on).toBe('function')
    let seen = 0
    const handler = () => { seen += 1 }
    process.stdout.on('resize', handler)
    process.stdout.emit('resize')
    process.stdout.off('resize', handler)
    expect(seen).toBe(1)
  })
})
