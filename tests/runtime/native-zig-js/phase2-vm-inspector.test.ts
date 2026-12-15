import { describe, expect, test } from 'bun:test';
import * as vm from 'node:vm';
import * as inspector from 'node:inspector';
import * as inspectorPromises from 'node:inspector/promises';

describe('Phase 2 native zig-js runtime: VM realms (#454), Script options & timeout (#891), retirement (#885), memory (#870), Inspector (#428, #888), GC (#568)', () => {
  test('#454: Real isolated zig-js realms in vm.createContext, vm.runInContext, vm.runInNewContext, and vm.compileFunction', () => {
    const foreignObj = vm.runInNewContext('({ a: 1, b: [10, 20] })');
    expect(foreignObj.a).toBe(1);
    expect(Array.isArray(foreignObj.b)).toBe(true);
    // Genuine separate realm: Object.prototype and Array.prototype differ from host realm
    expect(foreignObj instanceof Object).toBe(false);
    expect(Object.getPrototypeOf(foreignObj)).not.toBe(Object.prototype);
    expect(foreignObj.b instanceof Array).toBe(false);

    // Persistent contextified sandbox preserves state across multiple evaluations
    const sandbox: any = { x: 10 };
    const ctx = vm.createContext(sandbox);
    expect(vm.isContext(ctx)).toBe(true);
    expect(vm.isContext({})).toBe(false);
    expect(vm.runInContext('var y = x + 5; y * 2', ctx)).toBe(30);
    expect(sandbox.y).toBe(15);
    expect(vm.runInContext('y += 7; ({ total: y })', ctx) instanceof Object).toBe(false);
    expect(sandbox.y).toBe(22);

    // vm.compileFunction with parsingContext evaluates in that realm
    const fn = vm.compileFunction('return [a + y, ({ k: a })];', ['a'], { parsingContext: ctx });
    const [sum, obj] = fn(8);
    expect(sum).toBe(30);
    expect(obj instanceof Object).toBe(false);
    expect(obj.k).toBe(8);
  });

  test('#891: Script construction vs execution option separation, Proxy getter order, and real watchdog timeout enforcement', () => {
    // 1. Construction must NOT read timeout/contextName/contextOrigin and must NOT trigger Proxy `has` traps
    const accessed: string[] = [];
    const hasTraps: string[] = [];
    const constructProxy = new Proxy(
      {
        filename: 'test-script.js',
        lineOffset: -3,
        columnOffset: 4,
        timeout: 'NOT_A_NUMBER_IGNORED_AT_CONSTRUCTION',
        contextName: 12345,
        contextOrigin: 67890,
      },
      {
        get(target, prop, receiver) {
          accessed.push(String(prop));
          return Reflect.get(target, prop, receiver);
        },
        has(target, prop) {
          hasTraps.push(String(prop));
          return Reflect.has(target, prop);
        },
      },
    );
    const script = new vm.Script('21 * 2', constructProxy as any);
    expect(hasTraps.length).toBe(0);
    expect(accessed).toContain('filename');
    expect(accessed).toContain('lineOffset');
    expect(accessed).toContain('columnOffset');
    expect(accessed).not.toContain('timeout');
    expect(accessed).not.toContain('contextName');
    expect(accessed).not.toContain('contextOrigin');

    // 2. Execution must NOT re-read filename/lineOffset/columnOffset
    const execAccessed: string[] = [];
    const execProxy = new Proxy(
      {
        filename: 99999,
        lineOffset: 'bad',
        timeout: 500,
      },
      {
        get(target, prop, receiver) {
          execAccessed.push(String(prop));
          return Reflect.get(target, prop, receiver);
        },
      },
    );
    expect(script.runInThisContext(execProxy as any)).toBe(42);
    expect(execAccessed).toContain('timeout');
    expect(execAccessed).not.toContain('filename');
    expect(execAccessed).not.toContain('lineOffset');

    // 3. Timeout > uint32 max must fail with ERR_OUT_OF_RANGE
    let rangeErr: any = null;
    try {
      script.runInThisContext({ timeout: 0x1_0000_0000 });
    } catch (e) {
      rangeErr = e;
    }
    expect(rangeErr?.code).toBe('ERR_OUT_OF_RANGE');

    // 4. Real watchdog timeout terminates an infinite loop and leaves VM healthy for subsequent runs
    const loopScript = new vm.Script('while (true) {}');
    let timeoutErr: any = null;
    const t0 = Date.now();
    try {
      loopScript.runInNewContext({}, { timeout: 40 });
    } catch (e) {
      timeoutErr = e;
    }
    const elapsed = Date.now() - t0;
    expect(timeoutErr?.code).toBe('ERR_SCRIPT_EXECUTION_TIMEOUT');
    expect(elapsed).toBeLessThan(2000);
    // VM must remain fully functional after timeout recovery
    expect(vm.runInNewContext('6 * 7')).toBe(42);
  });

  test('#885: Ephemeral runInNewContext realms retire deterministically with zero native leak', () => {
    const statsFn = (globalThis as any).__home_tool_vm_realm_stats;
    const before = typeof statsFn === 'function' ? statsFn() : null;
    for (let i = 0; i < 25; i++) {
      const res = vm.runInNewContext(`const n = ${i}; ({ val: n * 3 })`);
      expect(res.val).toBe(i * 3);
    }
    if (before && typeof statsFn === 'function') {
      const after = statsFn();
      expect(after.active).toBe(before.active);
      expect(after.retired - before.retired).toBeGreaterThanOrEqual(25);
    }
  });

  test('#870: Real per-context vm.measureMemory backed by zig-js heap & realm accounting', async () => {
    const ctx1 = vm.createContext({ label: 'ctx1' }, { name: 'ctx1', origin: 'https://ctx1.example' });
    vm.runInContext('var big = new Array(2000).fill("native-zig-js");', ctx1);

    const summary = await vm.measureMemory({ mode: 'summary', execution: 'eager' });
    expect(typeof summary.total.jsMemoryEstimate).toBe('number');
    expect(summary.total.jsMemoryEstimate).toBeGreaterThan(0);
    expect(summary.total.jsMemoryRange[0]).toBeLessThanOrEqual(summary.total.jsMemoryEstimate);
    expect(summary.total.jsMemoryRange[1]).toBeGreaterThanOrEqual(summary.total.jsMemoryEstimate);

    const detailed: any = await vm.measureMemory({ mode: 'detailed', execution: 'default' });
    expect(detailed.current.jsMemoryEstimate).toBeGreaterThan(0);
    expect(Array.isArray(detailed.other)).toBe(true);
    expect(detailed.other.length).toBeGreaterThanOrEqual(1);
    expect(detailed.other.some((o: any) => Array.isArray(o.urls) && o.urls.includes('https://ctx1.example'))).toBe(true);
  });

  test('#428 & #888: Real zig-js CDP Inspector Session (callback & promises), CPU Profiler, console replay, and deterministic release', async () => {
    const activeCountFn = (globalThis as any).__home_tool_inspector_active_count;
    const beforeActive = typeof activeCountFn === 'function' ? activeCountFn() : 0;

    // Buffer a console entry BEFORE connecting to verify buffered replay (#888)
    inspector.console.clear();
    inspector.console.log('buffered-before-connect');
    inspector.console.count('hits');

    const session = new inspectorPromises.Session();
    // Posting while disconnected must fail
    let disconnectedErr: any = null;
    try {
      await session.post('Schema.getDomains');
    } catch (e) {
      disconnectedErr = e;
    }
    expect(disconnectedErr?.code).toBe('ERR_INSPECTOR_NOT_CONNECTED');

    session.connect();
    if (typeof activeCountFn === 'function') {
      expect(activeCountFn()).toBe(beforeActive + 1);
    }

    // Real CDP Schema.getDomains from zig-js ZJSInspectorSessionDispatch
    const schema: any = await session.post('Schema.getDomains');
    expect(Array.isArray(schema.domains)).toBe(true);
    expect(schema.domains.some((d: any) => d.name === 'Runtime')).toBe(true);
    expect(schema.domains.some((d: any) => d.name === 'Debugger')).toBe(true);

    // Real CDP Runtime.evaluate inside zig-js
    await session.post('Runtime.enable');
    const evalRes: any = await session.post('Runtime.evaluate', { expression: '6 * 7' });
    expect(evalRes.result?.value).toBe(42);

    // Real CDP Profiler.start / Profiler.stop via ZJSContextStartCPUProfile / StopCPUProfile
    await session.post('Profiler.enable');
    await session.post('Profiler.setSamplingInterval', { interval: 500 });
    await session.post('Profiler.start');
    let acc = 0;
    for (let i = 0; i < 20_000; i++) acc += (i * 3) % 7;
    expect(acc).toBeGreaterThan(0);
    const profRes: any = await session.post('Profiler.stop');
    expect(profRes.profile).toBeDefined();
    expect(Array.isArray(profRes.profile.nodes)).toBe(true);

    // Console buffered replay & clearMessages
    const messages: string[] = [];
    session.on('Console.messageAdded', (msg: any) => {
      messages.push(msg.params.message.text);
    });
    await session.post('Console.enable');
    expect(messages).toContain('buffered-before-connect');
    expect(messages).toContain('hits: 1');
    await session.post('Console.clearMessages');

    // Callback-style node:inspector Session
    const cbSession = new inspector.Session();
    cbSession.connect();
    const cbResult: any = await new Promise((resolve, reject) => {
      cbSession.post('Runtime.evaluate', { expression: '"ok-" + (10 + 5)' }, (err: any, res: any) => {
        if (err) reject(err);
        else resolve(res);
      });
    });
    expect(cbResult.result?.value).toBe('ok-15');
    cbSession.disconnect();

    // open/url/close lifecycle
    expect(inspector.url()).toBeUndefined();
    inspector.open(9230, '127.0.0.1', false);
    expect(inspector.url()).toContain('ws://127.0.0.1:9230/');
    inspector.close();
    expect(inspector.url()).toBeUndefined();

    session.disconnect();
    if (typeof activeCountFn === 'function') {
      expect(activeCountFn()).toBe(beforeActive);
    }
  });

  test('#568: Native zig-js GC stress with Response(ReadableStream) drains cleanly with zero AtomStringImpl crash', async () => {
    const gcFn = (globalThis as any).__home_tool_vm_gc;
    for (let i = 0; i < 30; i++) {
      const payload = `chunk-${i}-${'x'.repeat(256)}`;
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode(payload.slice(0, 100)));
          controller.enqueue(new TextEncoder().encode(payload.slice(100)));
          controller.close();
        },
      });
      const resp = new Response(stream);
      const text = await resp.text();
      expect(text).toBe(payload);
      if (i % 10 === 0 && typeof gcFn === 'function') {
        const gcInfo = gcFn();
        expect(gcInfo.heapBytes).toBeGreaterThan(0);
      }
    }
  });
});
