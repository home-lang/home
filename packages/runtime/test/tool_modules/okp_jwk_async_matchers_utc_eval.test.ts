import { describe, expect, test } from 'bun:test';
import crypto from 'node:crypto';
import path from 'node:path';

expect.extend({
  async toEventuallyEqual(received: () => Promise<unknown> | unknown, expected: unknown) {
    await Promise.resolve();
    const value = typeof received === 'function' ? await received() : received;
    const pass = Object.is(value, expected);
    return {
      pass,
      message: () =>
        this.isNot
          ? `Expected ${String(value)} not to eventually equal ${String(expected)}`
          : `Expected ${String(value)} to eventually equal ${String(expected)}`,
    };
  },
  toBeWithinRange(received: number, floor: number, ceiling: number) {
    const pass = received >= floor && received <= ceiling;
    return {
      pass,
      message: () =>
        this.isNot
          ? `Expected ${received} not to be within [${floor}, ${ceiling}]`
          : `Expected ${received} to be within [${floor}, ${ceiling}]`,
    };
  },
});

describe('OKP JWK export/import for Ed25519 and X25519', () => {
  test('Ed25519 private/public JWK roundtrip and derivation', () => {
    const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
    const pubJwk = publicKey.export({ format: 'jwk' }) as Record<string, string>;
    const privJwk = privateKey.export({ format: 'jwk' }) as Record<string, string>;

    expect(pubJwk.kty).toBe('OKP');
    expect(pubJwk.crv).toBe('Ed25519');
    expect(typeof pubJwk.x).toBe('string');
    expect(pubJwk.d).toBeUndefined();

    expect(privJwk.kty).toBe('OKP');
    expect(privJwk.crv).toBe('Ed25519');
    expect(privJwk.x).toBe(pubJwk.x);
    expect(typeof privJwk.d).toBe('string');

    const importedPriv = crypto.createPrivateKey({ key: privJwk, format: 'jwk' });
    const importedPub = crypto.createPublicKey({ key: pubJwk, format: 'jwk' });
    const derivedFromPrivObj = crypto.createPublicKey(importedPriv);
    const derivedFromPrivJwk = crypto.createPublicKey({ key: privJwk, format: 'jwk' });

    expect((importedPriv.export({ format: 'jwk' }) as Record<string, string>).d).toBe(privJwk.d);
    expect((importedPub.export({ format: 'jwk' }) as Record<string, string>).x).toBe(pubJwk.x);
    expect((derivedFromPrivObj.export({ format: 'jwk' }) as Record<string, string>).x).toBe(pubJwk.x);
    expect((derivedFromPrivJwk.export({ format: 'jwk' }) as Record<string, string>).x).toBe(pubJwk.x);

    const payload = Buffer.from('wave10-ed25519-jwk-payload');
    const sig = crypto.sign(null, payload, importedPriv);
    expect(crypto.verify(null, payload, importedPub, sig)).toBe(true);
    expect(crypto.verify(null, payload, derivedFromPrivObj, sig)).toBe(true);
  });

  test('X25519 private/public JWK roundtrip and diffieHellman', () => {
    const alice = crypto.generateKeyPairSync('x25519');
    const bob = crypto.generateKeyPairSync('x25519');

    const alicePrivJwk = alice.privateKey.export({ format: 'jwk' }) as Record<string, string>;
    const alicePubJwk = alice.publicKey.export({ format: 'jwk' }) as Record<string, string>;
    expect(alicePrivJwk.kty).toBe('OKP');
    expect(alicePrivJwk.crv).toBe('X25519');
    expect(alicePrivJwk.x).toBe(alicePubJwk.x);
    expect(typeof alicePrivJwk.d).toBe('string');
    expect(alicePubJwk.d).toBeUndefined();

    const importedAlicePriv = crypto.createPrivateKey({ key: alicePrivJwk, format: 'jwk' });
    const importedAlicePub = crypto.createPublicKey({ key: alicePubJwk, format: 'jwk' });
    const s1 = crypto.diffieHellman({ privateKey: importedAlicePriv, publicKey: bob.publicKey });
    const s2 = crypto.diffieHellman({ privateKey: bob.privateKey, publicKey: importedAlicePub });
    expect(s1.byteLength).toBe(32);
    expect(s1.equals(s2)).toBe(true);
  });
});

describe('expect.extend async and sync custom matchers', () => {
  test('awaits Promise-returning custom matchers and honors .not', async () => {
    await (expect(() => Promise.resolve(42)) as any).toEventuallyEqual(42);
    await (expect(() => Promise.resolve(42)) as any).not.toEventuallyEqual(99);
    await expect((expect(() => Promise.resolve(1)) as any).toEventuallyEqual(2)).rejects.toThrow(
      'Expected 1 to eventually equal 2',
    );
    await expect((expect(() => Promise.resolve(2)) as any).not.toEventuallyEqual(2)).rejects.toThrow(
      'Expected 2 not to eventually equal 2',
    );
  });

  test('preserves synchronous custom matchers', () => {
    (expect(5) as any).toBeWithinRange(1, 10);
    (expect(20) as any).not.toBeWithinRange(1, 10);
    expect(() => (expect(20) as any).toBeWithinRange(1, 10)).toThrow(
      'Expected 20 to be within [1, 10]',
    );
  });
});

describe('home test default timezone', () => {
  test('defaults to UTC when TZ is unset', () => {
    if (!process.env.TZ) {
      const d = new Date('2024-01-02T03:04:05.123Z');
      expect(d.getTimezoneOffset() === 0).toBe(true);
      expect(d.getHours()).toBe(3);
      expect(Intl.DateTimeFormat().resolvedOptions().timeZone).toBe('UTC');
    }
  });
});

describe('home eval ESM and top-level await', () => {
  test('supports static imports and top-level await in `home eval`', () => {
    const snippet = `
      import p from 'node:path';
      const val = await Promise.resolve(42);
      console.log(JSON.stringify({ base: p.basename('/a/b/c.ts'), val, describeType: typeof (globalThis as any).describe }));
    `;
    const res = Bun.spawnSync([process.execPath, 'eval', snippet], { stdout: 'pipe', stderr: 'pipe' });
    expect(res.exitCode).toBe(0);
    expect(JSON.parse(res.stdout.toString().trim())).toEqual({
      base: path.basename('/a/b/c.ts'),
      val: 42,
      describeType: 'undefined',
    });
  });
});
