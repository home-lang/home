import { describe, expect, test } from 'bun:test';
import * as crypto from 'node:crypto';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import * as perf_hooks from 'node:perf_hooks';
import * as stream from 'node:stream';
import * as util from 'node:util';

describe('Runtime regressions and Bun/Node Wave 3 APIs (#1146, #1154)', () => {
  test('TextDecoder keeps internal UTF-8/UTF-16 state off own properties (#1146)', () => {
    const td8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
    const td16 = new TextDecoder('utf-16le', { fatal: true });
    expect(Object.getOwnPropertyNames(td8)).toEqual([]);
    expect(Object.getOwnPropertyNames(td16)).toEqual([]);
    expect(td8.decode(new Uint8Array([0xef, 0xbb, 0xbf, 0x68, 0x69]))).toBe('\ufeffhi');
    // Streaming multi-byte UTF-8 still works via WeakMap state
    const streamer = new TextDecoder('utf-8');
    expect(streamer.decode(new Uint8Array([0xf0, 0x9f]), { stream: true })).toBe('');
    expect(streamer.decode(new Uint8Array([0x98, 0x80]))).toBe('\u{1f600}');
    expect(Object.getOwnPropertyNames(streamer)).toEqual([]);
  });

  test('node:crypto getRandomValues works via namespace and destructuring while WebCrypto enforces receiver', () => {
    const a = new Uint8Array(16);
    expect(crypto.getRandomValues(a)).toBe(a);
    expect(a.some((b) => b !== 0)).toBe(true);

    const { getRandomValues } = crypto;
    const b = new Uint8Array(16);
    expect(getRandomValues(b)).toBe(b);
    expect(b.some((x) => x !== 0)).toBe(true);

    expect(() => globalThis.crypto.getRandomValues.call({} as any, new Uint8Array(4))).toThrow(TypeError);
  });

  test('Bun.shrink and Bun.generateHeapSnapshot work in default and v8 modes', () => {
    expect(typeof Bun.shrink).toBe('function');
    expect(Bun.shrink()).toBeUndefined();

    expect(typeof Bun.generateHeapSnapshot).toBe('function');
    const jscSnap = Bun.generateHeapSnapshot();
    expect(typeof jscSnap).toBe('object');
    expect(jscSnap).not.toBeNull();
    expect(Array.isArray((jscSnap as any).nodes)).toBe(true);
    expect(Array.isArray((jscSnap as any).nodeClassNames)).toBe(true);

    const v8Snap = Bun.generateHeapSnapshot('v8');
    expect(typeof v8Snap).toBe('string');
    const parsed = JSON.parse(v8Snap as string);
    expect(parsed.snapshot).toBeDefined();
    expect(Array.isArray(parsed.nodes)).toBe(true);
    expect(Array.isArray(parsed.strings)).toBe(true);
  });

  test('Bun.FileSystemRouter matches exact, dynamic, catch-all, and optional-catch-all routes', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-fsr-'));
    try {
      fs.mkdirSync(path.join(dir, 'blog'), { recursive: true });
      fs.mkdirSync(path.join(dir, 'docs'), { recursive: true });
      fs.writeFileSync(path.join(dir, 'index.tsx'), 'export default "home";');
      fs.writeFileSync(path.join(dir, 'about.ts'), 'export default "about";');
      fs.writeFileSync(path.join(dir, 'blog', '[slug].tsx'), 'export default "post";');
      fs.writeFileSync(path.join(dir, 'docs', '[...rest].ts'), 'export default "docs";');

      const router = new Bun.FileSystemRouter({
        style: 'nextjs',
        dir,
        origin: 'https://example.com',
      });
      const realDir = fs.realpathSync(dir);
      expect(router.routes['/']).toBe(path.join(realDir, 'index.tsx'));
      expect(router.routes['/about']).toBe(path.join(realDir, 'about.ts'));
      expect(router.routes['/blog/[slug]']).toBe(path.join(realDir, 'blog', '[slug].tsx'));
      expect(router.routes['/docs/[...rest]']).toBe(path.join(realDir, 'docs', '[...rest].ts'));

      const rootMatch = router.match('/');
      expect(rootMatch).not.toBeNull();
      expect(rootMatch!.kind).toBe('exact');
      expect(rootMatch!.name).toBe('/');
      expect(rootMatch!.scriptSrc).toBe('https://example.com/index.tsx');

      const aboutMatch = router.match('/about?x=1');
      expect(aboutMatch).not.toBeNull();
      expect(aboutMatch!.kind).toBe('exact');
      expect(aboutMatch!.query.x).toBe('1');

      const blogMatch = router.match('/blog/hello-world');
      expect(blogMatch).not.toBeNull();
      expect(blogMatch!.kind).toBe('dynamic');
      expect(blogMatch!.params.slug).toBe('hello-world');
      expect(blogMatch!.query.slug).toBe('hello-world');

      const docsMatch = router.match('/docs/a/b/c');
      expect(docsMatch).not.toBeNull();
      expect(docsMatch!.kind).toBe('catch-all');
      expect(docsMatch!.params.rest).toBe('a/b/c');

      expect(router.match('/does-not-exist')).toBeNull();
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('util._errnoException, stream helpers, perf_hooks.PerformanceNodeTiming, and process._rawDebug', () => {
    const err = (util as any)._errnoException(-2, 'open', '/missing');
    expect(err).toBeInstanceOf(Error);
    expect(err.errno).toBe(-2);
    expect(err.code).toBe('ENOENT');
    expect(err.syscall).toBe('open');
    expect(err.message).toContain('open ENOENT /missing');

    expect((stream as any).eos).toBe(stream.finished);
    expect((stream as any)._isArrayBufferView(new Uint8Array(2))).toBe(true);
    expect((stream as any)._isArrayBufferView({})).toBe(false);
    expect((stream as any)._isUint8Array(new Uint8Array(2))).toBe(true);
    expect((stream as any)._isUint8Array(new Int8Array(2))).toBe(false);
    const buf = (stream as any)._uint8ArrayToBuffer(new Uint8Array([65, 66]));
    expect(Buffer.isBuffer(buf)).toBe(true);
    expect(buf.toString('utf8')).toBe('AB');

    expect(typeof perf_hooks.PerformanceNodeTiming).toBe('function');
    expect(typeof (process as any)._rawDebug).toBe('function');
  });
});
