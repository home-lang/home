globalThis.__home_tool_async_hooks_factory = function(getContext, swapContext) {
  'use strict';
  const states = new WeakMap();
  const fromClone = Symbol('fromClone');
  let nextAsyncId = 2;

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

  function cloneWithEntry(owner, store, hasStore) {
    const current = getContext();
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
      states.set(this, { disabled: false, defaultValue: options ? options.defaultValue : undefined });
    }
    getStore() {
      const st = stateFor(this);
      if (st.disabled) return st.defaultValue;
      const current = getContext();
      if (current && typeof current.get === 'function') {
        return current.has(this) ? current.get(this) : st.defaultValue;
      }
      return st.defaultValue;
    }
    run(store, callback, ...args) {
      const st = stateFor(this);
      callable(callback);
      st.disabled = false;
      const previous = swapContext(cloneWithEntry(this, store, true));
      try {
        return Reflect.apply(callback, null, args);
      }
      finally {
        swapContext(previous);
      }
    }
    enterWith(store) {
      const st = stateFor(this);
      st.disabled = false;
      swapContext(cloneWithEntry(this, store, true));
    }
    exit(callback, ...args) {
      const st = stateFor(this);
      callable(callback);
      if (st.disabled) return Reflect.apply(callback, null, args);
      const previous = swapContext(cloneWithEntry(this, undefined, false));
      try {
        return Reflect.apply(callback, null, args);
      }
      finally {
        swapContext(previous);
      }
    }
    disable() {
      const st = stateFor(this);
      st.disabled = true;
      const current = getContext();
      if (current && typeof current.delete === 'function') {
        current.delete(this);
      }
    }
    static snapshot() {
      const captured = getContext();
      return function runInSnapshot(fn, ...args) {
        callable(fn);
        const previous = swapContext(captured);
        try {
          return Reflect.apply(fn, this, args);
        }
        finally {
          swapContext(previous);
        }
      };
    }
    static bind(fn) {
      callable(fn);
      const run = AsyncLocalStorage.snapshot();
      return function boundSnapshot(...args) {
        return run.call(this, fn, ...args);
      };
    }
  }

  class AsyncResource {
    constructor(type, triggerAsyncIdOrOptions) {
      if (typeof type !== 'string' || type.length === 0) {
        const err = new TypeError('The "type" argument must be of type non-empty string.');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      this._type = type;
      this._asyncId = nextAsyncId++;
      this._triggerAsyncId = typeof triggerAsyncIdOrOptions === 'number'
        ? triggerAsyncIdOrOptions
        : (triggerAsyncIdOrOptions && typeof triggerAsyncIdOrOptions.triggerAsyncId === 'number'
          ? triggerAsyncIdOrOptions.triggerAsyncId
          : 1);
      this._destroyed = false;
      this._frame = getContext();
    }
    asyncId() { return this._asyncId; }
    triggerAsyncId() { return this._triggerAsyncId; }
    runInAsyncScope(fn, thisArg, ...args) {
      callable(fn);
      const previous = swapContext(this._frame);
      try {
        return Reflect.apply(fn, thisArg, args);
      }
      finally {
        swapContext(previous);
      }
    }
    emitDestroy() {
      this._destroyed = true;
      return this;
    }
    bind(fn, thisArg) {
      callable(fn);
      const self = this;
      const bound = function boundAsyncResource(...args) {
        return self.runInAsyncScope(fn, thisArg !== undefined ? thisArg : this, ...args);
      };
      bound.asyncResource = this;
      return bound;
    }
    static bind(fn, type, thisArg) {
      const res = new AsyncResource(type || fn.name || 'bound-anonymous-fn');
      return res.bind(fn, thisArg);
    }
  }

  return {
    AsyncLocalStorage,
    AsyncResource,
    AsyncContextFrame,
    executionAsyncId() { return 1; },
    triggerAsyncId() { return 0; },
    executionAsyncResource() { return {}; },
    createHook(callbacks) {
      return {
        enable() { return this; },
        disable() { return this; },
        _callbacks: callbacks,
      };
    },
  };
};
