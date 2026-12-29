globalThis.__home_tool_async_hooks_factory = function(getContext, swapContext) {
  'use strict';
  const states = new WeakMap();
  const fromClone = Symbol('fromClone');
  let nextAsyncId = 2;

  // Real execution async ID stack + active lifecycle hook registry (#877, #856).
  const rootResource = Object.create(null);
  const execStack = [{ asyncId: 1, triggerAsyncId: 0, resource: rootResource }];
  const activeHooks = new Set();

  function currentFrameInfo() {
    return execStack[execStack.length - 1];
  }
  function executionAsyncId() {
    return currentFrameInfo().asyncId;
  }
  function triggerAsyncId() {
    return currentFrameInfo().triggerAsyncId;
  }
  function executionAsyncResource() {
    return currentFrameInfo().resource;
  }

  function emitHook(name, a, b, c, d) {
    if (activeHooks.size === 0) return;
    const snapshot = Array.from(activeHooks);
    for (let i = 0; i < snapshot.length; i++) {
      const fn = snapshot[i][name];
      if (typeof fn === 'function') {
        fn(a, b, c, d);
      }
    }
  }

  function createHook(callbacks) {
    if (callbacks === null || typeof callbacks !== 'object') {
      const err = new TypeError('The "callbacks" argument must be of type object.');
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
    const hookCallbacks = {};
    for (const key of ['init', 'before', 'after', 'destroy', 'promiseResolve']) {
      if (callbacks[key] !== undefined) {
        if (typeof callbacks[key] !== 'function') {
          const err = new TypeError(`hook.${key} must be a function`);
          err.code = 'ERR_ASYNC_CALLBACK';
          throw err;
        }
        hookCallbacks[key] = callbacks[key];
      }
    }
    const handle = {
      enable() {
        activeHooks.add(hookCallbacks);
        return this;
      },
      disable() {
        activeHooks.delete(hookCallbacks);
        return this;
      },
    };
    return handle;
  }

  function stateFor(owner) {
    const state = states.get(owner);
    if (!state) throw new TypeError('Invalid AsyncLocalStorage receiver');
    return state;
  }
  function callable(callback) {
    if (typeof callback !== 'function') {
      const error = new TypeError('AsyncLocalStorage callback must be a function');
      error.code = 'ERR_INVALID_ARG_TYPE';
      throw error;
    }
  }

  // Real materialized AsyncContextFrame (#871) sharing the engine's native
  // continuation slot (`getContext` / `swapContext`).
  class AsyncContextFrame extends Map {
    constructor(store, data) {
      super();
      if (store === fromClone) {
        if (data && typeof data[Symbol.iterator] === 'function') {
          for (const [k, v] of data) super.set(k, v);
        }
        return;
      }
      const current = AsyncContextFrame.current();
      if (current !== undefined && current !== null && typeof current[Symbol.iterator] === 'function') {
        for (const [k, v] of current) super.set(k, v);
      }
      super.set(store, data);
    }
    static get enabled() { return true; }
    static current() {
      return getContext();
    }
    static set(frame) {
      swapContext(frame);
    }
    static exchange(frame) {
      const previous = getContext();
      swapContext(frame);
      return previous;
    }
    static disable(store) {
      const cur = getContext();
      if (cur && typeof cur.disable === 'function') cur.disable(store);
      else if (cur && typeof cur.delete === 'function') cur.delete(store);
    }
    disable(store) {
      super.delete(store);
    }
  }

  let activeSyncFallback = undefined;
  function readContext() {
    try {
      const c = getContext();
      if (c !== undefined) return c;
    } catch {
      return activeSyncFallback;
    }
    return activeSyncFallback;
  }

  function cloneWithEntry(owner, store, hasStore) {
    const current = readContext();
    const frame = new AsyncContextFrame(fromClone, current);
    if (hasStore) frame.set(owner, store);
    else frame.delete(owner);
    return frame;
  }

  class AsyncLocalStorage {
    constructor(options = undefined) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        const error = new TypeError('The "options" argument must be of type object.');
        error.code = 'ERR_INVALID_ARG_TYPE';
        throw error;
      }
      const name = options && options.name !== undefined ? String(options.name) : '';
      states.set(this, { disabled: false, defaultValue: options ? options.defaultValue : undefined, name });
    }
    get name() {
      return stateFor(this).name;
    }
    getStore() {
      const st = stateFor(this);
      if (st.disabled) return st.defaultValue;
      const current = readContext();
      if (current && typeof current.get === 'function') {
        return current.has(this) ? current.get(this) : st.defaultValue;
      }
      return st.defaultValue;
    }
    run(store, callback, ...args) {
      const st = stateFor(this);
      callable(callback);
      st.disabled = false;
      const nextFrame = cloneWithEntry(this, store, true);
      let previous;
      let swapped = false;
      try { previous = swapContext(nextFrame); swapped = true; } catch {}
      const prevSync = activeSyncFallback;
      activeSyncFallback = nextFrame;
      try {
        return Reflect.apply(callback, undefined, args);
      }
      finally {
        activeSyncFallback = prevSync;
        if (swapped) { try { swapContext(previous); } catch {} }
      }
    }
    enterWith(store) {
      const st = stateFor(this);
      st.disabled = false;
      const nextFrame = cloneWithEntry(this, store, true);
      try { swapContext(nextFrame); } catch {}
    }
    exit(callback, ...args) {
      const st = stateFor(this);
      callable(callback);
      if (st.disabled) return Reflect.apply(callback, undefined, args);
      const nextFrame = cloneWithEntry(this, undefined, false);
      let previous;
      let swapped = false;
      try { previous = swapContext(nextFrame); swapped = true; } catch {}
      const prevSync = activeSyncFallback;
      activeSyncFallback = nextFrame;
      try {
        return Reflect.apply(callback, undefined, args);
      }
      finally {
        activeSyncFallback = prevSync;
        if (swapped) { try { swapContext(previous); } catch {} }
      }
    }
    disable() {
      const st = stateFor(this);
      st.disabled = true;
      const current = readContext();
      if (current && typeof current.delete === 'function') {
        current.delete(this);
      }
    }
    static _hasActiveContext() {
      return readContext() !== undefined;
    }
    static snapshot() {
      const captured = readContext();
      const hasCaptured = captured !== undefined;
      return function runInSnapshot(fn, ...args) {
        callable(fn);
        if (!hasCaptured) return Reflect.apply(fn, this, args);
        let previous;
        let swapped = false;
        try { previous = swapContext(captured); swapped = true; } catch {}
        const prevSync = activeSyncFallback;
        activeSyncFallback = captured;
        try {
          return Reflect.apply(fn, this, args);
        }
        finally {
          activeSyncFallback = prevSync;
          if (swapped) { try { swapContext(previous); } catch {} }
        }
      };
    }
    static bind(fn) {
      callable(fn);
      const run = AsyncLocalStorage.snapshot();
      const bound = function boundSnapshot(...args) {
        return run.call(this, fn, ...args);
      };
      try {
        Object.defineProperty(bound, 'length', { value: fn.length, configurable: true });
        if (fn.name) Object.defineProperty(bound, 'name', { value: fn.name, configurable: true });
      } catch {}
      return bound;
    }
  }

  class AsyncResource {
    constructor(type, triggerAsyncIdOrOptions) {
      if (typeof type !== 'string') {
        const err = new TypeError('The "type" argument must be of type string.');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      if (type.length === 0) {
        const err = new TypeError('AsyncResource type cannot be empty');
        err.code = 'ERR_ASYNC_TYPE';
        throw err;
      }
      let triggerId = executionAsyncId();
      if (typeof triggerAsyncIdOrOptions === 'number') {
        if (!Number.isSafeInteger(triggerAsyncIdOrOptions) || triggerAsyncIdOrOptions < -1) {
          const err = new RangeError('Invalid triggerAsyncId');
          err.code = 'ERR_INVALID_ASYNC_ID';
          throw err;
        }
        triggerId = triggerAsyncIdOrOptions === -1 ? executionAsyncId() : triggerAsyncIdOrOptions;
      } else if (triggerAsyncIdOrOptions !== undefined && triggerAsyncIdOrOptions !== null) {
        if (typeof triggerAsyncIdOrOptions !== 'object') {
          const err = new TypeError('The "triggerAsyncId" argument must be of type number or object.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        if (triggerAsyncIdOrOptions.triggerAsyncId !== undefined) {
          const tid = triggerAsyncIdOrOptions.triggerAsyncId;
          if (typeof tid !== 'number' || !Number.isSafeInteger(tid) || tid < -1) {
            const err = new RangeError('Invalid triggerAsyncId');
            err.code = 'ERR_INVALID_ASYNC_ID';
            throw err;
          }
          triggerId = tid === -1 ? executionAsyncId() : tid;
        }
      }
      this._type = type;
      this._asyncId = nextAsyncId++;
      this._triggerAsyncId = triggerId;
      this._destroyed = false;
      this._frame = getContext();
      emitHook('init', this._asyncId, this._type, this._triggerAsyncId, this);
    }
    asyncId() { return this._asyncId; }
    triggerAsyncId() { return this._triggerAsyncId; }
    runInAsyncScope(fn, thisArg, ...args) {
      callable(fn);
      const previous = swapContext(this._frame);
      execStack.push({ asyncId: this._asyncId, triggerAsyncId: this._triggerAsyncId, resource: this });
      emitHook('before', this._asyncId);
      try {
        return Reflect.apply(fn, thisArg, args);
      }
      finally {
        emitHook('after', this._asyncId);
        execStack.pop();
        swapContext(previous);
      }
    }
    emitBefore() {
      emitHook('before', this._asyncId);
      return true;
    }
    emitAfter() {
      emitHook('after', this._asyncId);
      return true;
    }
    emitDestroy() {
      if (!this._destroyed) {
        this._destroyed = true;
        emitHook('destroy', this._asyncId);
      }
      return this;
    }
    bind(fn, thisArg) {
      callable(fn);
      const self = this;
      const bound = function boundAsyncResource(...args) {
        return self.runInAsyncScope(fn, thisArg !== undefined ? thisArg : this, ...args);
      };
      try {
        Object.defineProperty(bound, 'length', { value: fn.length, configurable: true });
      } catch {}
      bound.asyncResource = this;
      return bound;
    }
    static bind(fn, type, thisArg) {
      callable(fn);
      const res = new AsyncResource(type !== undefined ? type : (fn.name || 'bound-anonymous-fn'));
      return res.bind(fn, thisArg);
    }
  }

  // Internal bridge for timers, WebSockets, Workers, and Streams (#877, #856)
  globalThis.__home_async_hooks_internal = {
    allocId() { return nextAsyncId++; },
    executionAsyncId,
    enabledHooksExist() { return activeHooks.size > 0; },
    emitInit(id, type, triggerId, resource) {
      emitHook('init', id, type, triggerId, resource);
    },
    runWithScope(id, triggerId, resource, frame, fn, thisArg, args) {
      let previous;
      let swapped = false;
      try {
        previous = swapContext(frame);
        swapped = true;
      } catch {}
      execStack.push({ asyncId: id, triggerAsyncId: triggerId, resource });
      emitHook('before', id);
      try {
        return Reflect.apply(fn, thisArg, args);
      }
      finally {
        emitHook('after', id);
        execStack.pop();
        if (swapped) {
          try { swapContext(previous); } catch {}
        }
      }
    },
    emitDestroy(id) {
      emitHook('destroy', id);
    },
    captureFrame() {
      try { return getContext(); } catch { return undefined; }
    },
    swapFrame(frame) {
      try { return swapContext(frame); } catch { return undefined; }
    },
  };

  // Web Scheduler API singleton (`scheduler.yield()` / `scheduler.wait()`, #877)
  if (typeof globalThis.Scheduler !== 'function') {
    const schedulerToken = Symbol('Scheduler');
    class Scheduler {
      constructor(secret) {
        if (secret !== schedulerToken) {
          throw new TypeError('Illegal constructor');
        }
      }
      yield() {
        const frame = getContext();
        return new Promise((resolve) => {
          const done = () => {
            const prev = swapContext(frame);
            try { resolve(); } finally { swapContext(prev); }
          };
          if (typeof globalThis.setTimeout === 'function') globalThis.setTimeout(done, 0);
          else queueMicrotask(done);
        });
      }
      wait(delay = 0, options = undefined) {
        if (options !== undefined && options !== null && typeof options !== 'object') {
          return Promise.reject(new TypeError('The "options" argument must be of type object.'));
        }
        const signal = options && options.signal;
        if (signal && signal.aborted) {
          return Promise.reject(signal.reason !== undefined ? signal.reason : Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
        }
        const ms = Math.max(0, Number(delay) || 0);
        const frame = getContext();
        return new Promise((resolve, reject) => {
          let settled = false;
          let timer = null;
          const onAbort = () => {
            if (settled) return;
            settled = true;
            if (timer !== null && typeof globalThis.clearTimeout === 'function') globalThis.clearTimeout(timer);
            const prev = swapContext(frame);
            try {
              reject(signal.reason !== undefined ? signal.reason : Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
            } finally {
              swapContext(prev);
            }
          };
          if (signal && typeof signal.addEventListener === 'function') {
            signal.addEventListener('abort', onAbort, { once: true });
          }
          timer = globalThis.setTimeout(() => {
            if (settled) return;
            settled = true;
            if (signal && typeof signal.removeEventListener === 'function') {
              signal.removeEventListener('abort', onAbort);
            }
            const prev = swapContext(frame);
            try { resolve(); } finally { swapContext(prev); }
          }, ms);
        });
      }
    }
    Object.defineProperty(Scheduler.prototype, Symbol.toStringTag, { value: 'Scheduler', configurable: true });
    globalThis.Scheduler = Scheduler;
    globalThis.scheduler = new Scheduler(schedulerToken);
  }

  return {
    AsyncLocalStorage,
    AsyncResource,
    AsyncContextFrame,
    executionAsyncId,
    triggerAsyncId,
    executionAsyncResource,
    createHook,
  };
};
