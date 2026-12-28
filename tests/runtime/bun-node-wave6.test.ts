import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';

describe('Bun and Node APIs Wave 6 (#1154)', () => {
  test('Bun.FFI exposes native FFI primitives matching bun:ffi', () => {
    const ffi = (Bun as any).FFI;
    expect(typeof ffi).toBe('object');
    expect(typeof ffi.dlopen).toBe('function');
    expect(typeof ffi.linkSymbols).toBe('function');
    expect(typeof ffi.ptr).toBe('function');
    expect(typeof ffi.CString).toBe('function');
    expect(typeof ffi.toBuffer).toBe('function');
    expect(typeof ffi.toArrayBuffer).toBe('function');
    expect(typeof ffi.read).toBe('object');
    expect(typeof ffi.viewSource).toBe('function');

    const bytes = new Uint8Array([72, 105, 0]);
    const p = ffi.ptr(bytes);
    expect(typeof p).toBe('number');
    expect(p).toBeGreaterThan(0);
    expect(new ffi.CString(p).toString()).toBe('Hi');
  });

  test('Bun.FetchSession fetches HTTP responses and closes cleanly', async () => {
    const server = Bun.serve({
      port: 0,
      fetch(req) {
        const url = new URL(req.url);
        return new Response(`ok:${url.pathname}:${req.headers.get('x-wave6') || ''}`);
      },
    });
    try {
      const session = new (Bun as any).FetchSession();
      const res = await session.fetch(`http://127.0.0.1:${server.port}/hello`, {
        headers: { 'x-wave6': 'yes' },
      });
      expect(res.status).toBe(200);
      expect(await res.text()).toBe('ok:/hello:yes');
      await session.close();
    } finally {
      server.stop(true);
    }
  });

  test('Bun.ModuleGraph exposes import, run, and dispose', async () => {
    expect(typeof (Bun as any).ModuleGraph).toBe('function');
    expect(typeof (Bun as any).ModuleGraph.prototype.import).toBe('function');
    expect(typeof (Bun as any).ModuleGraph.prototype.run).toBe('function');
    expect(typeof (Bun as any).ModuleGraph.prototype.dispose).toBe('function');

    if ((Bun as any).revision === 'home-zig-js') {
      const graph = new (Bun as any).ModuleGraph({
        'mod.js': 'export const value = 42; export default "hi";',
      });
      const ns = await graph.import('mod.js');
      expect(ns.value).toBe(42);
      expect(ns.default).toBe('hi');
      graph.dispose();
    }
  });

  test('alert, confirm, prompt, and postMessage work cleanly on EOF and microtask dispatch', () => {
    expect(typeof globalThis.alert).toBe('function');
    expect(typeof globalThis.confirm).toBe('function');
    expect(typeof globalThis.prompt).toBe('function');
    expect(typeof globalThis.postMessage).toBe('function');

    const res = spawnSync(
      process.execPath,
      [
        '-e',
        'const a = alert("hello"); const c = confirm("sure?"); const p = prompt("who?", "def"); console.log(JSON.stringify({ a: a === undefined, c, p }));',
      ],
      { input: '', encoding: 'utf8' },
    );
    expect(res.status).toBe(0);
    expect(res.stdout).toContain('{"a":true,"c":false,"p":null}');
  });
});
