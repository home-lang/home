import assert from 'node:assert';
import strictAssert from 'node:assert/strict';
import { AsyncLocalStorage } from 'node:async_hooks';
import { Buffer } from 'node:buffer';
import crypto from 'node:crypto';
import diagnosticsChannel from 'node:diagnostics_channel';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import Module, { builtinModules, createRequire, isBuiltin } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import querystring from 'node:querystring';
import { StringDecoder } from 'node:string_decoder';
import url from 'node:url';
import util from 'node:util';
import zlib from 'node:zlib';
import { describe, expect, test } from 'bun:test';

describe('Node.js compatibility: node:assert & node:assert/strict', () => {
  test('ok, strictEqual, notStrictEqual, deepStrictEqual, notDeepStrictEqual', () => {
    assert.ok(true);
    assert.strictEqual(1, 1);
    assert.notStrictEqual(1, '1');
    assert.deepStrictEqual({ a: [1, 2], b: new Set([3, 4]), c: new Map([['k', 'v']]) }, { a: [1, 2], b: new Set([3, 4]), c: new Map([['k', 'v']]) });
    assert.notDeepStrictEqual({ a: 1 }, { a: '1' });
    assert.deepStrictEqual(NaN, NaN);
    assert.notDeepStrictEqual(0, -0);
    assert.deepStrictEqual(new Date(1700000000000), new Date(1700000000000));
    assert.deepStrictEqual(/abc/gi, /abc/gi);
    assert.deepStrictEqual(new Uint8Array([1, 2, 3]), new Uint8Array([1, 2, 3]));
    assert.notDeepStrictEqual(new Uint8Array([1, 2]), new Int8Array([1, 2]));
  });

  test('throws, doesNotThrow, rejects, doesNotReject, match, doesNotMatch', async () => {
    assert.throws(() => { throw new TypeError('bad type'); }, TypeError);
    assert.throws(() => { throw new Error('boom 42'); }, /boom \d+/);
    assert.throws(() => {
      const err: Error & { code?: string } = new Error('enoent');
      err.code = 'ENOENT';
      throw err;
    }, { code: 'ENOENT' });
    assert.doesNotThrow(() => 1 + 1);
    await assert.rejects(async () => { throw new RangeError('out of range'); }, RangeError);
    await assert.doesNotReject(async () => 'ok');
    assert.match('hello home-lang', /home-lang/);
    assert.doesNotMatch('hello', /world/);
    assert.ifError(null);
    assert.ifError(undefined);
    assert.throws(() => assert.ifError(new Error('fail')), /fail/);
  });

  test('strict assert treats equal as strictEqual', () => {
    strictAssert.equal(42, 42);
    strictAssert.throws(() => strictAssert.equal(42 as unknown as string, '42'));
    strictAssert.throws(() => strictAssert.deepEqual({ a: 1 }, { a: '1' }));
  });
});

