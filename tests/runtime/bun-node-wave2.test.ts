import { describe, expect, test } from 'bun:test';
import * as crypto from 'node:crypto';
import * as dns from 'node:dns';
import * as fs from 'node:fs';
import * as fsp from 'node:fs/promises';
import * as net from 'node:net';
import * as os from 'node:os';
import * as path from 'node:path';
import * as url from 'node:url';
import * as util from 'node:util';

describe('Wave 2 Bun and Node API parity (#1154)', () => {
  test('Bun.color parses and formats CSS colors', () => {
    expect(Bun.color('red', 'hex')).toBe('#ff0000');
    expect(Bun.color('red', 'HEX')).toBe('#FF0000');
    expect(Bun.color('#ff0088', 'rgb')).toBe('rgb(255, 0, 136)');
    expect(Bun.color([255, 0, 136], 'number')).toBe(0xff0088);
    expect(Bun.color('rgb(10, 20, 30)', '{rgba}')).toEqual({ r: 10, g: 20, b: 30, a: 1 });
    expect(Bun.color('hsl(0, 100%, 50%)', 'hex')).toBe('#ff0000');
    expect(Bun.color({ r: 1, g: 2, b: 3 }, '[rgb]')).toEqual([1, 2, 3]);
    expect(Bun.color('not-a-color', 'hex')).toBeNull();
  });

  test('Bun.deepMatch, Bun.randomUUIDv5, Bun.sha, sliceAnsi, wrapAnsi, and stream helpers', async () => {
    expect(Bun.deepMatch({ a: 1, nested: { x: 2 } }, { a: 1, b: 9, nested: { x: 2, y: 3 } })).toBe(true);
    expect(Bun.deepMatch({ a: 2 }, { a: 1, b: 2 })).toBe(false);
    expect(Bun.deepMatch({ a: 1, b: 2 }, { a: 1 })).toBe(false);

    expect(Bun.randomUUIDv5('example.com', 'dns')).toBe('cfbff0d1-9375-5685-968c-48ce8b15ae17');
    expect(Bun.randomUUIDv5('https://example.com', 'url')).toBe('4fd35a71-71ef-5a55-a9d9-aa75c889a6d0');

    expect(Bun.sha('abc', 'hex')).toBe('53048e2681941ef99b2e29b76b4c7dabe4c2d0c634fc6d46e0e2f13107e7af23');

    expect(Bun.sliceAnsi('\x1b[31mhello world\x1b[0m', 0, 5)).toBe('\x1b[31mhello\x1b[39m');
    const wrapped = Bun.wrapAnsi('\x1b[31mhello world foo\x1b[0m', 10);
    expect(wrapped.split('\n').length).toBe(2);
    expect(wrapped).toContain('hello');
    expect(wrapped).toContain('world foo');

    const stream = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('stream-blob-bytes'));
        controller.close();
      },
    });
    const blob = await Bun.readableStreamToBlob(stream);
    expect(blob instanceof Blob).toBe(true);
    expect(await blob.text()).toBe('stream-blob-bytes');
  });

  test('fs.openAsBlob, fs.mkdtempDisposableSync, and fs/promises fd helpers', async () => {
    const tmp = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'home-disp-'));
    const dir = tmp.path;
    expect(fs.existsSync(dir)).toBe(true);
    expect(await fsp.exists(dir)).toBe(true);

    const file = path.join(dir, 'blob.txt');
    fs.writeFileSync(file, 'blob-content');
    const blob = await fs.openAsBlob(file, { type: 'text/plain' });
    expect(blob instanceof Blob).toBe(true);
    expect(blob.type).toBe('text/plain;charset=utf-8');
    expect(await blob.text()).toBe('blob-content');

    const fd = fs.openSync(file, 'r+');
    try {
      const st = await fsp.fstat(fd);
      expect(st.size).toBe(12);
      await fsp.ftruncate(fd, 4);
      await fsp.fsync(fd);
      expect(fs.readFileSync(file, 'utf8')).toBe('blob');
    } finally {
      await fsp.close(fd);
    }

    tmp.remove();
    expect(fs.existsSync(dir)).toBe(false);
    expect(await fsp.exists(dir)).toBe(false);
  });

  test('net.SocketAddress, url.fileURLToPathBuffer, util helpers, queuing strategies, crypto, dns, and process.loadEnvFile', () => {
    const sa = new net.SocketAddress({ address: '127.0.0.1', port: 8080 });
    expect(sa.address).toBe('127.0.0.1');
    expect(sa.family).toBe('ipv4');
    expect(sa.port).toBe(8080);
    const parsed = net.SocketAddress.parse('127.0.0.1:9090');
    expect(parsed?.port).toBe(9090);
    expect(parsed?.address).toBe('127.0.0.1');

    const pathBuf = url.fileURLToPathBuffer('file:///tmp/example.txt');
    expect(Buffer.isBuffer(pathBuf)).toBe(true);
    expect(pathBuf.toString('utf8')).toBe('/tmp/example.txt');

    expect(util.convertProcessSignalToExitCode('SIGINT')).toBe(130);
    expect(util.convertProcessSignalToExitCode('SIGTERM')).toBe(143);
    expect(util.isArray([1])).toBe(true);
    expect(util.isDate(new Date())).toBe(true);
    expect(util.isRegExp(/a/)).toBe(true);
    expect(util.isPrimitive(42)).toBe(true);

    expect(self).toBe(globalThis);
    expect(new ByteLengthQueuingStrategy({ highWaterMark: 16 }).size(new Uint8Array(7))).toBe(7);
    expect(new CountQueuingStrategy({ highWaterMark: 4 }).size('anything')).toBe(1);

    const hmacKey = crypto.generateKeySync('hmac', { length: 128 });
    expect(hmacKey instanceof crypto.KeyObject).toBe(true);
    expect(hmacKey.symmetricKeySize).toBe(16);
    const aesKey = crypto.generateKeySync('aes', { length: 256 });
    expect(aesKey.symmetricKeySize).toBe(32);
    expect(crypto.getCiphers().includes('aes-256-gcm')).toBe(true);
    expect(crypto.getCurves().includes('prime256v1')).toBe(true);

    expect(dns.NOTFOUND).toBe('ENOTFOUND');
    expect(dns.ADDRCONFIG).toBe(1024);
    expect(dns.V4MAPPED).toBe(2048);
    expect(dns.ALL).toBe(256);

    const envDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-envfile-'));
    try {
      const envFile = path.join(envDir, '.env');
      fs.writeFileSync(envFile, 'HOME_LOAD_ENV_1154="loaded_val"\n');
      delete process.env.HOME_LOAD_ENV_1154;
      process.loadEnvFile(envFile);
      expect(process.env.HOME_LOAD_ENV_1154).toBe('loaded_val');
      delete process.env.HOME_LOAD_ENV_1154;
    } finally {
      fs.rmSync(envDir, { recursive: true, force: true });
    }
  });
});
