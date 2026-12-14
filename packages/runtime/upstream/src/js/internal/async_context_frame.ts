// Materialized views of the engine's actual continuation context. The engine
// captures the pair array; each view is weakly keyed by that same array so
// current(), captured callbacks and restored contexts retain frame identity.
const { SafeMap, SafeWeakMap } = require("internal/primordials");
const setAsyncHooksEnabled = $newCppFunction("NodeAsyncHooks.cpp", "jsSetAsyncHooksEnabled", 1);
const cleanupLater = $newCppFunction("NodeAsyncHooks.cpp", "jsCleanupLater", 0);
const frames = new SafeWeakMap();
const contexts = new SafeWeakMap();
const rawContexts = new SafeWeakMap();
const rawContextKey = Symbol("rawContext");
const fromContext = Symbol("fromContext");

class AsyncContextFrame extends SafeMap {
  #context;

  constructor(store, data) {
    super();
    if (store === fromContext) {
      this.#context = data;
      this.#sync();
    } else {
      this.#context = [];
      const current = AsyncContextFrame.current();
      if (current !== undefined && current !== null) {
        for (const [key, value] of current) this.set(key, value);
      }
      this.set(store, data);
    }
    frames.set(this.#context, this);
    contexts.set(this, this.#context);
  }

  #sync() {
    for (const key of super.keys()) {
      if (this.#index(key) < 0) super.delete(key);
    }
    for (let i = 0; i < this.#context.length; i += 2) {
      super.set(this.#context[i], this.#context[i + 1]);
    }
  }

  #index(key) {
    for (let i = 0; i < this.#context.length; i += 2) {
      const candidate = this.#context[i];
      if (candidate === key || (candidate !== candidate && key !== key)) return i;
    }
    return -1;
  }

  static get enabled() { return true; }

  static current() {
    const context = $getInternalField($asyncContext, 0);
    if (!Array.isArray(context)) return context;
    if (rawContexts.has(context)) return rawContexts.get(context);
    return frames.get(context) ?? new AsyncContextFrame(fromContext, context);
  }

  static set(frame) {
    setAsyncHooksEnabled(true);
    // Like enterWith(), this can leave an active context after the caller
    // returns. Let the owning VM retire it at the microtask boundary.
    cleanupLater();
    let context = contexts.get(frame);
    if (context === undefined && frame !== undefined) {
      // Keep the actual native slot array-shaped. The capsule owns the
      // original value, including live Maps, across captured continuations.
      context = [rawContextKey, frame];
      rawContexts.set(context, frame);
      if ((typeof frame === "object" && frame !== null) || typeof frame === "function") contexts.set(frame, context);
    }
    $putInternalField($asyncContext, 0, context);
  }

  // Private producer bridge for the pair arrays used by AsyncLocalStorage.
  static getContext() {
    const context = $getInternalField($asyncContext, 0);
    return Array.isArray(context) && rawContexts.has(context) ? rawContexts.get(context) : context;
  }

  static setContext(context) {
    if (context === undefined || Array.isArray(context)) $putInternalField($asyncContext, 0, context);
    else AsyncContextFrame.set(context);
  }

  static exchange(frame) {
    const previous = AsyncContextFrame.current();
    AsyncContextFrame.set(frame);
    return previous;
  }

  static disable(store) { AsyncContextFrame.current()?.disable(store); }

  set(key, value) {
    const index = this.#index(key);
    if (index < 0) this.#context.push(key, value);
    else this.#context[index + 1] = value;
    this.#sync();
    return this;
  }

  delete(key) {
    const index = this.#index(key);
    if (index < 0) return false;
    this.#context.splice(index, 2);
    this.#sync();
    return true;
  }

  clear() { this.#context.length = 0; super.clear(); }
  disable(store) { this.delete(store); }
  get size() { this.#sync(); return super.size; }
  get(key) { this.#sync(); return super.get(key); }
  has(key) { this.#sync(); return super.has(key); }
  entries() { this.#sync(); return super.entries(); }
  keys() { this.#sync(); return super.keys(); }
  values() { this.#sync(); return super.values(); }
  forEach(callback, thisArg) { this.#sync(); return super.forEach(callback, thisArg); }
  [Symbol.iterator]() { return this.entries(); }
}

export default AsyncContextFrame;
