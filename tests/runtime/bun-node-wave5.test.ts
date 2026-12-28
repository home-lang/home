import { describe, expect, test } from 'bun:test';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';

describe('Bun and Node APIs Wave 5 (#1154)', () => {
  test('node:module exposes _debug, _findPath, _load, _preloadModules, and register', () => {
    const mod = require('node:module');
    expect(typeof mod._findPath).toBe('function');
    expect(typeof mod._load).toBe('function');
    expect(typeof mod._preloadModules).toBe('function');
    expect(typeof mod.register).toBe('function');
    expect(mod._debug !== undefined).toBe(true);
    expect(mod._findPath('node:path', [], false)).toBe(false);

    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-mod-w5-'));
    try {
      const f = path.join(dir, 'sample.js');
      fs.writeFileSync(f, 'module.exports = { ok: 123 };');
      expect(mod._findPath('./nope', [dir], false)).toBe(false);
      // On Home, _load returns the module exports directly; on Bun it may return undefined.
      if ((Bun as any).revision === 'home-zig-js') {
        expect(mod._findPath('./sample', [dir], false)).toBe(f);
        expect(mod._load(f, null, false)).toEqual({ ok: 123 });
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('Bun.mmap maps files and slices as Uint8Array', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-mmap-w5-'));
    const f = path.join(dir, 'data.txt');
    fs.writeFileSync(f, 'hello world mmap');
    try {
      const full = Bun.mmap(f);
      expect(full instanceof Uint8Array).toBe(true);
      expect(new TextDecoder().decode(full)).toBe('hello world mmap');

      const slice = Bun.mmap(f, { offset: 0, size: 5 });
      expect(slice.byteLength).toBe(5);
      expect(new TextDecoder().decode(slice)).toBe('hello');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('Bun.plugin registers setup callbacks and supports clearAll()', () => {
    expect(typeof Bun.plugin).toBe('function');
    expect(typeof Bun.plugin.clearAll).toBe('function');
    let called = false;
    Bun.plugin({
      name: 'wave5-test-plugin',
      setup(build) {
        called = true;
        build.onLoad({ filter: /\.w5test$/ }, () => ({ contents: 'export default 1;', loader: 'js' }));
      },
    });
    expect(called).toBe(true);
    Bun.plugin.clearAll();
  });

  test('BuildMessage, ResolveMessage, BuildError, ResolveError, and process Wave 5 properties exist', () => {
    expect(typeof (globalThis as any).BuildMessage).toBe('function');
    expect(typeof (globalThis as any).ResolveMessage).toBe('function');
    expect(typeof (globalThis as any).BuildError).toBe('function');
    expect(typeof (globalThis as any).ResolveError).toBe('function');
    expect((globalThis as any).BuildError.prototype instanceof Error).toBe(true);
    expect((globalThis as any).ResolveError.prototype instanceof Error).toBe(true);
    expect(typeof Bun.openInEditor).toBe('function');

    expect((process as any).browser).toBe(false);
    expect((process as any)._exiting).toBe(false);
    expect(Array.isArray((process as any)._preload_modules)).toBe(true);
    expect(typeof (process as any)._tickCallback).toBe('function');
    expect(typeof (process as any)._linkedBinding).toBe('function');
    expect('channel' in process).toBe(true);
    expect('mainModule' in process).toBe(true);
  });
});
