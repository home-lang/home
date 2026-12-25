// Mock functions and spies, after Bun's JSMockFunction.cpp. They run the supplied
// code and keep its actual calls and results; tests, assertions and module mocks
// live in tool_bun_test.js.
globalThis.__home_tool_function_mocks_factory = function() {
  'use strict';
  const apply = Reflect.apply, define = Object.defineProperty;
  const descriptor = Object.getOwnPropertyDescriptor, prototypeOf = Object.getPrototypeOf;
  const PromiseConstructor = Promise, reject = Promise.reject;
  const isCallable = value => typeof value === 'function';
  const isObject = value => (typeof value === 'object' && value !== null) || isCallable(value);
  /** What is behind a mock function: `fallback` runs once the `once` queue is empty. */
  const states = new WeakMap();
  const mocks = new Set(), spies = new Set();
  let order = 0;

  const historyPrototype = Object.create(Object.prototype, {
    lastCall: { get() { return this.calls[this.calls.length - 1]; }, enumerable: true, configurable: false },
  });
  function newHistory() {
    const history = Object.create(historyPrototype);
    for (const name of ['calls', 'contexts', 'instances', 'results', 'invocationCallOrder']) define(history, name, { value: [], enumerable: true });
    return history;
  }
  const running = run => ({ kind: 'call', run });
  const returning = value => ({ kind: 'return', value });

  const stateOf = value => {
    const state = isObject(value) ? states.get(value) : undefined;
    if (state !== undefined) return state;
    let received = '';
    if (value === null) received = ', but received null';
    else if (isCallable(value)) received = `, but received function ${value.name}`;
    else if (typeof value === 'object') received = `, but received an instance of ${value.constructor?.name || 'Object'}`;
    else if (value !== undefined) received = `, but received type ${typeof value} (${typeof value === 'string' ? `'${value}'` : String(value)})`;
    const error = new TypeError(`Expected this to be instanceof Mock${received}`);
    error.code = 'ERR_INVALID_THIS';
    throw error;
  };
  const MockPrototype = Object.create(Function.prototype);
  const methods = {
    getMockImplementation() {
      const { once, fallback } = stateOf(this);
      const next = once.length > 0 ? once[0] : fallback;
      return next && next.kind === 'call' ? next.run : undefined;
    },
    getMockName() { return stateOf(this).name; },
    mockClear() { clear(stateOf(this)); return this; },
    mockReset() { reset(stateOf(this)); return this; },
    mockRestore() { restore(stateOf(this)); return this; },
    // A value that cannot be called only fails once the mock runs.
    mockImplementation(run) { stateOf(this).fallback = run ? running(run) : returning(undefined); return this; },
    mockImplementationOnce(run) { stateOf(this).once.push(run ? running(run) : returning(undefined)); return this; },
    withImplementation(run, callback) {
      const state = stateOf(this);
      if (!isCallable(run) || !isCallable(callback)) throw new TypeError('Expected mock implementation to be callable');
      const { once, fallback } = state;
      state.once = [];
      state.fallback = running(run);
      const cleanup = () => { state.once = once; state.fallback = fallback; };
      let isPending = false;
      try {
        const waiting = callback();
        if (!isObject(waiting) || !isCallable(waiting.then)) return undefined;
        isPending = true;
        return PromiseConstructor.resolve(waiting).then(() => { cleanup(); }, error => { cleanup(); throw error; });
      } finally {
        if (!isPending) cleanup();
      }
    },
    mockName(name) {
      const state = stateOf(this);
      if (name !== undefined && name !== null && `${name}` !== '') setName(this, state, `${name}`);
      return this;
    },
    mockReturnThis() { stateOf(this).fallback = { kind: 'this' }; return this; },
    mockReturnValue(value) { stateOf(this).fallback = returning(value); return this; },
    mockReturnValueOnce(value) { stateOf(this).once.push(returning(value)); return this; },
    mockResolvedValue(value) { stateOf(this).fallback = returning(PromiseConstructor.resolve(value)); return this; },
    mockResolvedValueOnce(value) { stateOf(this).once.push(returning(PromiseConstructor.resolve(value))); return this; },
    // The promise is made when the mock runs, so that nobody misses its rejection before.
    mockRejectedValue(value) { stateOf(this).fallback = { kind: 'reject', value }; return this; },
    mockRejectedValueOnce(value) { stateOf(this).once.push({ kind: 'reject', value }); return this; },
  };
  for (const name of Object.keys(methods)) define(MockPrototype, name, { value: methods[name], enumerable: true });
  for (const [name, read] of [['mock', fn => stateOf(fn).history], ['_protoImpl', fn => apply(methods.getMockImplementation, fn, [])]]) {
    define(MockPrototype, name, {
      get() {
        if (!states.has(this)) throw new TypeError(`The Mock.${name} getter can only be used on instances of Mock`);
        return read(this);
      },
      enumerable: true,
    });
  }
  define(MockPrototype, '_isMockFunction', { value: true, enumerable: true, writable: true, configurable: true });
  define(MockPrototype, Symbol.toStringTag, { value: 'Mock', configurable: true });
  define(MockPrototype, Symbol.dispose, { value: methods.mockRestore, writable: true, configurable: true });

  function clear(state) { state.history = newHistory(); }
  function reset(state) {
    clear(state);
    state.once = [];
    state.fallback = undefined;
  }
  function restore(state) {
    reset(state);
    const { undo } = state;
    state.undo = undefined;
    if (undo) undo();
  }
  function setName(fn, state, name) {
    state.name = name;
    define(fn, 'name', { configurable: true, value: name });
  }

  function create(implementation, name, length) {
    const state = { name, history: newHistory(), once: [], fallback: implementation, undo: undefined };
    function fn(...args) {
      // Clearing the mock during a call starts another history, which this call has no part in.
      const { history } = state;
      const index = history.calls.push(args) - 1;
      history.contexts[index] = this;
      history.invocationCallOrder[index] = ++order;
      history.results[index] = { type: 'incomplete', value: undefined };
      const next = state.once.length > 0 ? state.once.shift() : state.fallback;
      try {
        let value;
        if (next) switch (next.kind) {
          case 'call':
            if (!isCallable(next.run)) throw new TypeError('Expected mock implementation to be callable');
            value = apply(next.run, this, args);
            break;
          case 'return': value = next.value; break;
          case 'this': value = this; break;
          case 'reject': value = apply(reject, PromiseConstructor, [next.value]); break;
        }
        history.results[index] = { type: 'return', value };
        return value;
      } catch (error) {
        history.results[index] = { type: 'throw', value: error };
        throw error;
      }
    }
    Object.setPrototypeOf(fn, MockPrototype);
    define(fn, 'length', { configurable: true, value: length });
    setName(fn, state, name);
    states.set(fn, state);
    return fn;
  }

  // Reading these may fail: a function can have getters for them.
  function nameOf(fn) {
    try { return String(fn.name); } catch { return ''; }
  }
  function lengthOf(fn) {
    try { return typeof fn.length === 'number' ? fn.length : 0; } catch { return 0; }
  }
  /** A function is the implementation; anything else is what the mock returns. */
  function mock(implementation) {
    const fn = isCallable(implementation)
      ? create(running(implementation), nameOf(implementation), lengthOf(implementation))
      : create(returning(implementation), 'mockConstructor', 0);
    mocks.add(fn);
    return fn;
  }

  function spyOn(target, key) {
    if (!isObject(target) || key === undefined || key === null) throw new Error('spyOn(target, prop) expects a target object and a property key');
    if (typeof key !== 'symbol') key = String(key);
    let owner = target, found = descriptor(target, key);
    const own = found;
    while (!found && (owner = prototypeOf(owner)) !== null) found = descriptor(owner, key);
    if (found && !('value' in found)) {
      const active = found.get && states.has(found.get) ? found.get : undefined;
      if (active && own) return active;
      throw new Error('spyOn(target, prop) does not support accessor properties yet');
    }
    const value = found ? found.value : undefined;
    if (own && isObject(value) && states.has(value)) return value;
    const isMethod = isCallable(value);
    const fn = isMethod
      ? create(running(value), nameOf(value), lengthOf(value))
      : create(returning(value), 'mockedFunction', 0);
    const enumerable = found ? found.enumerable : true;
    // Reading and writing a value both go through its spy.
    define(target, key, isMethod
      ? own ? { ...own, value: fn } : { configurable: true, writable: true, enumerable, value: fn }
      : { configurable: true, enumerable, get: fn, set: fn });
    states.get(fn).undo = () => {
      spies.delete(fn);
      if (own) define(target, key, own);
      // An inherited or missing property shows again without the spy in front of it.
      else if (!delete target[key]) throw new TypeError('Cannot restore an inherited property');
    };
    mocks.add(fn);
    spies.add(fn);
    return fn;
  }

  const forEach = (set, run) => { for (const fn of [...set]) run(states.get(fn)); };
  define(mock, 'restore', { value: () => { forEach(spies, restore); }, writable: true, configurable: true });
  define(mock, 'clearAllMocks', { value: () => { forEach(mocks, clear); }, writable: true, configurable: true });
  define(mock, 'resetAllMocks', { value: () => { forEach(mocks, reset); }, configurable: true });
  return { mock, spyOn };
};
