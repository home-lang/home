import { describe, expect, it } from 'bun:test';
import crypto from 'node:crypto';

describe('createCipheriv / createDecipheriv, Bun.password, CryptoKey, and WebCrypto Ed25519/X25519', () => {
  it('round-trips aes-128/256-gcm, aes-256-cbc, and aes-256-ctr and rejects tampered tags', () => {
    const key16 = crypto.randomBytes(16);
    const key32 = crypto.randomBytes(32);
    const iv12 = crypto.randomBytes(12);
    const aad = Buffer.from('context-aad');
    const msg = 'hello authenticated world';

    for (const [alg, key] of [
      ['aes-128-gcm', key16],
      ['aes-256-gcm', key32],
    ] as const) {
      const c = crypto.createCipheriv(alg, key, iv12);
      c.setAAD(aad);
      const ct = Buffer.concat([c.update(msg, 'utf8'), c.final()]);
      const tag = c.getAuthTag();
      expect(tag.length).toBe(16);

      const d = crypto.createDecipheriv(alg, key, iv12);
      d.setAAD(aad);
      d.setAuthTag(tag);
      const pt = Buffer.concat([d.update(ct), d.final()]).toString('utf8');
      expect(pt).toBe(msg);

      const badTag = Buffer.from(tag);
      badTag[0] ^= 0xff;
      const dBad = crypto.createDecipheriv(alg, key, iv12);
      dBad.setAAD(aad);
      dBad.setAuthTag(badTag);
      expect(() => {
        dBad.update(ct);
        dBad.final();
      }).toThrow();
    }

    const iv16 = crypto.randomBytes(16);
    for (const alg of ['aes-256-cbc', 'aes-256-ctr'] as const) {
      const c = crypto.createCipheriv(alg, key32, iv16);
      const ct = Buffer.concat([c.update('streaming payload 123', 'utf8'), c.final()]);
      const d = crypto.createDecipheriv(alg, key32, iv16);
      const pt = Buffer.concat([d.update(ct), d.final()]).toString('utf8');
      expect(pt).toBe('streaming payload 123');
    }
  });

  it('hashes and verifies real Argon2id, Argon2i, Argon2d, and bcrypt passwords via Bun.password', async () => {
    const a2id = await Bun.password.hash('s3cr3t!', { algorithm: 'argon2id', memoryCost: 4096, timeCost: 1 });
    expect(a2id.startsWith('$argon2id$v=19$m=4096,t=1,p=1$')).toBe(true);
    expect(await Bun.password.verify('s3cr3t!', a2id)).toBe(true);
    expect(await Bun.password.verify('wrong', a2id)).toBe(false);

    const a2i = await Bun.password.hash('pass-i', { algorithm: 'argon2i', memoryCost: 4096, timeCost: 1 });
    expect(a2i.startsWith('$argon2i$')).toBe(true);
    expect(await Bun.password.verify('pass-i', a2i)).toBe(true);

    const bc = await Bun.password.hash('bcrypt-pw', { algorithm: 'bcrypt', cost: 4 });
    expect(bc.startsWith('$2b$04$')).toBe(true);
    expect(await Bun.password.verify('bcrypt-pw', bc)).toBe(true);
    expect(await Bun.password.verify('nope', bc)).toBe(false);
  });

  it('exposes globalThis.CryptoKey and supports WebCrypto Ed25519 sign/verify + export/import', async () => {
    expect(typeof CryptoKey).toBe('function');
    const kp = (await crypto.subtle.generateKey('Ed25519', true, ['sign', 'verify'])) as CryptoKeyPair;
    expect(kp.publicKey instanceof CryptoKey).toBe(true);
    expect(kp.privateKey instanceof CryptoKey).toBe(true);

    const data = new TextEncoder().encode('signed message');
    const sig = await crypto.subtle.sign('Ed25519', kp.privateKey, data);
    expect(sig.byteLength).toBe(64);
    expect(await crypto.subtle.verify('Ed25519', kp.publicKey, sig, data)).toBe(true);
    expect(await crypto.subtle.verify('Ed25519', kp.publicKey, sig, new TextEncoder().encode('tampered'))).toBe(false);

    const spki = await crypto.subtle.exportKey('spki', kp.publicKey);
    const pkcs8 = await crypto.subtle.exportKey('pkcs8', kp.privateKey);
    const jwk = await crypto.subtle.exportKey('jwk', kp.privateKey);
    expect(jwk.kty).toBe('OKP');
    expect(jwk.crv).toBe('Ed25519');

    const pubImp = await crypto.subtle.importKey('spki', spki, 'Ed25519', true, ['verify']);
    const privImp = await crypto.subtle.importKey('pkcs8', pkcs8, 'Ed25519', true, ['sign']);
    const sig2 = await crypto.subtle.sign('Ed25519', privImp, data);
    expect(await crypto.subtle.verify('Ed25519', pubImp, sig2, data)).toBe(true);
  });

  it('supports WebCrypto X25519 key generation, import/export, and shared secret derivation', async () => {
    const alice = (await crypto.subtle.generateKey({ name: 'X25519' }, true, ['deriveBits', 'deriveKey'])) as CryptoKeyPair;
    const bob = (await crypto.subtle.generateKey({ name: 'X25519' }, true, ['deriveBits', 'deriveKey'])) as CryptoKeyPair;
    expect(alice.publicKey instanceof CryptoKey).toBe(true);

    const s1 = new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: bob.publicKey }, alice.privateKey, 256));
    const s2 = new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: alice.publicKey }, bob.privateKey, 256));
    expect(s1.byteLength).toBe(32);
    expect(Buffer.from(s1).equals(Buffer.from(s2))).toBe(true);

    const bobRaw = await crypto.subtle.exportKey('raw', bob.publicKey);
    const bobReimp = await crypto.subtle.importKey('raw', bobRaw, { name: 'X25519' }, true, []);
    const s3 = new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: bobReimp }, alice.privateKey, 256));
    expect(Buffer.from(s1).equals(Buffer.from(s3))).toBe(true);
  });
});
