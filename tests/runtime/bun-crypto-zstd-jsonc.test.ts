import { describe, expect, test } from 'bun:test';
import * as crypto from 'node:crypto';
import * as zlib from 'node:zlib';

describe('Bun.JSONC, Bun hash classes, crypto KeyObject/getRandomValues, and zstd (#1154)', () => {
  test('Bun.JSONC.parse handles line comments, block comments, trailing commas, and strings', () => {
    const src = `{
      // single line comment
      "name": "home // not a comment",
      /* multi-line
         block comment */
      "url": "https://example.com/*also not a comment*/",
      "items": [1, 2, 3,],
      "nested": { "ok": true, },
    }`;
    const parsed = Bun.JSONC.parse(src) as Record<string, any>;
    expect(parsed.name).toBe('home // not a comment');
    expect(parsed.url).toBe('https://example.com/*also not a comment*/');
    expect(parsed.items).toEqual([1, 2, 3]);
    expect(parsed.nested.ok).toBe(true);
    expect(() => Bun.JSONC.parse('{ /* unterminated')).toThrow(SyntaxError);
  });

  test('Bun MD4/MD5/SHA1/SHA224/SHA256/SHA384/SHA512/SHA512_256 match standard vectors', () => {
    expect(Bun.MD4.hash('abc', 'hex')).toBe('a448017aaf21d8525fc10ae87aa6729d');
    expect(Bun.MD4.hash('', 'hex')).toBe('31d6cfe0d16ae931b73c59d7e0c089c0');
    expect(Bun.MD5.hash('abc', 'hex')).toBe('900150983cd24fb0d6963f7d28e17f72');
    expect(Bun.SHA1.hash('abc', 'hex')).toBe('a9993e364706816aba3e25717850c26c9cd0d89d');
    expect(Bun.SHA224.hash('abc', 'hex')).toBe('23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7');
    expect(Bun.SHA256.hash('abc', 'hex')).toBe('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    expect(Bun.SHA384.hash('abc', 'hex')).toBe('cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7');
    expect(Bun.SHA512.hash('abc', 'hex')).toBe('ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f');
    expect(Bun.SHA512_256.hash('abc', 'hex')).toBe('53048e2681941ef99b2e29b76b4c7dabe4c2d0c634fc6d46e0e2f13107e7af23');

    // Incremental update + digest + byteLength
    const h = new Bun.SHA256();
    expect(h.byteLength).toBe(32);
    expect(Bun.SHA256.byteLength).toBe(32);
    h.update('a').update('bc');
    expect(h.digest('hex')).toBe('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');

    const raw = Bun.SHA256.hash('abc');
    expect(raw instanceof Uint8Array).toBe(true);
    expect(raw.byteLength).toBe(32);
  });

  test('crypto.getRandomValues and crypto.KeyObject / createSecretKey work', () => {
    const bytes = new Uint8Array(32);
    const ret = crypto.getRandomValues(bytes);
    expect(ret).toBe(bytes);
    expect(bytes.some((b) => b !== 0)).toBe(true);

    const secret = crypto.createSecretKey(Buffer.from('0123456789abcdef'));
    expect(secret instanceof crypto.KeyObject).toBe(true);
    expect(secret.type).toBe('secret');
    expect(secret.symmetricKeySize).toBe(16);
    expect(secret.export().toString('utf8')).toBe('0123456789abcdef');
    const same = crypto.createSecretKey(Buffer.from('0123456789abcdef'));
    const diff = crypto.createSecretKey(Buffer.from('fedcba9876543210'));
    expect(secret.equals(same)).toBe(true);
    expect(secret.equals(diff)).toBe(false);
  });

  test('Bun.zstd* and node:zlib zstd* roundtrip sync and async', async () => {
    const text = 'Home Zstandard compression test payload! '.repeat(64);
    const compressed = Bun.zstdCompressSync(text);
    expect(compressed instanceof Uint8Array).toBe(true);
    expect(compressed.byteLength).toBeGreaterThan(0);
    // Zstd magic number: 0x28 0xB5 0x2F 0xFD
    expect(compressed[0]).toBe(0x28);
    expect(compressed[1]).toBe(0xb5);
    expect(compressed[2]).toBe(0x2f);
    expect(compressed[3]).toBe(0xfd);

    const decompressed = Bun.zstdDecompressSync(compressed);
    expect(Buffer.from(decompressed).toString('utf8')).toBe(text);

    const asyncComp = await Bun.zstdCompress(text, { level: 5 });
    const asyncDecomp = await Bun.zstdDecompress(asyncComp);
    expect(Buffer.from(asyncDecomp).toString('utf8')).toBe(text);

    const zComp = zlib.zstdCompressSync(Buffer.from(text));
    expect(Buffer.isBuffer(zComp)).toBe(true);
    expect(zlib.zstdDecompressSync(zComp).toString('utf8')).toBe(text);

    const zAsync = await new Promise<Buffer>((resolve, reject) => {
      zlib.zstdCompress(text, (err, buf) => (err ? reject(err) : resolve(buf)));
    });
    const zAsyncOut = await new Promise<Buffer>((resolve, reject) => {
      zlib.zstdDecompress(zAsync, (err, buf) => (err ? reject(err) : resolve(buf)));
    });
    expect(zAsyncOut.toString('utf8')).toBe(text);
  });
});
