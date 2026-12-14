// Hardcoded module "node:async_hooks"
// Bun is only going to implement AsyncLocalStorage and AsyncResource (partial).
// The other functions are deprecated anyways, and would impact performance too much.
// API: https://nodejs.org/api/async_hooks.html
//
// JSC has been patched to include a special global variable $asyncContext which is set to
// a constant InternalFieldTuple<[AsyncContextData, never]>. `get` and `set` read/write to the
// first element of this tuple. Inside of PromiseOperations.js, we "snapshot" the context (store it
// in the promise reaction) and then just before we call .then, we restore it.
//
// This means context tracking is *kind-of* manual. If we receive a callback in native code
// - In Rust, call jsValue.with_async_context_if_needed(); which returns another JSValue. Store that and
//   then run .$call() on it later.
// - In C++, call AsyncContextFrame::withAsyncContextIfNeeded(jsValue). Then to call it,
//   use AsyncContextFrame:: call(...) instead of JSC:: call.
//
// The above functions will return the same JSFunction if the context is empty, and there are many
// other checks to ensure that AsyncLocalStorage has virtually no impact on performance when not in
// use. But the nature of this approach makes the implementation *itself* very low-impact on performance.
//
// AsyncContextData uses native key/value pair arrays. Materialized internal
// frames also support arbitrary Map keys and explicit Map continuation values.
//
const setAsyncHooksEnabled = $newCppFunction("NodeAsyncHooks.cpp", "jsSetAsyncHooksEnabled", 1);
const cleanupLater = $newCppFunction("NodeAsyncHooks.cpp", "jsCleanupLater", 0);
const { validateFunction, validateString, validateObject } = require("internal/validators");

// Only run during debug
function assertValidAsyncContextArray(array: unknown): array is ReadonlyArray<any> | undefined {
  // undefined is OK
  if (array === undefined || array === null) return true;
  // Otherwise, it must be an array
  $assert(
    Array.isArray(array),
    "AsyncContextData must be an array or undefined, got",
    Bun.inspect(array, { depth: 1 }),
  );
  // the array has to be even
  $assert(array.length % 2 === 0, "AsyncContextData should be even-length, got", Bun.inspect(array, { depth: 1 }));
  // Materialized internal frames also use the native pair representation.
  // Map keys can be arbitrary, and explicit empty frames are valid contexts.
  return true;
}

// Only run during debug
function debugFormatContextValue(value: ReadonlyArray<any> | undefined) {
  if (value === undefined || value === null) return String(value);
  if (!Array.isArray(value)) return Bun.inspect(value, { depth: 0 });
  let str = "{\n";
  for (var i = 0; i < value.length; i += 2) {
    str += `  ${value[i]?.__id__}: typeof = ${typeof value[i + 1]}\n`;
  }
  str += "}";
  return str;
}

function get(): ReadonlyArray<any> | undefined {
  $debug("get", debugFormatContextValue($getInternalField($asyncContext, 0)));
  return require("internal/async_context_frame").getContext();
}

function set(contextValue: ReadonlyArray<any> | undefined) {
  const Frame = require("internal/async_context_frame");
  Frame.setContext(contextValue);
  $assert(assertValidAsyncContextArray($getInternalField($asyncContext, 0)));
  $debug("set", debugFormatContextValue(contextValue));
}

// Explicit Maps are valid native continuation values. Storage updates clone
// their entries while retaining the original object for scope restoration.
function cloneContext(context) {
  if (!context) return [];
  if (Array.isArray(context)) return context.slice();
  const result = [];
  for (const [key, value] of context) result.push(key, value);
  return result;
}

class AsyncLocalStorage {
  #disabled = false;

  constructor() {
    setAsyncHooksEnabled(true);

    // In debug mode assign every AsyncLocalStorage a unique ID
    if (IS_BUN_DEVELOPMENT) {
      const uid = Math.random().toString(36).slice(2, 8);
      const source = require("bun:jsc").callerSourceOrigin();

      (this as any).__id__ = uid + "@" + require("node:path").basename(source);

      $debug("new AsyncLocalStorage uid=", (this as any).__id__, source);
    }
  }

  static bind(fn, ...args: any) {
    validateFunction(fn);
    const bound = AsyncResource.bind(fn);
    return args.length ? bound.bind(undefined, ...args) : bound;
  }

