import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import * as vm from 'node:vm';

describe('CLI garbage collection and host rooting (#1136)', () => {
  test('reclaims short-lived allocations so RSS stays bounded', () => {
    const startRss = process.memoryUsage().rss;
    let checksum = 0;
    for (let round = 0; round < 40; round++) {
      const batch: Array<{ id: number; text: string }> = [];
      for (let i = 0; i < 5000; i++) {
        batch.push({ id: i, text: `payload-${round}-${i}-${'x'.repeat(200)}` });
      }
      checksum += batch.length;
      if (round % 10 === 9) Bun.gc(true);
    }
    Bun.gc(true);
    const endRss = process.memoryUsage().rss;
    const deltaMB = (endRss - startRss) / (1024 * 1024);
    expect(checksum).toBe(200000);
    // Without GC enabled, 40 rounds leaked ~158 MiB; with GC enabled RSS stays bounded.
    expect(deltaMB).toBeLessThan(96);
  });

  test('nested async functions survive moving GC across awaits and spawnSync', async () => {
    async function leaf(n: number): Promise<number> {
      const junk = Array.from({ length: 1500 }, (_, i) => ({ i, s: 'z'.repeat(120) }));
      const r = spawnSync('/bin/echo', [String(n)], { encoding: 'utf8' });
      Bun.gc(true);
      await Promise.resolve();
      return Number(r.stdout.trim()) + junk.length;
    }
    async function mid(n: number): Promise<number> {
      return await leaf(n);
    }
    let total = 0;
    for (let i = 1; i <= 5; i++) total += await mid(i);
    expect(total).toBe(15 + 5 * 1500);
  });

  test('markdown callback renderer survives GC during callbacks', () => {
    const mdApi = (Bun as any).markdown;
    if (!mdApi || typeof mdApi.render !== 'function') return;
    const doc = '# Title\n\nHello **world** with [link](https://example.com "tip") and `code`.\n\n- item 1\n- item 2\n';
    let calls = 0;
    const callbacks = {
      get heading() {
        return (children: string, meta: { level: number }) => {
          calls++;
          Bun.gc(true);
          return `<h${meta.level}>${children}</h${meta.level}>`;
        };
      },
      get link() {
        return (children: string, meta: { href: string; title?: string }) => {
          calls++;
          Bun.gc(true);
          return `<a href="${meta.href}" title="${meta.title || ''}">${children}</a>`;
        };
      },
      get listItem() {
        return (children: string) => {
          calls++;
          Bun.gc(true);
          return `<li>${children}</li>`;
        };
      },
    };
    const out = mdApi.render(doc, callbacks);
    expect(calls).toBeGreaterThanOrEqual(4);
    expect(out).toContain('<h1>Title</h1>');
    expect(out).toContain('https://example.com');
  });

  test('node:vm contexts work under active GC', () => {
    const ctx = vm.createContext({ base: 40 });
    const res = vm.runInContext('const arr = Array.from({ length: 1000 }, (_, i) => i); base + (arr.length > 0 ? 2 : 0)', ctx);
    expect(res).toBe(42);
    Bun.gc(true);
    const res2 = vm.runInContext('base + 10', ctx);
    expect(res2).toBe(50);
  });

  test('Bun.serve HTTP handler survives GC across requests', async () => {
    const server = Bun.serve({
      port: 0,
      fetch(req) {
        const url = new URL(req.url);
        const junk = 'y'.repeat(100_000);
        Bun.gc(true);
        return new Response(`ok:${url.pathname}:${junk.length}`);
      },
    });
    try {
      for (let i = 0; i < 5; i++) {
        const res = await fetch(`http://127.0.0.1:${server.port}/ping/${i}`);
        expect(res.status).toBe(200);
        expect(await res.text()).toBe(`ok:/ping/${i}:100000`);
      }
    } finally {
      server.stop(true);
    }
  });
});
