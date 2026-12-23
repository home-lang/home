import { describe, expect, it } from 'bun:test';
import { spawnSync } from 'node:child_process';

describe('Bun.serve server.fetch, Request.signal, and spawnSync killSignal', () => {
  it('supports server.fetch(Request) and server.fetch(url, init) directly', async () => {
    const server = Bun.serve({
      port: 0,
      async fetch(req) {
        const u = new URL(req.url);
        const body = req.method === 'POST' ? await req.text() : '';
        return new Response(JSON.stringify({ method: req.method, path: u.pathname, body, hasSignal: typeof req.signal?.addEventListener === 'function' }), {
          status: 201,
          headers: { 'content-type': 'application/json' },
        });
      },
    });
    try {
      const res1 = await server.fetch(new Request(`${server.url.href}items`, { method: 'POST', body: 'payload' }));
      expect(res1.status).toBe(201);
      expect(await res1.json()).toEqual({ method: 'POST', path: '/items', body: 'payload', hasSignal: true });

      const res2 = await server.fetch(`${server.url.href}ping`);
      expect(res2.status).toBe(201);
      expect(await res2.json()).toEqual({ method: 'GET', path: '/ping', body: '', hasSignal: true });
    } finally {
      server.stop(true);
    }
  });

  it('provides a non-null AbortSignal on Request by default and preserves explicit signals', () => {
    const req = new Request('http://127.0.0.1/test');
    expect(req.signal).toBeTruthy();
    expect(req.signal.aborted).toBe(false);
    expect(typeof req.signal.addEventListener).toBe('function');

    const ac = new AbortController();
    const req2 = new Request('http://127.0.0.1/test2', { signal: ac.signal });
    let fired = false;
    req2.signal.addEventListener('abort', () => { fired = true; });
    ac.abort();
    expect(req2.signal.aborted).toBe(true);
    expect(fired).toBe(true);
  });

  it('accepts killSignal in child_process.spawnSync', () => {
    const ok = spawnSync('/bin/sh', ['-c', 'echo hi'], { encoding: 'utf8', timeout: 5000, killSignal: 'SIGKILL' });
    expect(ok.status).toBe(0);
    expect(ok.stdout.trim()).toBe('hi');

    const timed = spawnSync('/bin/sh', ['-c', 'sleep 5'], { encoding: 'utf8', timeout: 100, killSignal: 'SIGKILL' });
    expect(timed.error).toBeTruthy();
    expect((timed.error as any).code).toBe('ETIMEDOUT');
  });
});