  static snapshot() {
    return AsyncLocalStorage.bind((fn, ...args) => fn(...args));
  }

  enterWith(store) {
    cleanupLater();
    // we must renable it when asyncLocalStorage.enterWith() is called https://nodejs.org/api/async_context.html#asynclocalstoragedisable
    this.#disabled = false;
    var context = get();
    if (context && !Array.isArray(context)) context = cloneContext(context);
    if (!context) {
      set([this, store]);
      return;
    }
    var { length } = context;
    $assert(length > 0);
    $assert(length % 2 === 0);
    for (var i = 0; i < length; i += 2) {
      if (context[i] === this) {
        $assert(length > i + 1);
        const clone = context.slice();
        clone[i + 1] = store;
        set(clone);
        return;
      }
    }
    set(context.concat(this, store));
    $assert(this.getStore() === store);
  }

  exit(callback, ...args) {
    validateFunction(callback, "callback");
    if (this.#disabled) return callback.$apply(null, args);
    const previous = get();
    const outside = cloneContext(previous);
    const index = outside.indexOf(this);
    if (index >= 0) outside.splice(index, 2);
    this.#disabled = true;
    set(outside.length ? outside : undefined);
    try {
      return callback.$apply(null, args);
    } finally {
      this.#disabled = false;
      set(previous);
    }
  }

  run(store_value, callback, ...args) {
    validateFunction(callback, "callback");
    const previous = get();
    this.#disabled = false;
    const context = cloneContext(previous);
    const index = context.indexOf(this);
    if (index >= 0) {
      context[index + 1] = store_value;
    } else {
      context.push(this, store_value);
    }
    set(context);
    try {
      return callback.$apply(null, args);
    } finally {
      // The callback may replace or remove the active context. Restore the
      // actual outer snapshot rather than indexing the callback's final array.
      set(previous);
    }
  }

  disable() {
    $debug("disable " + (this as any).__id__);
    // In this case, we actually do want to mutate the context state
    if (this.#disabled) return;
    this.#disabled = true;
    var context = get() as any[];
    if (context) {
      var { length } = context;
      for (var i = 0; i < length; i += 2) {
        if (context[i] === this) {
          // Retire the entry in the materialized view too, preserving live
          // Map iterators alongside the native continuation snapshot.
          require("internal/async_context_frame").current().disable(this);
          set(context.length ? context : undefined);
          break;
        }
      }
    }
  }

  getStore() {
    $debug("getStore " + (this as any).__id__);
    // disabled AsyncLocalStorage always returns undefined https://nodejs.org/api/async_context.html#asynclocalstoragedisable
    if (this.#disabled) return;
    var context = get();
    if (!context) return;
    if (!Array.isArray(context)) return context.get(this);
    var { length } = context;
    for (var i = 0; i < length; i += 2) {
      if (context[i] === this) return context[i + 1];
    }
  }

  // Node.js internal function. In Bun's implementation, calling this is not
  // observable from outside the AsyncLocalStorage implementation.
  _enable() {}

  // Node.js internal function. In Bun's implementation, calling this is not
  // observable from outside the AsyncLocalStorage implementation.
  _propagate(_resource, _triggerResource, _type) {}
}

if (IS_BUN_DEVELOPMENT) {
  AsyncLocalStorage.prototype[Bun.inspect.custom] = function (depth, options) {
    if (depth < 0) return `AsyncLocalStorage { ${Bun.inspect((this as any).__id__, options)} }`;
    return `AsyncLocalStorage { [${options.stylize("debug id", "special")}]: ${Bun.inspect(
      (this as any).__id__,
      options,
    )} }`;
  };
}

let resourceDestroyRegistry;
class AsyncResource {
  type;
  #snapshot;
  #asyncId;
  #triggerAsyncId;
  #destroyState;

  constructor(type, opts?) {
    validateString(type, "type");

    const bridge = require("internal/async_hooks_tick");
    const requestedTrigger = typeof opts === "number" ? opts : opts?.triggerAsyncId;
    const trigger = requestedTrigger === undefined ? bridge.executionAsyncId() : requestedTrigger;
    if (!Number.isSafeInteger(trigger) || trigger < -1) throw $ERR_INVALID_ASYNC_ID("triggerAsyncId", trigger);
    if (require("internal/async_hooks").enabledHooksExist() && type.length === 0) throw $ERR_ASYNC_TYPE(type);

    setAsyncHooksEnabled(true);
    this.type = type;
    this.#snapshot = get();
    this.#asyncId = bridge.newAsyncId();
    this.#triggerAsyncId = trigger;
    this.#destroyState = { id: this.#asyncId, destroyed: false };
    if (!opts?.requireManualDestroy) {
      resourceDestroyRegistry ??= new FinalizationRegistry(state => {
        if (!state.destroyed) {
          state.destroyed = true;
          require("internal/async_hooks_tick").emitDestroy(state.id);
        }
      });
      resourceDestroyRegistry.register(this, this.#destroyState, this);
    }
    bridge.emitInit(this.#asyncId, type, trigger, this);
  }

  emitBefore() {
    return true;
  }

  emitAfter() {
    return true;
  }

  asyncId() { return this.#asyncId; }
  triggerAsyncId() { return this.#triggerAsyncId; }
  emitDestroy() {
    if (!this.#destroyState.destroyed) {
      this.#destroyState.destroyed = true;
      resourceDestroyRegistry?.unregister(this);
    }
    require("internal/async_hooks_tick").emitDestroy(this.#asyncId);
    return this;
  }

  runInAsyncScope(fn, thisArg, ...args) {
    validateFunction(fn, "fn");
    const bridge = require("internal/async_hooks_tick");
    const previousExecution = bridge.enterAsyncScope(this.#asyncId, this.#triggerAsyncId, this);
    const prev = get();
    set(this.#snapshot);
    try {
      bridge.emitBefore(this.#asyncId);
      return fn.$apply(thisArg, args);
    } finally {
      bridge.emitAfter(this.#asyncId);
      set(prev);
      bridge.leaveAsyncScope(previousExecution);
    }
  }

  bind(fn, thisArg) {
    validateFunction(fn, "fn");
    const resource = this;
    const useCallReceiver = thisArg === undefined;
    function bound(...args) {
      return resource.runInAsyncScope(fn, useCallReceiver ? this : thisArg, ...args);
    }
    Object.defineProperty(bound, "length", { value: fn.length, configurable: true });
    return bound;
  }

  static bind(fn, type, thisArg) {
    type = type || fn.name;
    return new AsyncResource(type || "bound-anonymous-fn").bind(fn, thisArg);
  }
}

// General Promise lifecycle hooks and several native IO producers remain incomplete.

function createWarning(message, isCreateHook?: boolean) {
  let warned = false;
  const wrapped = function (arg1?) {
    if (warned || (!Bun.env.BUN_FEATURE_FLAG_VERBOSE_WARNINGS && (warned = true))) return;

    const known_supported_modules = [
      // the following do not actually need async_hooks to work properly
      "zx/build/core.js",
      "datadog-core/src/storage/async_resource.js",
    ];
    const e = new Error().stack!;
    if (known_supported_modules.some(m => e.includes(m))) return;
    if (isCreateHook && arg1) {
      // this block is to specifically filter out react-server, which is often
      // times bundled into a framework or application. Their use defines three
      // handlers which are all TODO stubs. for more info see this comment:
      // https://github.com/oven-sh/bun/issues/13866#issuecomment-2397896065
      if (typeof arg1 === "object") {
        const { init, promiseResolve, destroy } = arg1;
        if (init && promiseResolve && destroy) {
          if (isEmptyFunction(init) && isEmptyFunction(destroy)) return;
        }
      }
    }

    warned = true;
    console.warn("[bun] Warning:", message);
  };
  return wrapped;
}

function isEmptyFunction(f: Function) {
  let str = f.toString();
  if (!str.startsWith("function()")) return false;
  str = str.slice("function()".length).trim();
  return /^{\s*}$/.test(str);
}

const createHookNotImpl = createWarning(
  "async_hooks promiseResolve and non-resource/non-TickObject lifecycle delivery remain incomplete.",
  true,
);

const kHookEnabled = Symbol("kHookEnabled");
function createHook(hook) {
  validateObject(hook, "hook");
  const { init, before, after, destroy, promiseResolve } = hook;
  if (init !== undefined && typeof init !== "function") throw $ERR_ASYNC_CALLBACK("hook.init");
  if (before !== undefined && typeof before !== "function") throw $ERR_ASYNC_CALLBACK("hook.before");
  if (after !== undefined && typeof after !== "function") throw $ERR_ASYNC_CALLBACK("hook.after");
  if (destroy !== undefined && typeof destroy !== "function") throw $ERR_ASYNC_CALLBACK("hook.destroy");
  if (promiseResolve !== undefined && typeof promiseResolve !== "function")
    throw $ERR_ASYNC_CALLBACK("hook.promiseResolve");

  const bridge = require("internal/async_hooks_tick");
  const registrations = [
    [bridge.tickInitHooks, init], [bridge.beforeHooks, before],
    [bridge.afterHooks, after], [bridge.destroyHooks, destroy],
  ].filter(([, callback]) => callback !== undefined).map(([hooks, callback]) => [hooks, (...args) => callback(...args)]);
  return {
    enable() {
      if (!this[kHookEnabled]) {
        this[kHookEnabled] = true;
        for (const [hooks, callback] of registrations) hooks.push(callback);
        require("internal/async_hooks").markHookEnabled();
        if (promiseResolve !== undefined) createHookNotImpl(hook);
      }
      return this;
    },
    disable() {
      if (this[kHookEnabled]) {
        this[kHookEnabled] = false;
        for (const [hooks, callback] of registrations) {
          const index = hooks.indexOf(callback);
          if (index !== -1) hooks.splice(index, 1);
        }
        require("internal/async_hooks").markHookDisabled();
      }
      return this;
    },
  };
}

function executionAsyncId() { return require("internal/async_hooks_tick").executionAsyncId(); }
function triggerAsyncId() { return require("internal/async_hooks_tick").triggerAsyncId(); }
function executionAsyncResource() { return require("internal/async_hooks_tick").executionAsyncResource(); }

const asyncWrapProviders = {
  NONE: 0,
  DIRHANDLE: 1,
  DNSCHANNEL: 2,
  ELDHISTOGRAM: 3,
  FILEHANDLE: 4,
  FILEHANDLECLOSEREQ: 5,
  FIXEDSIZEBLOBCOPY: 6,
  FSEVENTWRAP: 7,
  FSREQCALLBACK: 8,
  FSREQPROMISE: 9,
  GETADDRINFOREQWRAP: 10,
  GETNAMEINFOREQWRAP: 11,
  HEAPSNAPSHOT: 12,
  HTTP2SESSION: 13,
  HTTP2STREAM: 14,
  HTTP2PING: 15,
  HTTP2SETTINGS: 16,
  HTTPINCOMINGMESSAGE: 17,
  HTTPCLIENTREQUEST: 18,
  JSSTREAM: 19,
  JSUDPWRAP: 20,
  MESSAGEPORT: 21,
  PIPECONNECTWRAP: 22,
  PIPESERVERWRAP: 23,
  PIPEWRAP: 24,
  PROCESSWRAP: 25,
  PROMISE: 26,
  QUERYWRAP: 27,
  SHUTDOWNWRAP: 28,
  SIGNALWRAP: 29,
  STATWATCHER: 30,
  STREAMPIPE: 31,
  TCPCONNECTWRAP: 32,
  TCPSERVERWRAP: 33,
  TCPWRAP: 34,
  TTYWRAP: 35,
  UDPSENDWRAP: 36,
  UDPWRAP: 37,
  SIGINTWATCHDOG: 38,
  WORKER: 39,
  WORKERHEAPSNAPSHOT: 40,
  WRITEWRAP: 41,
  ZLIB: 42,
  CHECKPRIMEREQUEST: 43,
  PBKDF2REQUEST: 44,
  KEYPAIRGENREQUEST: 45,
  KEYGENREQUEST: 46,
  KEYEXPORTREQUEST: 47,
  CIPHERREQUEST: 48,
  DERIVEBITSREQUEST: 49,
  HASHREQUEST: 50,
  RANDOMBYTESREQUEST: 51,
  RANDOMPRIMEREQUEST: 52,
  SCRYPTREQUEST: 53,
  SIGNREQUEST: 54,
  TLSWRAP: 55,
  VERIFYREQUEST: 56,
  INSPECTORJSBINDING: 57,
};

export default {
  AsyncLocalStorage,
  createHook,
  executionAsyncId,
  triggerAsyncId,
  executionAsyncResource,
  asyncWrapProviders,
  AsyncResource,
};