describe('Node.js compatibility: node:crypto', () => {
  test('createHash supports md5, sha1, sha256, sha384, sha512', () => {
    expect(crypto.createHash('md5').update('hello').digest('hex')).toBe('5d41402abc4b2a76b9719d911017c592');
    expect(crypto.createHash('sha1').update('hello').digest('hex')).toBe('aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d');
    expect(crypto.createHash('sha256').update('hello').digest('hex')).toBe('2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824');
    expect(crypto.createHash('sha384').update('hello').digest('hex')).toBe('59e1748777448c69de6b800d7a33bbfb9ff1b463e44354c3553bcdb9c666fa90125a3c79f90397bdf5f6a13de828684f');
    expect(crypto.createHash('sha512').update('hello').digest('hex')).toBe('9b71d224bd62f3785d96d46ad3ea3d73319bfbc2890caadae2dff72519673ca72323c3d99ba5c11d7c7acc6e14b8c5da0c4663475c2e5c3adef46f73bcdec043');
    // Multi-chunk update + base64 digest
    const h = crypto.createHash('sha256');
    h.update('hel');
    h.update('lo');
    expect(h.digest('base64')).toBe('LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=');
  });

  test('createHmac supports sha256 and sha512', () => {
    const mac256 = crypto.createHmac('sha256', 'key').update('The quick brown fox jumps over the lazy dog').digest('hex');
    expect(mac256).toBe('f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8');
    const mac512 = crypto.createHmac('sha512', 'key').update('The quick brown fox jumps over the lazy dog').digest('hex');
    expect(mac512).toBe('b42af09057bac1e2d41708e48a902e09b5ff7f12ab428a4fe86653c73dd248fb82f948a549f7b791a5b41915ee4d1ec3935357e4e2317250d0372afa2ebeeb3a');
  });

  test('pbkdf2Sync, hkdfSync, timingSafeEqual, randomUUID, randomBytes, randomInt', () => {
    const derived = crypto.pbkdf2Sync('password', 'salt', 1, 20, 'sha1');
    expect(Buffer.from(derived).toString('hex')).toBe('0c60c80f961f0e71f3a9b524af6012062fe037a6');
    const derived256 = crypto.pbkdf2Sync('password', 'salt', 1, 32, 'sha256');
    expect(Buffer.from(derived256).toString('hex')).toBe('120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b');
    const okm = crypto.hkdfSync('sha256', 'key', 'salt', 'info', 32);
    expect(okm.byteLength).toBe(32);

    const a = Buffer.from('secret-token-1234');
    const b = Buffer.from('secret-token-1234');
    const c = Buffer.from('secret-token-9999');
    expect(crypto.timingSafeEqual(a, b)).toBe(true);
    expect(crypto.timingSafeEqual(a, c)).toBe(false);
    expect(() => crypto.timingSafeEqual(Buffer.from('a'), Buffer.from('ab'))).toThrow();

    const uuid = crypto.randomUUID();
    expect(uuid).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    const rand = crypto.randomBytes(16);
    expect(rand.length).toBe(16);
    const n = crypto.randomInt(10, 20);
    expect(n).toBeGreaterThanOrEqual(10);
    expect(n).toBeLessThan(20);
    expect(crypto.getHashes()).toContain('sha256');
  });
});

describe('Node.js compatibility: node:buffer & node:string_decoder', () => {
  test('Buffer encodings, slice, concat, compare, swap, read/write integers', () => {
    const buf = Buffer.from('Hello, Home! 🌍', 'utf8');
    expect(buf.toString('utf8')).toBe('Hello, Home! 🌍');
    const b64 = buf.toString('base64');
    expect(Buffer.from(b64, 'base64').toString('utf8')).toBe('Hello, Home! 🌍');
    const hex = buf.toString('hex');
    expect(Buffer.from(hex, 'hex').equals(buf)).toBe(true);
    const joined = Buffer.concat([Buffer.from('foo'), Buffer.from('bar')]);
    expect(joined.toString()).toBe('foobar');
    expect(Buffer.compare(Buffer.from('abc'), Buffer.from('abd'))).toBe(-1);

    const num = Buffer.alloc(8);
    num.writeUInt32BE(0x12345678, 0);
    num.writeUInt32LE(0x9abcdef0, 4);
    expect(num.readUInt32BE(0)).toBe(0x12345678);
    expect(num.readUInt32LE(4)).toBe(0x9abcdef0);
  });

  test('StringDecoder handles split multi-byte UTF-8 sequences', () => {
    const decoder = new StringDecoder('utf8');
    const euro = Buffer.from([0xe2, 0x82, 0xac]);
    expect(decoder.write(euro.subarray(0, 1))).toBe('');
    expect(decoder.write(euro.subarray(1, 2))).toBe('');
    expect(decoder.write(euro.subarray(2, 3))).toBe('€');
    expect(decoder.end()).toBe('');
  });
});

