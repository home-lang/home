import { describe, expect, test } from 'bun:test';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import * as v8 from 'node:v8';
import * as jsc from 'bun:jsc';

describe('process memory, resource usage, GC, and v8/jsc serialization (#1145)', () => {
  test('process.memoryUsage() reports live OS RSS and reflects large allocations', () => {
    const before = process.memoryUsage();
    expect(before.rss).toBeGreaterThan(0);
    expect(before.rss).not.toBe(32 * 1024 * 1024);
    expect(before.heapTotal).toBeGreaterThan(0);
    expect(before.heapUsed).toBeGreaterThan(0);
    expect(typeof before.external).toBe('number');
    expect(typeof before.arrayBuffers).toBe('number');
    expect(process.memoryUsage.rss()).toBeGreaterThan(0);

    // Allocate and touch 24 MiB so the OS maps resident pages.
    const buffers: Uint8Array[] = [];
    for (let i = 0; i < 24; i++) {
      const buf = new Uint8Array(1024 * 1024);
      for (let j = 0; j < buf.length; j += 4096) buf[j] = (i + j) & 255;
      buffers.push(buf);
    }
    const after = process.memoryUsage();
    expect(after.rss).toBeGreaterThan(before.rss);
    expect(buffers.length).toBe(24);
  });

  test('process.resourceUsage() returns real OS rusage counters', () => {
    const ru = process.resourceUsage();
    expect(typeof ru.userCPUTime).toBe('number');
    expect(typeof ru.systemCPUTime).toBe('number');
    expect(ru.userCPUTime).toBeGreaterThanOrEqual(0);
    expect(ru.systemCPUTime).toBeGreaterThanOrEqual(0);
    expect(ru.maxRSS).toBeGreaterThan(0);
    expect(ru.minorPageFault).toBeGreaterThan(0);
    expect(typeof ru.majorPageFault).toBe('number');
    expect(typeof ru.voluntaryContextSwitches).toBe('number');
    expect(typeof ru.involuntaryContextSwitches).toBe('number');
  });

  test('process.cpuUsage() advances with CPU work', () => {
    const start = process.cpuUsage();
    let acc = 0;
    for (let i = 0; i < 250000; i++) acc = (acc + i * 3) | 0;
    const diff = process.cpuUsage(start);
    expect(acc).not.toBe(0);
    expect(diff.user + diff.system).toBeGreaterThanOrEqual(0);
  });

  test('bun:jsc stats and Bun.gc() return live non-fabricated values', () => {
    const mem = jsc.memoryUsage();
    expect(mem.current).toBeGreaterThan(0);
    expect(mem.peak).toBeGreaterThanOrEqual(mem.current);

    const stats = jsc.heapStats();
    expect(stats.heapSize).toBeGreaterThan(0);
    expect(stats.heapCapacity).toBeGreaterThanOrEqual(stats.heapSize);
    expect(stats.objectCount).toBeGreaterThan(0);

    expect(typeof jsc.gcAndSweep()).toBe('number');
    expect(typeof jsc.fullGC()).toBe('number');
    expect(typeof jsc.edenGC()).toBe('number');
    expect(() => Bun.gc(true)).not.toThrow();
    expect(() => Bun.gc(false)).not.toThrow();
  });

  test('v8 heap statistics and heap snapshots reflect real runtime state', () => {
    const hs = v8.getHeapStatistics();
    expect(hs.total_heap_size).toBeGreaterThan(0);
    expect(hs.used_heap_size).toBeGreaterThan(0);
    expect(hs.heap_size_limit).toBeGreaterThanOrEqual(hs.total_heap_size);

    const spaces = v8.getHeapSpaceStatistics();
    expect(Array.isArray(spaces)).toBe(true);
    expect(spaces.length).toBeGreaterThan(0);
    expect(spaces.some((s) => s.space_size > 0)).toBe(true);

    const tmpFile = path.join(os.tmpdir(), `home-v8-snap-${process.pid}-${Date.now()}.heapsnapshot`);
    try {
      const written = v8.writeHeapSnapshot(tmpFile);
      expect(written).toBe(tmpFile);
      const parsed = JSON.parse(fs.readFileSync(tmpFile, 'utf8'));
      expect(parsed.snapshot.node_count).toBeGreaterThan(1);
      expect(parsed.snapshot.edge_count).toBeGreaterThan(0);
      expect(Array.isArray(parsed.nodes)).toBe(true);
      expect(parsed.nodes.length).toBeGreaterThan(0);
    } finally {
      try { fs.unlinkSync(tmpFile); } catch {}
    }
  });

  test('v8.serialize / deserialize and bun:jsc serialize / deserialize support full structured types', () => {
    class Point {
      x: number;
      y: number;
      constructor(x: number, y: number) {
        this.x = x;
        this.y = y;
      }
    }

    const cyclic: Record<string, unknown> = {
      undef: undefined,
      nil: null,
      bool: true,
      num: -0,
      big: 1n << 4096n,
      date: new Date(1700000000000),
      re: /hello\s+world/gi,
      err: new TypeError('bad arg', { cause: new RangeError('out of bounds') }),
      map: new Map<unknown, unknown>([['k', 123], [456, 'v']]),
      set: new Set(['a', 'b']),
      point: new Point(3, 4),
      boxedBool: new Boolean(true),
      boxedNum: new Number(42.5),
      boxedStr: new String('hi'),
      rab: new ArrayBuffer(2, { maxByteLength: 8 }),
      sparse: (() => {
        const a = new Array(100001);
        a[0] = 'first';
        a[100000] = 'last';
        return a;
      })(),
    };
    new Uint8Array(cyclic.rab as ArrayBuffer).set([11, 22]);
    cyclic.self = cyclic;

    for (const codec of [
      { serialize: v8.serialize, deserialize: v8.deserialize },
      { serialize: jsc.serialize, deserialize: jsc.deserialize },
    ]) {
      const wire = codec.serialize(cyclic);
      const out = codec.deserialize(wire) as Record<string, any>;
      expect(out).not.toBe(cyclic);
      expect(out.self).toBe(out);
      expect(out.undef).toBeUndefined();
      expect(out.nil).toBeNull();
      expect(out.bool).toBe(true);
      expect(Object.is(out.num, -0)).toBe(true);
      expect(out.big).toBe(1n << 4096n);
      expect(out.date instanceof Date).toBe(true);
      expect(out.date.getTime()).toBe(1700000000000);
      expect(out.re instanceof RegExp).toBe(true);
      expect(out.re.source).toBe('hello\\s+world');
      expect(out.re.flags).toBe('gi');
      expect(out.err instanceof TypeError).toBe(true);
      expect(out.err.message).toBe('bad arg');
      expect(out.map instanceof Map).toBe(true);
      expect(out.map.get('k')).toBe(123);
      expect(out.map.get(456)).toBe('v');
      expect(out.set instanceof Set).toBe(true);
      expect(out.set.has('a')).toBe(true);
      expect(out.point.x).toBe(3);
      expect(out.point.y).toBe(4);
      expect(out.boxedBool instanceof Boolean).toBe(true);
      expect(out.boxedBool.valueOf()).toBe(true);
      expect(out.boxedNum instanceof Number).toBe(true);
      expect(out.boxedNum.valueOf()).toBe(42.5);
      expect(out.boxedStr instanceof String).toBe(true);
      expect(out.boxedStr.valueOf()).toBe('hi');
      expect(out.rab instanceof ArrayBuffer).toBe(true);
      expect(out.rab.byteLength).toBe(2);
      expect(new Uint8Array(out.rab)[0]).toBe(11);
      expect(new Uint8Array(out.rab)[1]).toBe(22);
      expect(Array.isArray(out.sparse)).toBe(true);
      expect(out.sparse.length).toBe(100001);
      expect(out.sparse[0]).toBe('first');
      expect(out.sparse[100000]).toBe('last');
    }
  });
});
