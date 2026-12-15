import { describe, expect, test } from 'bun:test';
import * as asyncHooks from 'node:async_hooks';
import * as perfHooks from 'node:perf_hooks';
import * as workerThreads from 'node:worker_threads';

describe('Phase 3 native zig-js runtime: AsyncResource/hooks (#877), AsyncContext coverage (#856), perf counters & delay monitors (#869), unified ResourceTiming (#873)', () => {
  test('#877: Real AsyncResource IDs, executionAsyncId/triggerAsyncId, createHook lifecycle, and globalThis.scheduler', async () => {
    const events: Array<string> = [];
    const hook = asyncHooks.createHook({
      init(asyncId, type, triggerAsyncId) {
        if (type === 'CustomWork' || type === 'Timeout') {
          events.push(`init:${type}:${asyncId}:${triggerAsyncId}`);
        }
      },
      before(asyncId) {
        events.push(`before:${asyncId}`);
      },
      after(asyncId) {
        events.push(`after:${asyncId}`);
      },
      destroy(asyncId) {
        events.push(`destroy:${asyncId}`);
      },
    });
    hook.enable();

    const rootId = asyncHooks.executionAsyncId();
    expect(rootId).toBe(1);

    const res = new asyncHooks.AsyncResource('CustomWork');
    expect(res.asyncId()).toBeGreaterThan(1);
    expect(res.triggerAsyncId()).toBe(rootId);

    let insideId = -1;
    let insideTrigger = -1;
    let insideResource: any = null;
    res.runInAsyncScope(() => {
      insideId = asyncHooks.executionAsyncId();
      insideTrigger = asyncHooks.triggerAsyncId();
      insideResource = asyncHooks.executionAsyncResource();
    });
    expect(insideId).toBe(res.asyncId());
    expect(insideTrigger).toBe(rootId);
    expect(insideResource).toBe(res);
    expect(asyncHooks.executionAsyncId()).toBe(rootId);

    res.emitDestroy();
    res.emitDestroy(); // idempotent

    // Timer lifecycle fires init -> before -> after -> destroy
    let timerExecId = -1;
    await new Promise<void>((resolve) => {
      setTimeout(() => {
        timerExecId = asyncHooks.executionAsyncId();
        resolve();
      }, 5);
    });
    expect(timerExecId).toBeGreaterThan(1);

    hook.disable();

    expect(events).toContain(`init:CustomWork:${res.asyncId()}:${rootId}`);
    expect(events).toContain(`before:${res.asyncId()}`);
    expect(events).toContain(`after:${res.asyncId()}`);
    expect(events.filter((e) => e === `destroy:${res.asyncId()}`).length).toBe(1);
    expect(events.some((e) => e.startsWith(`init:Timeout:${timerExecId}:`))).toBe(true);
    expect(events).toContain(`before:${timerExecId}`);
    expect(events).toContain(`after:${timerExecId}`);
    expect(events).toContain(`destroy:${timerExecId}`);

    // Scheduler API singleton & AbortSignal cancellation
    expect(typeof (globalThis as any).scheduler?.yield).toBe('function');
    expect(() => new (globalThis as any).Scheduler()).toThrow(TypeError);
    await (globalThis as any).scheduler.yield();
    const ac = new AbortController();
    ac.abort(new Error('canceled-wait'));
    let waitErr: any = null;
    try {
      await (globalThis as any).scheduler.wait(50, { signal: ac.signal });
    } catch (e) {
      waitErr = e;
    }
    expect(waitErr?.message).toBe('canceled-wait');
  });

  test('#856: AsyncLocalStorage creation-context propagation across timers, MessageChannel/Worker, and AsyncResource.bind', async () => {
    const als = new asyncHooks.AsyncLocalStorage<string>();
    const results: string[] = [];

    await als.run('req-alpha', async () => {
      await new Promise<void>((resolve) => {
        setTimeout(() => {
          results.push(`timer:${als.getStore()}`);
          resolve();
        }, 5);
      });

      const ch = new workerThreads.MessageChannel();
      await new Promise<void>((resolve) => {
        ch.port2.on('message', (msg: any) => {
          results.push(`port:${msg}:${als.getStore()}`);
          ch.port1.close();
          ch.port2.close();
          resolve();
        });
        ch.port1.postMessage('ping');
      });

      const bound = asyncHooks.AsyncResource.bind(() => als.getStore(), 'BoundOp');
      const seenOutside = als.exit(() => bound());
      results.push(`bound:${seenOutside}`);
    });

    expect(results).toEqual(['timer:req-alpha', 'port:ping:req-alpha', 'bound:req-alpha']);
    expect(als.getStore()).toBeUndefined();
  });

  test('#869: PerformanceObserver, timerify, real OS eventLoopUtilization, and independent monitorEventLoopDelay histograms', async () => {
    const observed: Array<{ name: string; type: string }> = [];
    const obs = new perfHooks.PerformanceObserver((list) => {
      for (const e of list.getEntries()) {
        observed.push({ name: e.name, type: e.entryType });
      }
    });
    obs.observe({ entryTypes: ['mark', 'measure', 'function'] });

    perfHooks.performance.mark('p3-start');
    const work = perfHooks.performance.timerify(function computeWork(n: number) {
      let s = 0;
      for (let i = 0; i < n; i++) s += i;
      return s;
    });
    expect(work(5000)).toBe(12497500);
    perfHooks.performance.mark('p3-end');
    const m = perfHooks.performance.measure('p3-span', 'p3-start', 'p3-end');
    expect(m.entryType).toBe('measure');
    expect(m.duration).toBeGreaterThanOrEqual(0);

    await new Promise((r) => setTimeout(r, 5));
    obs.disconnect();
    expect(observed.some((e) => e.type === 'mark' && e.name === 'p3-start')).toBe(true);
    expect(observed.some((e) => e.type === 'measure' && e.name === 'p3-span')).toBe(true);
    expect(observed.some((e) => e.type === 'function' && e.name === 'computeWork')).toBe(true);

    // Real OS getrusage-backed eventLoopUtilization
    const elu1 = perfHooks.performance.eventLoopUtilization();
    expect(elu1.active).toBeGreaterThanOrEqual(0);
    expect(elu1.idle).toBeGreaterThanOrEqual(0);
    expect(elu1.utilization).toBeGreaterThanOrEqual(0);
    expect(elu1.utilization).toBeLessThanOrEqual(1);
    const eluDelta = perfHooks.performance.eventLoopUtilization(elu1);
    expect(eluDelta.utilization).toBeGreaterThanOrEqual(0);

    // Two completely independent monitorEventLoopDelay histograms
    const h1 = perfHooks.monitorEventLoopDelay({ resolution: 5 });
    const h2 = perfHooks.monitorEventLoopDelay({ resolution: 5 });
    expect(h1.enable()).toBe(true);
    expect(h1.enable()).toBe(false);
    expect(h2.enable()).toBe(true);

    await new Promise((r) => setTimeout(r, 35));
    expect(h1.count).toBeGreaterThan(0);
    expect(h2.count).toBeGreaterThan(0);
    expect(h1.percentile(50)).toBeGreaterThanOrEqual(0);
    expect(h1.percentiles.has(99)).toBe(true);

    // Disabling & resetting h1 must NOT affect h2
    h1.disable();
    h1.reset();
    expect(h1.count).toBe(0);
    expect(h2.count).toBeGreaterThan(0);
    const h2CountBefore = h2.count;
    await new Promise((r) => setTimeout(r, 20));
    expect(h2.count).toBeGreaterThanOrEqual(h2CountBefore);
    h2.disable();
  });

  test('#873: Unified global & perf_hooks ResourceTiming timeline, markResourceTiming, and setResourceTimingBufferSize', async () => {
    expect(perfHooks.performance).toBe(globalThis.performance);
    globalThis.performance.clearResourceTimings();
    perfHooks.performance.setResourceTimingBufferSize('2' as any); // WebIDL ToUint32 conversion

    let bufferFullCalls = 0;
    globalThis.performance.onresourcetimingbufferfull = () => { bufferFullCalls++; };

    const seenResources: string[] = [];
    const obs = new globalThis.PerformanceObserver((list) => {
      for (const e of list.getEntries()) seenResources.push(e.name);
    });
    obs.observe({ type: 'resource' });

    const t0 = globalThis.performance.now();
    (globalThis.performance as any).markResourceTiming({ startTime: t0, endTime: t0 + 1.5 }, 'https://example.test/a', 'fetch', globalThis, '', { encodedBodySize: 120, decodedBodySize: 120 }, 200);
    (globalThis.performance as any).markResourceTiming({ startTime: t0, endTime: t0 + 2.0 }, 'https://example.test/b', 'fetch', globalThis, '', { encodedBodySize: 240, decodedBodySize: 240 }, 200);
    // Third entry overflows buffer of size 2 and invokes onresourcetimingbufferfull
    (globalThis.performance as any).markResourceTiming({ startTime: t0, endTime: t0 + 3.0 }, 'https://example.test/c', 'fetch', globalThis, '', { encodedBodySize: 360, decodedBodySize: 360 }, 200);

    await new Promise((r) => setTimeout(r, 5));
    obs.disconnect();

    const globalEntries = globalThis.performance.getEntriesByType('resource');
    const nodeEntries = perfHooks.performance.getEntriesByType('resource');
    expect(globalEntries.length).toBe(2);
    expect(nodeEntries.length).toBe(2);
    expect(globalEntries[0].name).toBe('https://example.test/a');
    expect(globalEntries[1].name).toBe('https://example.test/b');
    expect(bufferFullCalls).toBe(1);
    expect(seenResources).toEqual(['https://example.test/a', 'https://example.test/b', 'https://example.test/c']);

    globalThis.performance.clearResourceTimings();
    expect(globalThis.performance.getEntriesByType('resource').length).toBe(0);
    perfHooks.performance.setResourceTimingBufferSize(250);
  });
});
