import { describe, expect, test } from 'bun:test';
import http from 'node:http';

describe('fetch bodiless body-bearing methods', () => {
  test('PUT, POST, PATCH, and DELETE without a body do not crash fetchWorker', async () => {
    const server = Bun.serve({
      port: 0,
      fetch(req) {
        return new Response(`method=${req.method} ttl=${req.headers.get('x-ttl') || ''}`);
      },
    });
    try {
      for (const method of ['PUT', 'POST', 'PATCH', 'DELETE']) {
        const res = await fetch(`http://127.0.0.1:${server.port}/token`, {
          method,
          headers: { 'x-ttl': '21600' },
        });
        expect(res.status).toBe(200);
        expect(await res.text()).toBe(`method=${method} ttl=21600`);
      }
    } finally {
      server.stop(true);
    }
  });
});

describe('concurrent HTTP server listeners', () => {
  test('stopping a second Bun.serve listener keeps the first listener alive', async () => {
    const s1 = Bun.serve({ port: 0, fetch: () => new Response('primary') });
    const s2 = Bun.serve({ port: 0, fetch: () => new Response('secondary') });
    try {
      expect(s1.port).not.toBe(s2.port);
      expect(await (await fetch(`http://127.0.0.1:${s1.port}/a`)).text()).toBe('primary');
      expect(await (await fetch(`http://127.0.0.1:${s2.port}/b`)).text()).toBe('secondary');

      s2.stop(true);
      s2.stop(true);

      expect(await (await fetch(`http://127.0.0.1:${s1.port}/after`)).text()).toBe('primary');
    } finally {
      s2.stop(true);
      s1.stop(true);
    }
  });

  test('stopping a second node:http.createServer listener keeps the first alive', async () => {
    const s1 = http.createServer((_req, res) => { res.end('node-1'); });
    const s2 = http.createServer((_req, res) => { res.end('node-2'); });
    await new Promise<void>((resolve) => s1.listen(0, '127.0.0.1', resolve));
    await new Promise<void>((resolve) => s2.listen(0, '127.0.0.1', resolve));
    try {
      const p1 = (s1.address() as { port: number }).port;
      const p2 = (s2.address() as { port: number }).port;
      expect(await (await fetch(`http://127.0.0.1:${p1}/`)).text()).toBe('node-1');
      expect(await (await fetch(`http://127.0.0.1:${p2}/`)).text()).toBe('node-2');
      await new Promise<void>((resolve) => s2.close(() => resolve()));
      expect(await (await fetch(`http://127.0.0.1:${p1}/`)).text()).toBe('node-1');
    } finally {
      await new Promise<void>((resolve) => s1.close(() => resolve()));
    }
  });
});