describe('Node.js compatibility: node:path, node:url, node:querystring', () => {
  test('path posix operations and matchesGlob', () => {
    expect(path.join('/a', 'b', '..', 'c.ts')).toBe('/a/c.ts');
    expect(path.dirname('/a/b/c.ts')).toBe('/a/b');
    expect(path.basename('/a/b/c.ts', '.ts')).toBe('c');
    expect(path.extname('archive.tar.gz')).toBe('.gz');
    expect(path.parse('/home/user/dir/file.txt')).toEqual({
      root: '/',
      dir: '/home/user/dir',
      base: 'file.txt',
      ext: '.txt',
      name: 'file',
    });
    expect(path.matchesGlob('src/utils/a.ts', 'src/**/*.ts')).toBe(true);
    expect(path.matchesGlob('src/utils/a.js', 'src/**/*.ts')).toBe(false);
  });

  test('url WHATWG + legacy parse/format/resolve + fileURLToPath/pathToFileURL', () => {
    const u = new url.URL('https://example.com:8080/a/b?x=1&y=2#frag');
    expect(u.hostname).toBe('example.com');
    expect(u.port).toBe('8080');
    expect(u.searchParams.get('x')).toBe('1');
    const fileUrl = url.pathToFileURL('/tmp/hello world.txt');
    expect(url.fileURLToPath(fileUrl)).toBe('/tmp/hello world.txt');

    const legacy = url.parse('https://user:pass@host.test:8443/p?k=v#h', true);
    expect(legacy.protocol).toBe('https:');
    expect(legacy.hostname).toBe('host.test');
    expect(legacy.port).toBe('8443');
    expect(url.resolve('https://a.com/x/y', '../z')).toBe('https://a.com/z');
  });

  test('querystring parse and stringify roundtrip', () => {
    const parsed = querystring.parse('a=1&b=hello%20world&a=2');
    expect(parsed).toEqual({ a: ['1', '2'], b: 'hello world' });
    expect(querystring.stringify({ foo: 'bar', baz: ['1', '2'] })).toBe('foo=bar&baz=1&baz=2');
  });
});

describe('Node.js compatibility: node:util, node:events, node:diagnostics_channel, node:async_hooks', () => {
  test('util.format, util.inspect, util.isDeepStrictEqual, util.callbackify', async () => {
    expect(util.format('hello %s %d %j', 'world', 42, { a: 1 })).toBe('hello world 42 {"a":1}');
    expect(util.format('100%% done')).toBe('100%% done');
    expect(util.format('100%% %s', 'done')).toBe('100% done');
    expect(util.inspect({ a: 1, b: 'hi' })).toContain('a: 1');
    expect(util.isDeepStrictEqual({ x: [1, 2] }, { x: [1, 2] })).toBe(true);
    expect(util.isDeepStrictEqual({ x: [1, 2] }, { x: [1, '2'] })).toBe(false);

    const cbFn = util.callbackify(async (x: number) => x * 2);
    const val = await new Promise<number>((resolve, reject) => {
      cbFn(21, (err: unknown, res: number) => (err ? reject(err) : resolve(res)));
    });
    expect(val).toBe(42);
  });

  test('EventEmitter on/once/off/listenerCount/removeAllListeners', () => {
    const ee = new EventEmitter();
    const seen: number[] = [];
    const listener = (n: number) => seen.push(n);
    ee.on('tick', listener);
    ee.once('tick', (n: number) => seen.push(n * 10));
    ee.emit('tick', 2);
    ee.emit('tick', 3);
    ee.off('tick', listener);
    ee.emit('tick', 4);
    expect(seen).toEqual([2, 20, 3]);
    expect(ee.listenerCount('tick')).toBe(0);
  });

  test('diagnostics_channel publish/subscribe/unsubscribe', () => {
    const ch = diagnosticsChannel.channel('home:compat:test');
    const msgs: unknown[] = [];
    const handler = (msg: unknown) => msgs.push(msg);
    expect(ch.hasSubscribers).toBe(false);
    ch.subscribe(handler);
    expect(ch.hasSubscribers).toBe(true);
    ch.publish({ ok: true });
    ch.unsubscribe(handler);
    ch.publish({ ok: false });
    expect(msgs).toEqual([{ ok: true }]);
  });

  test('AsyncLocalStorage preserves context across async boundaries', async () => {
    const als = new AsyncLocalStorage<string>();
    const result = await als.run('req-123', async () => {
      await Promise.resolve();
      return als.getStore();
    });
    expect(result).toBe('req-123');
    expect(als.getStore()).toBeUndefined();
  });
});

