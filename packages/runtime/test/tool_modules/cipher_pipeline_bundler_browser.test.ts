import { describe, expect, test } from 'bun:test';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { mkdtemp, open, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';

describe('streaming Cipher / Decipher + autoClose:false WriteStream in pipeline()', () => {
  test('encrypts and decrypts an authenticated AES-256-GCM envelope via pipeline()', async () => {
    const dir = await mkdtemp(path.join(os.tmpdir(), 'home-cipher-pipe-'));
    try {
      const src = path.join(dir, 'plain.bin');
      const enc = path.join(dir, 'enc.bin');
      const dec = path.join(dir, 'dec.bin');
      const original = crypto.randomBytes(64 * 1024 + 137);
      fs.writeFileSync(src, original);

      const magic = Buffer.from('TSCB1');
      const key = crypto.createHash('sha256').update('a-32-byte-secret-passphrase-for-wave11').digest();
      const iv = crypto.randomBytes(12);

      const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
      const outHandle = await open(enc, 'wx', 0o600);
      try {
        await outHandle.write(Buffer.concat([magic, iv, Buffer.alloc(16)]));
        await pipeline(
          fs.createReadStream(src),
          cipher,
          fs.createWriteStream(enc, { fd: outHandle.fd, autoClose: false, start: 33 }),
        );
        await outHandle.write(cipher.getAuthTag(), 0, 16, 17);
      } finally {
        await outHandle.close();
      }

      const hdr = Buffer.alloc(33);
      const inHandle = await open(enc, 'r');
      try {
        await inHandle.read(hdr, 0, 33, 0);
      } finally {
        await inHandle.close();
      }
      expect(hdr.subarray(0, 5).equals(magic)).toBe(true);

      const decipher = crypto.createDecipheriv('aes-256-gcm', key, hdr.subarray(5, 17));
      decipher.setAuthTag(hdr.subarray(17, 33));
      await pipeline(
        fs.createReadStream(enc, { start: 33 }),
        decipher,
        fs.createWriteStream(dec),
      );
      expect(fs.readFileSync(dec).equals(original)).toBe(true);

      // Tampering with ciphertext must reject the decrypt pipeline
      const tampered = Buffer.from(fs.readFileSync(enc));
      tampered[40] ^= 0xff;
      const badEnc = path.join(dir, 'bad.bin');
      const badDec = path.join(dir, 'bad.out');
      fs.writeFileSync(badEnc, tampered);
      const badDecipher = crypto.createDecipheriv('aes-256-gcm', key, hdr.subarray(5, 17));
      badDecipher.setAuthTag(hdr.subarray(17, 33));
      await expect(
        pipeline(fs.createReadStream(badEnc, { start: 33 }), badDecipher, fs.createWriteStream(badDec)),
      ).rejects.toThrow();
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});

describe('Bun.build browser target built-in module stubs', () => {
  test('bundles modules importing node:fs under default browser target without failing', async () => {
    const dir = await mkdtemp(path.join(os.tmpdir(), 'home-browser-builtin-'));
    try {
      const entry = path.join(dir, 'index.ts');
      const outBrowser = path.join(dir, 'dist-browser');
      const outBun = path.join(dir, 'dist-bun');
      fs.writeFileSync(
        entry,
        `import * as fs from 'node:fs';\nimport path from 'node:path';\nexport const hasFs = typeof fs === 'object' && fs !== null;\nexport const hasPath = typeof path === 'object' && path !== null;\n`,
      );

      const browserRes = await Bun.build({ entrypoints: [entry], outdir: outBrowser });
      expect(browserRes.success).toBe(true);
      const browserOut = fs.readFileSync(path.join(outBrowser, 'index.js'), 'utf8');
      expect(browserOut).not.toContain('from "node:fs"');

      const bunRes = await Bun.build({ entrypoints: [entry], outdir: outBun, target: 'bun' });
      expect(bunRes.success).toBe(true);
      const bunOut = fs.readFileSync(path.join(outBun, 'index.js'), 'utf8');
      expect(bunOut).toContain('node:fs');
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});
