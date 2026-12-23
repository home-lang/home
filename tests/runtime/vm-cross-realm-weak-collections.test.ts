import { describe, expect, it } from 'bun:test';
import vm from 'node:vm';

describe('node:vm cross-realm WeakSet and WeakMap', () => {
  it('supports host WeakSet and WeakMap constructors passed into vm.createContext', () => {
    const sandbox: Record<string, any> = { WeakSet, WeakMap };
    const ctx = vm.createContext(sandbox);

    const res = vm.runInContext(
      `
      const ws = new WeakSet();
      const wm = new WeakMap();
      const obj = { id: 1 };
      ws.add(obj);
      wm.set(obj, 'hello');
      ({
        wsHas: ws.has(obj),
        wsDel: ws.delete(obj),
        wsAfter: ws.has(obj),
        wsInstance: ws instanceof WeakSet,
        wmGet: wm.get(obj),
        wmHas: wm.has(obj),
        wmInstance: wm instanceof WeakMap,
      });
      `,
      ctx,
    );

    expect(res).toEqual({
      wsHas: true,
      wsDel: true,
      wsAfter: false,
      wsInstance: true,
      wmGet: 'hello',
      wmHas: true,
      wmInstance: true,
    });
    expect(sandbox.WeakSet).toBe(WeakSet);
    expect(sandbox.WeakMap).toBe(WeakMap);
  });

  it('rejects primitive keys and supports subclassing inside vm context', () => {
    const ctx = vm.createContext({ WeakSet, WeakMap });
    const res = vm.runInContext(
      `
      const ws = new WeakSet();
      let wsThrew = false;
      try { ws.add(42); } catch (e) { wsThrew = e && e.name === 'TypeError'; }
      const wm = new WeakMap();
      let wmThrew = false;
      try { wm.set('nope', 1); } catch (e) { wmThrew = e && e.name === 'TypeError'; }
      class SubWS extends WeakSet { tag() { return 'sub'; } }
      const sub = new SubWS();
      const k = {};
      sub.add(k);
      ({ wsThrew, wmThrew, subHas: sub.has(k), subTag: sub.tag(), subIsSub: sub instanceof SubWS, subIsWS: sub instanceof WeakSet });
      `,
      ctx,
    );

    expect(res).toEqual({
      wsThrew: true,
      wmThrew: true,
      subHas: true,
      subTag: 'sub',
      subIsSub: true,
      subIsWS: true,
    });
  });
});