describe('Node.js compatibility: node:fs, node:zlib, node:os, node:module', () => {
  test('fs and fs/promises temp dir roundtrip', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-node-compat-'));
    try {
      const file = path.join(dir, 'sample.txt');
      fs.writeFileSync(file, 'hello sync');
      expect(fs.readFileSync(file, 'utf8')).toBe('hello sync');
      await fsp.writeFile(file, 'hello async');
      expect(await fsp.readFile(file, 'utf8')).toBe('hello async');
      const st = fs.statSync(file);
      expect(st.isFile()).toBe(true);
      expect(st.size).toBe(11);
      expect(fs.readdirSync(dir)).toEqual(['sample.txt']);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('zlib gzip/gunzip and deflateRaw/inflateRaw roundtrip', () => {
    const payload = Buffer.from('Home language runtime compatibility '.repeat(30));
    const gz = zlib.gzipSync(payload);
    expect(gz.length).toBeLessThan(payload.length);
    expect(zlib.gunzipSync(gz).equals(payload)).toBe(true);
    const raw = zlib.deflateRawSync(payload);
    expect(zlib.inflateRawSync(raw).equals(payload)).toBe(true);
  });

  test('os and module metadata', () => {
    expect(typeof os.platform()).toBe('string');
    expect(typeof os.arch()).toBe('string');
    expect(typeof os.tmpdir()).toBe('string');
    expect(os.availableParallelism()).toBeGreaterThanOrEqual(1);
    expect(Array.isArray(builtinModules)).toBe(true);
    expect(isBuiltin('node:fs')).toBe(true);
    expect(isBuiltin('fs')).toBe(true);
    expect(isBuiltin('node:worker_threads')).toBe(true);
    expect(isBuiltin('worker_threads')).toBe(true);
    expect(isBuiltin('not-a-real-builtin-xyz')).toBe(false);
    expect(typeof createRequire).toBe('function');
    expect(Module.isBuiltin).toBe(isBuiltin);
  });

  test('worker_threads and node:worker_threads provide MessageChannel, envData, and Worker (#1040)', async () => {
    const wtNode = await import('node:worker_threads');
    const wtBare = await import('worker_threads');
    expect(wtNode.isMainThread).toBe(true);
    expect(wtBare.isMainThread).toBe(true);
    expect(wtNode.threadId).toBe(0);
    expect(typeof wtNode.Worker).toBe('function');
    expect(typeof wtNode.MessageChannel).toBe('function');
    expect(typeof wtNode.receiveMessageOnPort).toBe('function');

    const channel = new wtNode.MessageChannel();
    channel.port1.postMessage({ kind: 'ping', count: 42 });
    const received = wtNode.receiveMessageOnPort(channel.port2);
    expect(received?.message).toEqual({ kind: 'ping', count: 42 });
    channel.port1.close();
    channel.port2.close();

    wtNode.setEnvironmentData('home-test-key', { ok: true });
    expect(wtNode.getEnvironmentData('home-test-key')).toEqual({ ok: true });
    wtNode.setEnvironmentData('home-test-key', undefined);
    expect(wtNode.getEnvironmentData('home-test-key')).toBeUndefined();
  });
});
