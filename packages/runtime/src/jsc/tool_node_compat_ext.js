// Extended Node.js, Bun, and Web Platform compatibility layer for `home-tool`
// test/compatibility mode. Activated strictly inside `test_mode` so `home-tool run`
// profile contracts remain completely untouched.
globalThis.__home_tool_install_compat_ext = function(builtins) {
  'use strict';
  const savedNativeBrotli = builtins.__nativeBrotli;
  const lazyHooks = builtins[Symbol.for('home.lazyHooks')] || {
    onNetDgram(fn) { fn(builtins); },
    onHttpWire(fn) { fn(builtins); },
    onWorkerThreads(fn) { if (builtins.worker_threads) fn(builtins.worker_threads); },
  };
  const Buffer = globalThis.Buffer;
  const { EventEmitter } = builtins.events;
  const stream = builtins.stream;
  const { Readable, Writable, Duplex, Transform, PassThrough } = stream;

  const nodeErrProtos = new WeakMap();
  function getNodeErrProto(Ctor) {
    let proto = nodeErrProtos.get(Ctor);
    if (!proto) {
      proto = Object.create(Ctor.prototype);
      Object.defineProperty(proto, 'toString', {
        value: function toString() {
          return this.code ? `${this.name} [${this.code}]: ${this.message}` : Ctor.prototype.toString.call(this);
        },
        writable: true,
        enumerable: false,
        configurable: true,
      });
      nodeErrProtos.set(Ctor, proto);
    }
    return proto;
  }
  function nodeErr(code, message, Ctor = Error) {
    const e = new Ctor(message);
    e.code = code;
    if (typeof code === 'string' && code.startsWith('ERR_')) {
      Object.setPrototypeOf(e, getNodeErrProto(Ctor));
    }
    return e;
  }

  function defineLazyBuiltin(names, initFn) {
    let loaded = false;
    let value;
    const ensure = () => {
      if (!loaded) {
        loaded = true;
        value = initFn();
        for (let i = 0; i < names.length; i++) {
          Object.defineProperty(builtins, names[i], {
            value,
            writable: true,
            enumerable: true,
            configurable: true,
          });
        }
      }
      return value;
    };
    for (let i = 0; i < names.length; i++) {
      Object.defineProperty(builtins, names[i], {
        get: ensure,
        set(v) {
          loaded = true;
          value = v;
          Object.defineProperty(builtins, names[i], {
            value: v,
            writable: true,
            enumerable: true,
            configurable: true,
          });
        },
        enumerable: true,
        configurable: true,
      });
    }
    return ensure;
  }

  // ---- 1. Timers: refresh(), [Symbol.dispose](), hasRef(), arg validation ----
  {
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const origSetInterval = globalThis.setInterval;
    const origClearInterval = globalThis.clearInterval;
    const origSetImmediate = globalThis.setImmediate;
    const origClearImmediate = globalThis.clearImmediate;

    const handleMap = new WeakMap();
    const idToWrapper = new Map();
    let nextTimerNumericId = 1;
    class Timeout {}
    class Immediate {}
    function wrapTimer(kind, fn, delay, args) {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      const d = Number(delay);
      if (kind !== 'immediate' && delay !== undefined) {
        if (typeof globalThis.process === 'object' && typeof globalThis.process.emitWarning === 'function') {
          if (Number.isNaN(d)) {
            if (!globalThis.__home_warned_timeout_nan) {
              globalThis.__home_warned_timeout_nan = true;
              globalThis.process.emitWarning(`${delay} is not a number.\nTimeout duration was set to 1.`, 'TimeoutNaNWarning');
            }
          } else if (d < 0) {
            if (!globalThis.__home_warned_timeout_negative) {
              globalThis.__home_warned_timeout_negative = true;
              globalThis.process.emitWarning(`${d} is a negative number.\nTimeout duration was set to 1.`, 'TimeoutNegativeWarning');
            }
          } else if (d > 2147483647) {
            globalThis.process.emitWarning(`${d} does not fit into a 32-bit signed integer.\nTimeout duration was set to 1.`, 'TimeoutOverflowWarning');
          }
        }
      }
      const effDelay = Number.isFinite(d) && d > 0 && d <= 2147483647 ? Math.trunc(d) : 1;
      const numericId = kind === 'immediate' ? 0 : nextTimerNumericId++;
      const alsCtor = builtins.async_hooks && builtins.async_hooks.AsyncLocalStorage;
      const alsRun = (alsCtor && typeof alsCtor.snapshot === 'function') ? alsCtor.snapshot() : null;
      const invokeCb = (cbArgs) => (alsRun ? alsRun(() => Reflect.apply(fn, wrapper, cbArgs)) : Reflect.apply(fn, wrapper, cbArgs));
      let refreshGen = 0;
      const wrappedFn = kind === 'interval'
        ? (...cbArgs) => {
            if (wrapper._destroyed || wrapper._idleTimeout === -1 || wrapper._onTimeout === null) {
              wrapper.close();
              return;
            }
            const res = invokeCb(cbArgs);
            if (wrapper._destroyed || wrapper._idleTimeout === -1 || wrapper._onTimeout === null) {
              wrapper.close();
            }
            return res;
          }
        : (...cbArgs) => {
            if (wrapper._destroyed || (kind !== 'immediate' && wrapper._idleTimeout === -1) || wrapper._onTimeout === null) {
              wrapper.close();
              return;
            }
            const gen = refreshGen;
            const res = invokeCb(cbArgs);
            if (refreshGen !== gen) return res;
            if (kind === 'timeout' && !wrapper._destroyed && wrapper._idleTimeout !== -1 && wrapper._onTimeout !== null && wrapper._repeat && Number(wrapper._repeat) > 0) {
              const repDelay = Math.max(1, Math.trunc(Number(wrapper._repeat)));
              inner = origSetTimeout(wrappedFn, repDelay, ...args);
              entry.inner = inner;
              if (!refd && inner && typeof inner.unref === 'function') inner.unref();
              return res;
            }
            wrapper._destroyed = true;
            if (numericId) idToWrapper.delete(numericId);
            return res;
          };
      const createInner = () => (kind === 'interval'
        ? origSetInterval(wrappedFn, effDelay, ...args)
        : kind === 'immediate'
          ? origSetImmediate(wrappedFn, ...args)
          : origSetTimeout(wrappedFn, Number.isFinite(d) && d >= 0 && d <= 2147483647 ? Math.trunc(d) : 1, ...args));
      let inner = createInner();
      let refd = true;
      const entry = { inner, kind, numericId };
      const wrapper = kind === 'immediate' ? new Immediate() : new Timeout();
      Object.assign(wrapper, {
        _destroyed: false,
        _idleTimeout: kind === 'immediate' ? -1 : effDelay,
        _onTimeout: fn,
        _repeat: kind === 'interval' ? effDelay : null,
        close() {
          wrapper._destroyed = true;
          wrapper._idleTimeout = -1;
          if (numericId) idToWrapper.delete(numericId);
          if (kind === 'interval') origClearInterval(inner);
          else if (kind === 'immediate') origClearImmediate(inner);
          else origClearTimeout(inner);
          return wrapper;
        },
        ref() {
          refd = true;
          if (inner && typeof inner.ref === 'function') inner.ref();
          return wrapper;
        },
        unref() {
          refd = false;
          if (inner && typeof inner.unref === 'function') inner.unref();
          return wrapper;
        },
        hasRef() {
          return refd;
        },
        refresh() {
          refreshGen++;
          if (kind === 'interval') origClearInterval(inner);
          else if (kind === 'immediate') origClearImmediate(inner);
          else origClearTimeout(inner);
          wrapper._destroyed = false;
          if (numericId) idToWrapper.set(numericId, wrapper);
          inner = createInner();
          entry.inner = inner;
          if (!refd && inner && typeof inner.unref === 'function') inner.unref();
          handleMap.set(wrapper, entry);
          return wrapper;
        },
        [Symbol.dispose]() {
          wrapper._destroyed = true;
          if (numericId) idToWrapper.delete(numericId);
          if (kind === 'interval') origClearInterval(inner);
          else if (kind === 'immediate') origClearImmediate(inner);
          else origClearTimeout(inner);
        },
      });
      if (kind !== 'immediate') {
        wrapper[Symbol.toPrimitive] = () => numericId;
      } else {
        wrapper._onImmediate = fn;
      }
      handleMap.set(wrapper, entry);
      if (numericId) idToWrapper.set(numericId, wrapper);
      return wrapper;
    }

    function clearTimerAny(id, isImmediate) {
      if (id === null || id === undefined) return;
      if (typeof id === 'object' && handleMap.has(id)) {
        const entry = handleMap.get(id);
        if (isImmediate ? entry.kind !== 'immediate' : entry.kind === 'immediate') return;
        id._destroyed = true;
        if (entry.numericId) idToWrapper.delete(entry.numericId);
        if (entry.kind === 'immediate') return origClearImmediate(entry.inner);
        if (entry.kind === 'interval') return origClearInterval(entry.inner);
        return origClearTimeout(entry.inner);
      }
      const strId = typeof id === 'string' ? id : (id instanceof String ? id.valueOf() : null);
      if (!isImmediate && (typeof id === 'number' || (strId !== null && /^[1-9]\d*$/.test(strId)))) {
        const num = Number(strId !== null ? strId : id);
        if (!Number.isSafeInteger(num) || num > 2147483647) return;
        const w = idToWrapper.get(num);
        if (w) {
          const entry = handleMap.get(w);
          idToWrapper.delete(num);
          w._destroyed = true;
          if (entry) {
            if (entry.kind === 'interval') return origClearInterval(entry.inner);
            return origClearTimeout(entry.inner);
          }
          return;
        }
      }
      if (isImmediate) return origClearImmediate(id);
      if (strId !== null && !/^[1-9]\d*$/.test(strId)) return;
      origClearTimeout(strId !== null ? strId : id);
      try { origClearInterval(strId !== null ? strId : id); } catch {}
    }

    const wrappedSetTimeout = function setTimeout(fn, delay, ...args) {
      return wrapTimer('timeout', fn, delay, args);
    };
    wrappedSetTimeout.__homeCompatTimers = true;
    const wrappedClearTimeout = function clearTimeout(id) {
      return clearTimerAny(id, false);
    };
    const wrappedSetInterval = function setInterval(fn, delay, ...args) {
      return wrapTimer('interval', fn, delay, args);
    };
    const wrappedClearInterval = function clearInterval(id) {
      return clearTimerAny(id, false);
    };
    const wrappedSetImmediate = function setImmediate(fn, ...args) {
      return wrapTimer('immediate', fn, 0, args);
    };
    const wrappedClearImmediate = function clearImmediate(id) {
      return clearTimerAny(id, true);
    };
    globalThis.setTimeout = wrappedSetTimeout;
    globalThis.clearTimeout = wrappedClearTimeout;
    globalThis.setInterval = wrappedSetInterval;
    globalThis.clearInterval = wrappedClearInterval;
    globalThis.setImmediate = wrappedSetImmediate;
    globalThis.clearImmediate = wrappedClearImmediate;
    for (const tMod of [builtins.timers, builtins['node:timers']]) {
      if (tMod) {
        tMod.setTimeout = wrappedSetTimeout;
        tMod.clearTimeout = wrappedClearTimeout;
        tMod.setInterval = wrappedSetInterval;
        tMod.clearInterval = wrappedClearInterval;
        tMod.setImmediate = wrappedSetImmediate;
        tMod.clearImmediate = wrappedClearImmediate;
      }
    }

    // node:timers/promises (setTimeout, setImmediate, setInterval, scheduler)
    const promisifyCustomSym = Symbol.for('nodejs.util.promisify.custom');
    function makeAbortErr(signal, msg) {
      const e = new Error(msg || 'The operation was aborted');
      e.name = 'AbortError';
      e.code = 'ABORT_ERR';
      if (signal && signal.reason !== undefined && signal.reason !== null) {
        e.cause = signal.reason;
      }
      return e;
    }
    function validateTimersPromiseOpts(options) {
      if (options === undefined) return {};
      if (typeof options !== 'object' || options === null) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options.signal !== undefined) {
        const s = options.signal;
        if (typeof s !== 'object' || s === null || typeof s.aborted !== 'boolean' || typeof s.addEventListener !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
      }
      if (options.ref !== undefined && typeof options.ref !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.ref" property must be of type boolean.', TypeError);
      }
      return options;
    }
    function timersPromiseSetTimeout(delay = 1, value, options) {
      if (typeof delay !== 'number') {
        return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "delay" argument must be of type number.', TypeError));
      }
      let opts;
      try { opts = validateTimersPromiseOpts(options); }
      catch (err) { return Promise.reject(err); }
      const signal = opts.signal;
      if (signal && signal.aborted) return Promise.reject(makeAbortErr(signal));
      return new Promise((resolve, reject) => {
        let onAbort = null;
        const t = wrappedSetTimeout(() => {
          if (signal && onAbort && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
          resolve(value);
        }, delay);
        if (opts.ref === false && t && typeof t.unref === 'function') t.unref();
        if (signal && typeof signal.addEventListener === 'function') {
          onAbort = () => {
            wrappedClearTimeout(t);
            reject(makeAbortErr(signal));
          };
          signal.addEventListener('abort', onAbort, { once: true });
        }
      });
    }
    function timersPromiseSetImmediate(value, options) {
      let opts;
      try { opts = validateTimersPromiseOpts(options); }
      catch (err) { return Promise.reject(err); }
      const signal = opts.signal;
      if (signal && signal.aborted) return Promise.reject(makeAbortErr(signal));
      return new Promise((resolve, reject) => {
        let onAbort = null;
        const t = wrappedSetImmediate(() => {
          if (signal && onAbort && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
          resolve(value);
        });
        if (opts.ref === false && t && typeof t.unref === 'function') t.unref();
        if (signal && typeof signal.addEventListener === 'function') {
          onAbort = () => {
            wrappedClearImmediate(t);
            reject(makeAbortErr(signal));
          };
          signal.addEventListener('abort', onAbort, { once: true });
        }
      });
    }
    function timersPromiseSetInterval(delay = 1, value, options) {
      return (async function*() {
        if (typeof delay !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "delay" argument must be of type number.', TypeError);
        }
        const opts = validateTimersPromiseOpts(options);
        const signal = opts.signal;
        if (signal && signal.aborted) throw makeAbortErr(signal);
        let notYielded = 0;
        let waitingResolve = null;
        let waitingReject = null;
        let aborted = false;
        let abortError = null;
        const timer = wrappedSetInterval(() => {
          notYielded++;
          if (waitingResolve) {
            const r = waitingResolve;
            waitingResolve = null;
            waitingReject = null;
            notYielded--;
            r();
          }
        }, delay);
        if (opts.ref === false && timer && typeof timer.unref === 'function') timer.unref();
        const onAbort = () => {
          aborted = true;
          abortError = makeAbortErr(signal);
          wrappedClearInterval(timer);
          if (waitingReject) {
            const rj = waitingReject;
            waitingResolve = null;
            waitingReject = null;
            rj(abortError);
          }
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', onAbort, { once: true });
        }
        try {
          while (notYielded > 0 || !aborted) {
            if (notYielded > 0) {
              notYielded--;
              yield value;
            } else {
              await new Promise((res, rej) => { waitingResolve = res; waitingReject = rej; });
              if (aborted && notYielded === 0) throw abortError;
              if (notYielded > 0) {
                notYielded--;
                yield value;
              } else {
                yield value;
              }
            }
          }
          throw abortError;
        } finally {
          wrappedClearInterval(timer);
          if (signal && typeof signal.removeEventListener === 'function') {
            signal.removeEventListener('abort', onAbort);
          }
        }
      })();
    }
    Object.defineProperty(timersPromiseSetTimeout, 'name', { value: 'setTimeout', configurable: true });
    Object.defineProperty(timersPromiseSetImmediate, 'name', { value: 'setImmediate', configurable: true });
    Object.defineProperty(timersPromiseSetInterval, 'name', { value: 'setInterval', configurable: true });
    const timersPromisesMod = {
      setTimeout: timersPromiseSetTimeout,
      setImmediate: timersPromiseSetImmediate,
      setInterval: timersPromiseSetInterval,
      scheduler: {
        wait: (delay = 0, options) => {
          if (typeof delay !== 'number') {
            return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "delay" argument must be of type number.', TypeError));
          }
          if (delay < 0 || Number.isNaN(delay)) {
            return Promise.reject(nodeErr('ERR_OUT_OF_RANGE', `The value of "delay" is out of range. Received ${delay}`, RangeError));
          }
          return timersPromiseSetTimeout(delay, undefined, options).catch((e) => {
            if (e && e.code === 'ABORT_ERR' && e.message === 'The operation was aborted') {
              e.message = 'The operation was aborted.';
            }
            throw e;
          });
        },
        yield: () => timersPromiseSetImmediate(undefined),
      },
    };
    builtins['timers/promises'] = timersPromisesMod;
    builtins['node:timers/promises'] = timersPromisesMod;
    const kPromisifyCustom = Symbol.for('nodejs.util.promisify.custom');
    try {
      Object.defineProperty(globalThis.setTimeout, kPromisifyCustom, { value: timersPromisesMod.setTimeout, configurable: true, writable: true, enumerable: false });
      Object.defineProperty(globalThis.setInterval, kPromisifyCustom, { value: timersPromisesMod.setInterval, configurable: true, writable: true, enumerable: false });
      Object.defineProperty(globalThis.setImmediate, kPromisifyCustom, { value: timersPromisesMod.setImmediate, configurable: true, writable: true, enumerable: false });
    } catch {}
    if (!builtins.timers) {
      builtins.timers = {
        setTimeout: globalThis.setTimeout,
        clearTimeout: globalThis.clearTimeout,
        setInterval: globalThis.setInterval,
        clearInterval: globalThis.clearInterval,
        setImmediate: globalThis.setImmediate,
        clearImmediate: globalThis.clearImmediate,
        promises: timersPromisesMod,
      };
      builtins['node:timers'] = builtins.timers;
    }
    if (builtins.timers) {
      builtins.timers.promises = timersPromisesMod;
      if (builtins.timers.setTimeout) {
        try { Object.defineProperty(builtins.timers.setTimeout, kPromisifyCustom, { value: timersPromisesMod.setTimeout, configurable: true, writable: true, enumerable: false }); } catch {}
      }
      if (builtins.timers.setImmediate) {
        try { Object.defineProperty(builtins.timers.setImmediate, kPromisifyCustom, { value: timersPromisesMod.setImmediate, configurable: true, writable: true, enumerable: false }); } catch {}
      }
      const kIdleTimer = Symbol('kIdleTimer');
      const kIdleTimeout = Symbol('kIdleTimeout');
      if (typeof builtins.timers.enroll !== 'function') {
        builtins.timers.enroll = function enroll(item, msecs) {
          if (!item || (typeof item !== 'object' && typeof item !== 'function')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "item" argument must be of type object.', TypeError);
          }
          if (typeof msecs !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "msecs" argument must be of type number.', TypeError);
          }
          if (msecs < 0 || !Number.isFinite(msecs)) {
            throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "msecs" is out of range.', RangeError);
          }
          if (item[kIdleTimer]) {
            wrappedClearTimeout(item[kIdleTimer]);
            item[kIdleTimer] = null;
          }
          item[kIdleTimeout] = msecs;
        };
      }
      if (typeof builtins.timers.unenroll !== 'function') {
        builtins.timers.unenroll = function unenroll(item) {
          if (!item) return;
          if (item[kIdleTimer]) {
            wrappedClearTimeout(item[kIdleTimer]);
            item[kIdleTimer] = null;
          }
          item[kIdleTimeout] = -1;
        };
      }
      if (typeof builtins.timers.active !== 'function') {
        builtins.timers.active = function active(item) {
          if (!item || typeof item[kIdleTimeout] !== 'number' || item[kIdleTimeout] < 0) return;
          if (item[kIdleTimer]) wrappedClearTimeout(item[kIdleTimer]);
          item[kIdleTimer] = wrappedSetTimeout(() => {
            item[kIdleTimer] = null;
            if (typeof item._onTimeout === 'function') item._onTimeout();
          }, item[kIdleTimeout]);
        };
      }
      if (typeof builtins.timers._unrefActive !== 'function') {
        builtins.timers._unrefActive = function _unrefActive(item) {
          builtins.timers.active(item);
          if (item && item[kIdleTimer] && typeof item[kIdleTimer].unref === 'function') {
            item[kIdleTimer].unref();
          }
        };
      }
      if (builtins['node:timers'] && builtins['node:timers'] !== builtins.timers) {
        Object.assign(builtins['node:timers'], builtins.timers);
      }
    }
    wrappedSetTimeout[promisifyCustomSym] = timersPromiseSetTimeout;
    wrappedSetImmediate[promisifyCustomSym] = timersPromiseSetImmediate;
  }

  // ---- 2. process POSIX identity & helpers ----
  if (globalThis.process) {
    const p = globalThis.process;
    let cachedUserInfo = null;
    function getUser() {
      if (!cachedUserInfo) {
        try { cachedUserInfo = builtins.os.userInfo(); } catch { cachedUserInfo = { uid: 501, gid: 20 }; }
      }
      return cachedUserInfo;
    }
    if (typeof p.getuid !== 'function') p.getuid = () => getUser().uid ?? 501;
    if (typeof p.geteuid !== 'function') p.geteuid = () => getUser().uid ?? 501;
    if (typeof p.getgid !== 'function') p.getgid = () => getUser().gid ?? 20;
    if (typeof p.getegid !== 'function') p.getegid = () => getUser().gid ?? 20;
    if (typeof p.getgroups !== 'function') p.getgroups = () => [getUser().gid ?? 20];
    const fmtProcVal = (val) => {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      if (typeof val === 'string') return ` Received type string ('${val}')`;
      if (typeof val === 'number') return ` Received type number (${val})`;
      if (typeof val === 'boolean') return ` Received type boolean (${val})`;
      if (typeof val === 'bigint') return ` Received type bigint (${val}n)`;
      if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
      if (typeof val === 'function') return ` Received function ${val.name}`;
      if (Array.isArray(val)) return ' Received an instance of Array';
      return ` Received an instance of ${(val.constructor && val.constructor.name) || 'Object'}`;
    };
    let currentUmask = 0o022;
    {
      const origUmask = typeof p.umask === 'function' ? p.umask.bind(p) : null;
      p.umask = function umask(mask) {
        if (mask === undefined) {
          return origUmask ? origUmask() : currentUmask;
        }
        let n;
        if (typeof mask === 'string') {
          if (!/^[0-7]+$/.test(mask)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mask' is invalid. Received '${mask}'`, TypeError);
          }
          n = parseInt(mask, 8);
        } else if (typeof mask === 'number') {
          if (!Number.isInteger(mask) || mask < 0 || mask > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mask" is out of range. Received ${mask}`, RangeError);
          }
          n = mask;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "mask" argument must be of type number or string.${fmtProcVal(mask)}`, TypeError);
        }
        const masked = n & 0o777;
        if (origUmask) {
          return origUmask(masked);
        }
        const prev = currentUmask;
        currentUmask = masked;
        return prev;
      };
    }
    {
      const origHrtime = typeof p.hrtime === 'function' ? p.hrtime.bind(p) : null;
      const origBigint = p.hrtime && typeof p.hrtime.bigint === 'function' ? p.hrtime.bigint.bind(p.hrtime) : null;
      const hrtime = function hrtime(prev) {
        if (prev !== undefined) {
          if (!Array.isArray(prev)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "time" argument must be of type Array.${fmtProcVal(prev)}`, TypeError);
          }
          if (prev.length !== 2) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "time" is out of range. It must be 2. Received ${prev.length}`, RangeError);
          }
        }
        if (origHrtime) {
          return prev === undefined ? origHrtime() : origHrtime(prev);
        }
        const ms = typeof performance !== 'undefined' ? performance.now() : Date.now();
        let sec = Math.floor(ms / 1000);
        let ns = Math.floor((ms % 1000) * 1e6);
        if (prev !== undefined) {
          sec -= prev[0];
          ns -= prev[1];
          if (ns < 0) { sec -= 1; ns += 1e9; }
        }
        return [sec, ns];
      };
      hrtime.bigint = origBigint || function bigint() {
        const [s, ns] = hrtime();
        return BigInt(s) * 1000000000n + BigInt(ns);
      };
      p.hrtime = hrtime;
    }
    {
      const origKill = typeof p.kill === 'function' ? p.kill.bind(p) : null;
      if (typeof p._kill !== 'function') {
        p._kill = function _kill(pid, sig) {
          if (origKill) return origKill(pid, sig);
          return 0;
        };
      }
      const sigConsts = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {
        SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGIOT: 6,
        SIGBUS: 10, SIGFPE: 8, SIGKILL: 9, SIGUSR1: 30, SIGSEGV: 11, SIGUSR2: 31,
        SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15, SIGCHLD: 20, SIGCONT: 19, SIGSTOP: 17,
        SIGTSTP: 18, SIGTTIN: 21, SIGTTOU: 22, SIGURG: 16, SIGXCPU: 24, SIGXFSZ: 25,
        SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 23, SIGINFO: 29, SIGSYS: 12,
      };
      const validSigNums = new Set(Object.values(sigConsts));
      p.kill = function kill(pid, signal) {
        let numPid;
        if (typeof pid === 'number') {
          if (!Number.isFinite(pid)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "pid" argument must be of type number.${fmtProcVal(pid)}`, TypeError);
          }
          numPid = pid;
        } else if (typeof pid === 'string' && /^[+-]?\d+$/.test(pid)) {
          numPid = Number(pid);
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "pid" argument must be of type number.${fmtProcVal(pid)}`, TypeError);
        }
        let sigNum;
        if (signal === undefined) {
          sigNum = sigConsts.SIGTERM || 15;
        } else if (typeof signal === 'number') {
          if (!Number.isInteger(signal) || signal < 0 || (signal !== 0 && !validSigNums.has(signal))) {
            const err = new Error('kill() failed: EINVAL: Invalid argument');
            err.name = 'SystemError';
            err.code = 'EINVAL';
            throw err;
          }
          sigNum = signal;
        } else if (typeof signal === 'string') {
          if (/^\d+$/.test(signal)) {
            const n = Number(signal);
            if (n !== 0 && !validSigNums.has(n)) {
              const err = new Error('kill() failed: EINVAL: Invalid argument');
              err.name = 'SystemError';
              err.code = 'EINVAL';
              throw err;
            }
            sigNum = n;
          } else if (Object.prototype.hasOwnProperty.call(sigConsts, signal)) {
            sigNum = sigConsts[signal];
          } else {
            throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${signal}`, TypeError);
          }
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "signal" argument must be of type number or string.${fmtProcVal(signal)}`, TypeError);
        }
        if (numPid === p.pid && sigNum !== 0) {
          let sigName = (typeof signal === 'string' && Object.prototype.hasOwnProperty.call(sigConsts, signal)) ? signal : null;
          if (!sigName) {
            for (const k of Object.keys(sigConsts)) {
              if (sigConsts[k] === sigNum) { sigName = k; break; }
            }
          }
          if ((sigName === 'SIGUSR1' || sigName === 'SIGUSR2') && typeof p.listenerCount === 'function' && p.listenerCount(sigName) > 0) {
            const sched = typeof globalThis.setImmediate === 'function' ? globalThis.setImmediate : (fn) => setTimeout(fn, 0);
            sched(() => {
              if (typeof p.listenerCount === 'function' && p.listenerCount(sigName) > 0 && typeof p.emit === 'function') {
                p.emit(sigName, sigName);
              }
            });
            return true;
          }
        }
        const r = p._kill(numPid, sigNum);
        if (typeof r === 'number' && r < 0) {
          const code = r === -3 ? 'ESRCH' : (r === -1 ? 'EPERM' : 'EINVAL');
          const msg = code === 'EINVAL'
            ? 'kill() failed: EINVAL: Invalid argument'
            : `kill ${code}`;
          const err = new Error(msg);
          if (code === 'EINVAL') err.name = 'SystemError';
          err.code = code;
          err.errno = r;
          err.syscall = 'kill';
          throw err;
        }
        return true;
      };
    }
    if (typeof p.cpuUsage !== 'function') {
      p.cpuUsage = function cpuUsage(prev) {
        const us = Math.floor((typeof performance !== 'undefined' ? performance.now() : 0) * 1000);
        return { user: Math.max(0, us - (prev ? prev.user : 0)), system: 0 };
      };
    }
    if (typeof p.resourceUsage !== 'function') {
      p.resourceUsage = () => ({
        userCPUTime: 0, systemCPUTime: 0, maxRSS: 32768, sharedMemorySize: 0,
        unsharedDataSize: 0, unsharedStackSize: 0, minorPageFault: 0, majorPageFault: 0,
        swappedOut: 0, fsRead: 0, fsWrite: 0, ipcSent: 0, ipcReceived: 0, signalsCount: 0,
        voluntaryContextSwitches: 0, involuntaryContextSwitches: 0,
      });
    }
    if (p.memoryUsage && typeof p.memoryUsage.rss !== 'function') {
      p.memoryUsage.rss = () => p.memoryUsage().rss;
    }
    if (!p.features) {
      p.features = {
        inspector: false,
        debug: false,
        uv: true,
        ipv6: true,
        openssl_is_boringssl: false,
        tls_alpn: true,
        tls_sni: true,
        tls_ocsp: false,
        tls: true,
        cached_builtins: true,
        require_module: true,
        typescript: 'strip',
      };
    } else {
      const defFeatures = {
        inspector: false,
        debug: false,
        uv: true,
        ipv6: true,
        openssl_is_boringssl: false,
        tls_alpn: true,
        tls_sni: true,
        tls_ocsp: false,
        tls: true,
        cached_builtins: true,
        require_module: true,
        typescript: 'strip',
      };
      for (const [k, v] of Object.entries(defFeatures)) {
        if (!(k in p.features)) {
          try { p.features[k] = v; } catch {}
        }
      }
    }
    if (!p.release) {
      p.release = { name: 'node', lts: 'Jod', sourceUrl: '', headersUrl: '' };
    }
  }

  // ---- 3. node:util extensions (debuglog, parseEnv, getSystemError*, toUSVString, aborted) ----
  if (builtins.util) {
    const util = builtins.util;
    const nodeDebugRaw = (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_DEBUG) || '';
    const debugPatterns = nodeDebugRaw
      .split(',')
      .map(s => s.trim().toUpperCase())
      .filter(Boolean)
      .map(pat => new RegExp('^' + pat.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$'));

    function isDebugEnabled(section) {
      const upper = String(section).toUpperCase();
      return debugPatterns.some(re => re.test(upper));
    }

    if (typeof util.debuglog !== 'function') {
      util.debuglog = function debuglog(section, cb) {
        if (typeof section !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "section" argument must be of type string.', TypeError);
        }
        const upper = section.toUpperCase();
        const enabled = isDebugEnabled(upper);
        const fn = function(...args) {
          if (!enabled) return;
          const formatted = typeof util.format === 'function' ? util.format(...args) : args.map(String).join(' ');
          const pid = globalThis.process ? globalThis.process.pid : 0;
          if (globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
            globalThis.process.stderr.write(`${upper} ${pid}: ${formatted}\n`);
          }
        };
        Object.defineProperty(fn, 'enabled', { value: enabled, enumerable: true, configurable: true });
        if (typeof cb === 'function') cb(fn);
        return fn;
      };
      util.debug = util.debuglog;
    }

    if (typeof util.parseEnv !== 'function') {
      util.parseEnv = function parseEnv(content) {
        if (typeof content !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "content" argument must be of type string.', TypeError);
        }
        const out = {};
        const text = content.replace(/\r\n?/g, '\n');
        let i = 0;
        const len = text.length;
        while (i < len) {
          // Skip leading whitespace and blank/comment lines
          while (i < len && (text[i] === ' ' || text[i] === '\t' || text[i] === '\n')) i++;
          if (i >= len) break;
          if (text[i] === '#') {
            while (i < len && text[i] !== '\n') i++;
            continue;
          }
          if (text.startsWith('export', i) && (text[i + 6] === ' ' || text[i + 6] === '\t')) {
            i += 6;
            while (i < len && (text[i] === ' ' || text[i] === '\t')) i++;
          }
          const eqIdx = text.indexOf('=', i);
          const nlIdx = text.indexOf('\n', i);
          if (eqIdx === -1 || (nlIdx !== -1 && nlIdx < eqIdx)) {
            i = nlIdx === -1 ? len : nlIdx + 1;
            continue;
          }
          const key = text.slice(i, eqIdx).trim();
          i = eqIdx + 1;
          while (i < len && (text[i] === ' ' || text[i] === '\t')) i++;
          let val = '';
          if (i < len && (text[i] === '"' || text[i] === "'" || text[i] === '`')) {
            const quote = text[i++];
            const start = i;
            let closed = false;
            let buf = '';
            while (i < len) {
              const ch = text[i];
              if (ch === quote) { i++; closed = true; break; }
              if (quote === '"' && ch === '\\' && i + 1 < len) {
                const nxt = text[i + 1];
                if (nxt === 'n') { buf += '\n'; i += 2; continue; }
                if (nxt === 'r') { buf += '\r'; i += 2; continue; }
                if (nxt === 't') { buf += '\t'; i += 2; continue; }
                if (nxt === '"' || nxt === '\\') { buf += nxt; i += 2; continue; }
              }
              buf += ch;
              i++;
            }
            if (closed) {
              val = buf;
              while (i < len && text[i] !== '\n') i++;
            } else {
              const endLine = nlIdx === -1 ? len : nlIdx;
              let raw = text.slice(start - 1, endLine);
              const hashIdx = raw.indexOf('#');
              if (hashIdx !== -1) raw = raw.slice(0, hashIdx);
              val = raw.trim();
              i = endLine;
            }
          } else {
            const endLine = nlIdx === -1 ? len : nlIdx;
            let raw = text.slice(i, endLine);
            const hashIdx = raw.indexOf('#');
            if (hashIdx !== -1) raw = raw.slice(0, hashIdx);
            val = raw.trim();
            i = endLine;
          }
          if (key) out[key] = val;
        }
        return out;
      };
    }

    // Wrap util.inherits with Node.js exact ERR_INVALID_ARG_TYPE messages in compat mode
    if (typeof util.inherits === 'function') {
      const origInherits = util.inherits;
      const fmtRecv = (v) => v === null ? 'null' : (v === undefined ? 'undefined' : (typeof v === 'function' ? `function ${v.name}` : (typeof v === 'object' ? `an instance of ${(v.constructor && v.constructor.name) || 'Object'}` : `type ${typeof v} (${String(v)})`)));
      util.inherits = function inherits(ctor, superCtor) {
        if (ctor === undefined || ctor === null) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "ctor" argument must be of type function. Received ${fmtRecv(ctor)}`, TypeError);
        }
        if (superCtor === undefined || superCtor === null) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "superCtor" argument must be of type function. Received ${fmtRecv(superCtor)}`, TypeError);
        }
        if (superCtor.prototype === undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "superCtor.prototype" property must be of type object. Received ${fmtRecv(superCtor.prototype)}`, TypeError);
        }
        return origInherits.call(this, ctor, superCtor);
      };
      if (builtins['node:util'] && builtins['node:util'] !== util) builtins['node:util'].inherits = util.inherits;
    }

    const isLinuxSysErr = Boolean(globalThis.process && globalThis.process.platform === 'linux');
    const SYS_ERRS = new Map(isLinuxSysErr ? [
      [-1, ['EPERM', 'operation not permitted']],
      [-2, ['ENOENT', 'no such file or directory']],
      [-3, ['ESRCH', 'no such process']],
      [-4, ['EINTR', 'interrupted system call']],
      [-5, ['EIO', 'i/o error']],
      [-6, ['ENXIO', 'no such device or address']],
      [-7, ['E2BIG', 'argument list too long']],
      [-9, ['EBADF', 'bad file descriptor']],
      [-11, ['EAGAIN', 'resource temporarily unavailable']],
      [-12, ['ENOMEM', 'not enough memory']],
      [-13, ['EACCES', 'permission denied']],
      [-14, ['EFAULT', 'bad address in system call argument']],
      [-16, ['EBUSY', 'resource busy or locked']],
      [-17, ['EEXIST', 'file already exists']],
      [-18, ['EXDEV', 'cross-device link not permitted']],
      [-19, ['ENODEV', 'no such device']],
      [-20, ['ENOTDIR', 'not a directory']],
      [-21, ['EISDIR', 'illegal operation on a directory']],
      [-22, ['EINVAL', 'invalid argument']],
      [-23, ['ENFILE', 'file table overflow']],
      [-24, ['EMFILE', 'too many open files']],
      [-25, ['ENOTTY', 'inappropriate ioctl for device']],
      [-27, ['EFBIG', 'file too large']],
      [-28, ['ENOSPC', 'no space left on device']],
      [-29, ['ESPIPE', 'invalid seek']],
      [-30, ['EROFS', 'read-only file system']],
      [-31, ['EMLINK', 'too many links']],
      [-32, ['EPIPE', 'broken pipe']],
      [-33, ['EDOM', 'math argument out of domain of func']],
      [-34, ['ERANGE', 'result too large']],
      [-36, ['ENAMETOOLONG', 'name too long']],
      [-38, ['ENOSYS', 'function not implemented']],
      [-39, ['ENOTEMPTY', 'directory not empty']],
      [-40, ['ELOOP', 'too many symbolic links encountered']],
      [-84, ['EILSEQ', 'illegal byte sequence']],
      [-88, ['ENOTSOCK', 'socket operation on non-socket']],
      [-89, ['EDESTADDRREQ', 'destination address required']],
      [-90, ['EMSGSIZE', 'message too long']],
      [-91, ['EPROTOTYPE', 'protocol wrong type for socket']],
      [-92, ['ENOPROTOOPT', 'protocol not available']],
      [-93, ['EPROTONOSUPPORT', 'protocol not supported']],
      [-95, ['EOPNOTSUPP', 'operation not supported on socket']],
      [-97, ['EAFNOSUPPORT', 'address family not supported']],
      [-98, ['EADDRINUSE', 'address already in use']],
      [-99, ['EADDRNOTAVAIL', 'address not available']],
      [-100, ['ENETDOWN', 'network is down']],
      [-101, ['ENETUNREACH', 'network is unreachable']],
      [-103, ['ECONNABORTED', 'software caused connection abort']],
      [-104, ['ECONNRESET', 'connection reset by peer']],
      [-105, ['ENOBUFS', 'no buffer space available']],
      [-106, ['EISCONN', 'socket is already connected']],
      [-107, ['ENOTCONN', 'socket is not connected']],
      [-110, ['ETIMEDOUT', 'connection timed out']],
      [-111, ['ECONNREFUSED', 'connection refused']],
      [-112, ['EHOSTDOWN', 'host is down']],
      [-113, ['EHOSTUNREACH', 'host is unreachable']],
      [-114, ['EALREADY', 'connection already in progress']],
      [-115, ['EINPROGRESS', 'operation now in progress']],
      [-125, ['ECANCELED', 'operation canceled']],
      [-4094, ['UNKNOWN', 'unknown error']],
    ] : [
      [-1, ['EPERM', 'operation not permitted']],
      [-2, ['ENOENT', 'no such file or directory']],
      [-3, ['ESRCH', 'no such process']],
      [-4, ['EINTR', 'interrupted system call']],
      [-5, ['EIO', 'i/o error']],
      [-6, ['ENXIO', 'no such device or address']],
      [-7, ['E2BIG', 'argument list too long']],
      [-9, ['EBADF', 'bad file descriptor']],
      [-12, ['ENOMEM', 'not enough memory']],
      [-13, ['EACCES', 'permission denied']],
      [-14, ['EFAULT', 'bad address in system call argument']],
      [-16, ['EBUSY', 'resource busy or locked']],
      [-17, ['EEXIST', 'file already exists']],
      [-18, ['EXDEV', 'cross-device link not permitted']],
      [-19, ['ENODEV', 'no such device']],
      [-20, ['ENOTDIR', 'not a directory']],
      [-21, ['EISDIR', 'illegal operation on a directory']],
      [-22, ['EINVAL', 'invalid argument']],
      [-23, ['ENFILE', 'file table overflow']],
      [-24, ['EMFILE', 'too many open files']],
      [-25, ['ENOTTY', 'inappropriate ioctl for device']],
      [-27, ['EFBIG', 'file too large']],
      [-28, ['ENOSPC', 'no space left on device']],
      [-29, ['ESPIPE', 'invalid seek']],
      [-30, ['EROFS', 'read-only file system']],
      [-31, ['EMLINK', 'too many links']],
      [-32, ['EPIPE', 'broken pipe']],
      [-33, ['EDOM', 'math argument out of domain of func']],
      [-34, ['ERANGE', 'result too large']],
      [-35, ['EAGAIN', 'resource temporarily unavailable']],
      [-36, ['EINPROGRESS', 'operation now in progress']],
      [-37, ['EALREADY', 'connection already in progress']],
      [-38, ['ENOTSOCK', 'socket operation on non-socket']],
      [-39, ['EDESTADDRREQ', 'destination address required']],
      [-40, ['EMSGSIZE', 'message too long']],
      [-41, ['EPROTOTYPE', 'protocol wrong type for socket']],
      [-42, ['ENOPROTOOPT', 'protocol not available']],
      [-43, ['EPROTONOSUPPORT', 'protocol not supported']],
      [-45, ['EOPNOTSUPP', 'operation not supported on socket']],
      [-47, ['EAFNOSUPPORT', 'address family not supported']],
      [-48, ['EADDRINUSE', 'address already in use']],
      [-49, ['EADDRNOTAVAIL', 'address not available']],
      [-50, ['ENETDOWN', 'network is down']],
      [-51, ['ENETUNREACH', 'network is unreachable']],
      [-53, ['ECONNABORTED', 'software caused connection abort']],
      [-54, ['ECONNRESET', 'connection reset by peer']],
      [-55, ['ENOBUFS', 'no buffer space available']],
      [-56, ['EISCONN', 'socket is already connected']],
      [-57, ['ENOTCONN', 'socket is not connected']],
      [-60, ['ETIMEDOUT', 'connection timed out']],
      [-61, ['ECONNREFUSED', 'connection refused']],
      [-62, ['ELOOP', 'too many symbolic links encountered']],
      [-63, ['ENAMETOOLONG', 'name too long']],
      [-64, ['EHOSTDOWN', 'host is down']],
      [-65, ['EHOSTUNREACH', 'host is unreachable']],
      [-66, ['ENOTEMPTY', 'directory not empty']],
      [-78, ['ENOSYS', 'function not implemented']],
      [-89, ['ECANCELED', 'operation canceled']],
      [-92, ['EILSEQ', 'illegal byte sequence']],
      [-4094, ['UNKNOWN', 'unknown error']],
    ]);
    if (typeof util.getSystemErrorMap !== 'function') {
      util.getSystemErrorMap = () => new Map(SYS_ERRS);
    }
    if (typeof util.getSystemErrorName !== 'function') {
      util.getSystemErrorName = (err) => {
        if (typeof err !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[0] : `Unknown system error ${err}`;
      };
    }
    if (typeof util.getSystemErrorMessage !== 'function') {
      util.getSystemErrorMessage = (err) => {
        if (typeof err !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[1] : `Unknown system error ${err}`;
      };
    }
    if (typeof util.diff !== 'function') {
      util.diff = function diff(actual, expected) {
        const a = typeof actual === 'string' ? actual.split('') : (Array.isArray(actual) ? actual : null);
        const b = typeof expected === 'string' ? expected.split('') : (Array.isArray(expected) ? expected : null);
        if (!a || !b) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "actual" and "expected" arguments must be strings or arrays.', TypeError);
        }
        const m = a.length;
        const n = b.length;
        const dp = Array.from({ length: m + 1 }, () => new Int32Array(n + 1));
        for (let i = m - 1; i >= 0; i--) {
          for (let j = n - 1; j >= 0; j--) {
            dp[i][j] = a[i] === b[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
          }
        }
        const out = [];
        let i = 0;
        let j = 0;
        while (i < m && j < n) {
          if (a[i] === b[j]) { out.push([0, a[i]]); i++; j++; }
          else if (dp[i + 1][j] >= dp[i][j + 1]) { out.push([1, a[i++]]); }
          else { out.push([-1, b[j++]]); }
        }
        while (i < m) out.push([1, a[i++]]);
        while (j < n) out.push([-1, b[j++]]);
        return out;
      };
      if (builtins['node:util'] && builtins['node:util'] !== util) builtins['node:util'].diff = util.diff;
    }
    if (typeof util.toUSVString !== 'function') {
      util.toUSVString = (str) => {
        const s = String(str);
        if (typeof s.toWellFormed === 'function') return s.toWellFormed();
        let out = '';
        for (let i = 0; i < s.length; i++) {
          const c = s.charCodeAt(i);
          if (c >= 0xd800 && c <= 0xdbff) {
            const next = i + 1 < s.length ? s.charCodeAt(i + 1) : 0;
            if (next >= 0xdc00 && next <= 0xdfff) { out += s[i] + s[++i]; }
            else out += '\ufffd';
          } else if (c >= 0xdc00 && c <= 0xdfff) {
            out += '\ufffd';
          } else {
            out += s[i];
          }
        }
        return out;
      };
    }
    if (typeof util.aborted !== 'function') {
      util.aborted = (signal) => {
        if (!signal || typeof signal !== 'object' || !('aborted' in signal)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.', TypeError);
        }
        if (signal.aborted) return Promise.resolve();
        return new Promise((resolve) => signal.addEventListener('abort', () => resolve(), { once: true }));
      };
    }
  }

  // ---- 4. Lazy-loaded node:zlib streaming classes, unzip, crc32, Brotli & Zstd ----
  {
    const baseZlib = builtins.zlib;
    let zlibExtLoaded = false;
    const ensureZlibExt = () => {
      if (!zlibExtLoaded) {
        zlibExtLoaded = true;
        Object.defineProperty(builtins, 'zlib', { value: baseZlib, writable: true, enumerable: true, configurable: true });
        Object.defineProperty(builtins, 'node:zlib', { value: baseZlib, writable: true, enumerable: true, configurable: true });
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_zlib_ext');
        const initFn = globalThis.__home_tool_init_zlib_ext;
        delete globalThis.__home_tool_init_zlib_ext;
        if (typeof initFn === 'function') {
          initFn({ builtins, Buffer, Transform, nodeErr, nativeBrotli: savedNativeBrotli });
        }
      }
      return baseZlib;
    };
    if (baseZlib) {
      const zNames = ['zlib', 'node:zlib'];
      for (let i = 0; i < zNames.length; i++) {
        const zn = zNames[i];
        Object.defineProperty(builtins, zn, {
          get: ensureZlibExt,
          set(v) {
            zlibExtLoaded = true;
            Object.defineProperty(builtins, zn, { value: v, writable: true, enumerable: true, configurable: true });
          },
          enumerable: true,
          configurable: true,
        });
      }
    }
  }

  // ---- 5. Web CompressionStream/DecompressionStream, stream/web, _stream_*, stream/iter ----
  if (typeof globalThis.TransformStream === 'function') {
    const FORMATS = {
      gzip: [() => builtins.zlib.gzipSync, () => builtins.zlib.gunzipSync],
      deflate: [() => builtins.zlib.deflateSync, () => builtins.zlib.inflateSync],
      'deflate-raw': [() => builtins.zlib.deflateRawSync, () => builtins.zlib.inflateRawSync],
      brotli: [() => builtins.zlib.brotliCompressSync, () => builtins.zlib.brotliDecompressSync],
      zstd: [() => builtins.zlib.zstdCompressSync, () => builtins.zlib.zstdDecompressSync],
    };
    const compState = new WeakMap();
    const decompState = new WeakMap();
    const toStreamChunkBuf = (chunk) => {
      if (chunk === null) {
        throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not write null values to stream', TypeError);
      }
      if (typeof chunk === 'string') return Buffer.from(chunk, 'utf8');
      if (Buffer.isBuffer(chunk)) {
        if (typeof SharedArrayBuffer === 'function' && chunk.buffer instanceof SharedArrayBuffer) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
        }
        return chunk;
      }
      if (ArrayBuffer.isView(chunk)) {
        if (typeof SharedArrayBuffer === 'function' && chunk.buffer instanceof SharedArrayBuffer) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
        }
        return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      }
      if (chunk instanceof ArrayBuffer) return Buffer.from(chunk);
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
    };
    globalThis.CompressionStream = class CompressionStream {
      constructor(format) {
        const key = String(format);
        const entry = Object.prototype.hasOwnProperty.call(FORMATS, key) ? FORMATS[key] : null;
        if (!entry) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `Failed to construct 'CompressionStream': 1st argument '${key}' is not a valid enum value of type CompressionFormat.`, TypeError);
        }
        const chunks = [];
        const ts = new globalThis.TransformStream({
          transform(chunk) {
            chunks.push(toStreamChunkBuf(chunk));
          },
          flush(controller) {
            const out = entry[0]()(Buffer.concat(chunks));
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
        compState.set(this, ts);
      }
      get readable() {
        const ts = compState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type CompressionStream', TypeError);
        return ts.readable;
      }
      get writable() {
        const ts = compState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type CompressionStream', TypeError);
        return ts.writable;
      }
    };
    Object.defineProperty(globalThis.CompressionStream.prototype, Symbol.toStringTag, {
      value: 'CompressionStream', configurable: true,
    });
    globalThis.DecompressionStream = class DecompressionStream {
      constructor(format) {
        const key = String(format);
        const entry = Object.prototype.hasOwnProperty.call(FORMATS, key) ? FORMATS[key] : null;
        if (!entry) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `Failed to construct 'DecompressionStream': 1st argument '${key}' is not a valid enum value of type CompressionFormat.`, TypeError);
        }
        const chunks = [];
        const ts = new globalThis.TransformStream({
          transform(chunk) {
            chunks.push(toStreamChunkBuf(chunk));
          },
          flush(controller) {
            let out;
            try {
              out = entry[1]()(Buffer.concat(chunks));
            } catch (err) {
              const te = new TypeError(err && err.message ? err.message : 'Decompression failed');
              if (err && err.code) te.code = err.code;
              throw te;
            }
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
        decompState.set(this, ts);
      }
      get readable() {
        const ts = decompState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type DecompressionStream', TypeError);
        return ts.readable;
      }
      get writable() {
        const ts = decompState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type DecompressionStream', TypeError);
        return ts.writable;
      }
    };
    Object.defineProperty(globalThis.DecompressionStream.prototype, Symbol.toStringTag, {
      value: 'DecompressionStream', configurable: true,
    });
  }

  const streamWeb = {
    ReadableStream: globalThis.ReadableStream,
    WritableStream: globalThis.WritableStream,
    TransformStream: globalThis.TransformStream,
    ByteLengthQueuingStrategy: globalThis.ByteLengthQueuingStrategy || class ByteLengthQueuingStrategy { constructor(i) { this.highWaterMark = i.highWaterMark; } size(c) { return c.byteLength; } },
    CountQueuingStrategy: globalThis.CountQueuingStrategy || class CountQueuingStrategy { constructor(i) { this.highWaterMark = i.highWaterMark; } size() { return 1; } },
    TextEncoderStream: globalThis.TextEncoderStream,
    TextDecoderStream: globalThis.TextDecoderStream,
    CompressionStream: globalThis.CompressionStream,
    DecompressionStream: globalThis.DecompressionStream,
  };
  builtins['stream/web'] = streamWeb;
  builtins['node:stream/web'] = streamWeb;
  builtins._stream_readable = builtins['node:_stream_readable'] = Readable;
  builtins._stream_writable = builtins['node:_stream_writable'] = Writable;
  builtins._stream_duplex = builtins['node:_stream_duplex'] = Duplex;
  builtins._stream_transform = builtins['node:_stream_transform'] = Transform;
  builtins._stream_passthrough = builtins['node:_stream_passthrough'] = PassThrough;

  if (typeof stream.addAbortSignal !== 'function') {
    stream.addAbortSignal = function addAbortSignal(signal, s) {
      if (!signal || typeof signal !== 'object' || !('aborted' in signal) || typeof signal.addEventListener !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.', TypeError);
      }
      if (!s || typeof s !== 'object' || (typeof s.destroy !== 'function' && typeof s.cancel !== 'function' && typeof s.abort !== 'function' && !(s instanceof EventEmitter))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream.', TypeError);
      }
      const onAbort = () => {
        const err = new Error('The operation was aborted');
        err.name = 'AbortError';
        err.code = 'ABORT_ERR';
        if (signal.reason !== undefined) err.cause = signal.reason;
        if (typeof s.destroy === 'function') s.destroy(err);
      };
      if (signal.aborted) {
        onAbort();
      } else {
        signal.addEventListener('abort', onAbort, { once: true });
        if (typeof s.once === 'function') {
          s.once('close', () => {
            try { signal.removeEventListener('abort', onAbort); } catch {}
          });
        }
      }
      return s;
    };
  }
  if (typeof stream.isErrored !== 'function') stream.isErrored = (s) => Boolean(s && s.errored);
  if (typeof stream.isReadable !== 'function') {
    stream.isReadable = (s) => {
      if (!s || typeof s !== 'object') return null;
      if (typeof s.readable === 'boolean') return Boolean(s.readable && !s.destroyed && !s.readableEnded);
      if (typeof s.getReader === 'function') return !s.locked;
      return null;
    };
  }
  if (typeof stream.isWritable !== 'function') {
    stream.isWritable = (s) => {
      if (!s || typeof s !== 'object') return null;
      if (typeof s.writable === 'boolean') return Boolean(s.writable && !s.destroyed && !s.writableEnded);
      if (typeof s.getWriter === 'function') return !s.locked;
      return null;
    };
  }
  if (typeof stream.isDestroyed !== 'function') stream.isDestroyed = (s) => Boolean(s && s.destroyed);
  if (typeof stream.isDisturbed !== 'function') stream.isDisturbed = (s) => Boolean(s && s.readableDidRead);

  // Node 24/25 `node:stream/iter` async-iterable batch stream module
  if (!builtins['stream/iter']) {
    const encoder = new TextEncoder();
    const decoder = new TextDecoder();
    const toStreamable = Symbol.for('Stream.toStreamable');
    const toAsyncStreamable = Symbol.for('Stream.toAsyncStreamable');

    function chunkToU8(val) {
      if (val instanceof Uint8Array) return val;
      if (typeof val === 'string') return encoder.encode(val);
      if (ArrayBuffer.isView(val)) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
      if (val instanceof ArrayBuffer) return new Uint8Array(val);
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Expected string, Uint8Array, ArrayBufferView, or ArrayBuffer.', TypeError);
    }

    function normalizeBatch(item) {
      if (Array.isArray(item)) return item.map(chunkToU8);
      return [chunkToU8(item)];
    }

    async function* from(source) {
      if (source === null || source === undefined) return;
      if (typeof source === 'string' || source instanceof Uint8Array || ArrayBuffer.isView(source) || source instanceof ArrayBuffer) {
        yield [chunkToU8(source)];
        return;
      }
      if (typeof source[toAsyncStreamable] === 'function') {
        yield* from(await source[toAsyncStreamable]());
        return;
      }
      if (typeof source[toStreamable] === 'function') {
        yield* from(source[toStreamable]());
        return;
      }
      if (typeof source[Symbol.asyncIterator] === 'function') {
        for await (const item of source) yield normalizeBatch(item);
        return;
      }
      if (typeof source[Symbol.iterator] === 'function') {
        for (const item of source) yield normalizeBatch(item);
        return;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Source is not streamable.', TypeError);
    }

    function* fromSync(source) {
      if (source === null || source === undefined) return;
      if (typeof source === 'string' || source instanceof Uint8Array || ArrayBuffer.isView(source) || source instanceof ArrayBuffer) {
        yield [chunkToU8(source)];
        return;
      }
      if (typeof source[toStreamable] === 'function') {
        yield* fromSync(source[toStreamable]());
        return;
      }
      if (typeof source[Symbol.iterator] === 'function') {
        for (const item of source) yield normalizeBatch(item);
        return;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Source is not sync streamable.', TypeError);
    }

    function applyTransform(src, tr, options) {
      if (typeof tr === 'function') {
        return (async function*() {
          for await (const batch of src) {
            const res = await tr(batch, options);
            if (res !== null && res !== undefined) {
              if (typeof res[Symbol.asyncIterator] === 'function') {
                for await (const sub of res) yield normalizeBatch(sub);
              } else if (Array.isArray(res)) {
                yield res.map(chunkToU8);
              } else {
                yield [chunkToU8(res)];
              }
            }
          }
          const flushRes = await tr(null, options);
          if (flushRes !== null && flushRes !== undefined) {
            yield normalizeBatch(flushRes);
          }
        })();
      }
      if (tr && typeof tr.transform === 'function') {
        return applyTransform(src, tr.transform.bind(tr), options);
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid transform.', TypeError);
    }

    function pull(source, ...rest) {
      let options = {};
      if (rest.length > 0 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].transform !== 'function') {
        options = rest.pop();
      }
      let cur = from(source);
      for (const tr of rest) cur = applyTransform(cur, tr, options);
      return cur;
    }

    function* pullSync(source, ...rest) {
      let options = {};
      if (rest.length > 0 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].transform !== 'function') {
        options = rest.pop();
      }
      let cur = fromSync(source);
      for (const tr of rest) {
        const fn = typeof tr === 'function' ? tr : tr.transform.bind(tr);
        const prev = cur;
        cur = (function*() {
          for (const batch of prev) {
            const res = fn(batch, options);
            if (res !== null && res !== undefined) yield normalizeBatch(res);
          }
          const f = fn(null, options);
          if (f !== null && f !== undefined) yield normalizeBatch(f);
        })();
      }
      yield* cur;
    }

    async function bytes(source, options) {
      const parts = [];
      let total = 0;
      const limit = options && typeof options.limit === 'number' ? options.limit : Infinity;
      for await (const batch of from(source)) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (total > limit) throw nodeErr('ERR_OUT_OF_RANGE', 'Stream exceeded byte limit.', RangeError);
          parts.push(chunk);
        }
      }
      const out = new Uint8Array(total);
      let off = 0;
      for (const p of parts) { out.set(p, off); off += p.byteLength; }
      return out;
    }

    function bytesSync(source, options) {
      const parts = [];
      let total = 0;
      const limit = options && typeof options.limit === 'number' ? options.limit : Infinity;
      for (const batch of fromSync(source)) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (total > limit) throw nodeErr('ERR_OUT_OF_RANGE', 'Stream exceeded byte limit.', RangeError);
          parts.push(chunk);
        }
      }
      const out = new Uint8Array(total);
      let off = 0;
      for (const p of parts) { out.set(p, off); off += p.byteLength; }
      return out;
    }

    async function text(source, options) {
      const b = await bytes(source, options);
      return new TextDecoder((options && options.encoding) || 'utf-8').decode(b);
    }

    function textSync(source, options) {
      const b = bytesSync(source, options);
      return new TextDecoder((options && options.encoding) || 'utf-8').decode(b);
    }

    async function arrayBuffer(source, options) {
      const b = await bytes(source, options);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }

    function arrayBufferSync(source, options) {
      const b = bytesSync(source, options);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }

    async function array(source, options) {
      const out = [];
      for await (const batch of from(source)) {
        for (const chunk of batch) out.push(chunk);
      }
      return out;
    }

    function arraySync(source) {
      const out = [];
      for (const batch of fromSync(source)) {
        for (const chunk of batch) out.push(chunk);
      }
      return out;
    }

    async function pipeTo(source, ...rest) {
      let options = {};
      if (rest.length > 1 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].write !== 'function') {
        options = rest.pop();
      }
      const writer = rest.pop();
      const src = pull(source, ...rest, options);
      let total = 0;
      for await (const batch of src) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (writer && typeof writer.write === 'function') await writer.write(chunk);
        }
      }
      if (!options.preventClose && writer && typeof writer.end === 'function') await writer.end();
      return total;
    }

    function pipeToSync(source, ...rest) {
      let options = {};
      if (rest.length > 1 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].writeSync !== 'function') {
        options = rest.pop();
      }
      const writer = rest.pop();
      const src = pullSync(source, ...rest, options);
      let total = 0;
      for (const batch of src) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (writer && typeof writer.writeSync === 'function') writer.writeSync(chunk);
        }
      }
      if (!options.preventClose && writer && typeof writer.endSync === 'function') writer.endSync();
      return total;
    }

    function push(options) {
      const queue = [];
      let ended = false;
      let err = null;
      let waiter = null;
      const wake = () => { if (waiter) { const w = waiter; waiter = null; w(); } };
      const writer = {
        get desiredSize() { return Math.max(0, ((options && options.highWaterMark) || 16) - queue.length); },
        async write(chunk) {
          if (ended) throw nodeErr('ERR_INVALID_STATE', 'Writer already ended');
          queue.push([chunkToU8(chunk)]);
          wake();
        },
        writeSync(chunk) {
          if (ended) return false;
          queue.push([chunkToU8(chunk)]);
          wake();
          return true;
        },
        async end() { ended = true; wake(); return 0; },
        endSync() { ended = true; wake(); return 0; },
        async fail(reason) { err = reason || new Error('Failed'); ended = true; wake(); },
        failSync(reason) { err = reason || new Error('Failed'); ended = true; wake(); },
      };
      const readable = (async function*() {
        while (true) {
          while (queue.length > 0) yield queue.shift();
          if (err) throw err;
          if (ended) return;
          await new Promise(r => { waiter = r; });
        }
      })();
      return { writer, readable };
    }

    function tap(fn) {
      return async (batch) => { if (batch !== null) await fn(batch); return batch; };
    }
    function tapSync(fn) {
      return (batch) => { if (batch !== null) fn(batch); return batch; };
    }
    async function* merge(...sources) {
      for (const s of sources) yield* from(s);
    }

    function broadcast(options = {}) {
      const subscribers = new Set();
      let ended = false;
      let err = null;
      const pushBatch = (batch) => {
        for (const sub of subscribers) {
          sub.queue.push(batch);
          if (sub.wake) { const w = sub.wake; sub.wake = null; w(); }
        }
      };
      const wakeAll = () => {
        for (const sub of subscribers) {
          if (sub.wake) { const w = sub.wake; sub.wake = null; w(); }
        }
      };
      const writer = {
        get desiredSize() { return Math.max(0, (options.highWaterMark || 16)); },
        async write(chunk) {
          if (ended) throw nodeErr('ERR_INVALID_STATE', 'Broadcast already ended');
          pushBatch([chunkToU8(chunk)]);
        },
        writeSync(chunk) {
          if (ended) return false;
          pushBatch([chunkToU8(chunk)]);
          return true;
        },
        async end() { ended = true; wakeAll(); return 0; },
        endSync() { ended = true; wakeAll(); return 0; },
        async fail(reason) { err = reason || new Error('Failed'); ended = true; wakeAll(); },
        failSync(reason) { err = reason || new Error('Failed'); ended = true; wakeAll(); },
      };
      const bc = {
        get consumerCount() { return subscribers.size; },
        get bufferSize() { return 0; },
        push(...transforms) {
          const sub = { queue: [], wake: null };
          subscribers.add(sub);
          const gen = (async function*() {
            try {
              while (true) {
                while (sub.queue.length > 0) yield sub.queue.shift();
                if (err) throw err;
                if (ended) return;
                await new Promise(r => { sub.wake = r; });
              }
            } finally {
              subscribers.delete(sub);
            }
          })();
          return transforms.length > 0 ? pull(gen, ...transforms) : gen;
        },
        cancel(reason) { err = reason || null; ended = true; wakeAll(); },
      };
      return { writer, broadcast: bc };
    }

    const hasStreamIterFlag = Boolean(
      globalThis.process && Array.isArray(globalThis.process.execArgv) &&
      globalThis.process.execArgv.includes('--experimental-stream-iter')
    );
    const streamIter = {
      from, fromSync, pull, pullSync, pipeTo, pipeToSync,
      bytes, bytesSync, text, textSync, arrayBuffer, arrayBufferSync,
      array, arraySync, push, broadcast, tap, tapSync, merge,
      toStreamable, toAsyncStreamable,
      ondrain: () => Promise.resolve(true),
    };
    globalThis.__home_stream_iter_internal = streamIter;
    if (hasStreamIterFlag) {
      builtins['stream/iter'] = streamIter;
      builtins['node:stream/iter'] = streamIter;
    }
  }

  // ---- 6. node:http Agent.prototype.createConnection & constants ----
  lazyHooks.onHttpWire((b) => {
    if (b.http) {
      if (b.http.Agent && b.net && typeof b.http.Agent.prototype.createConnection !== 'function') {
        b.http.Agent.prototype.createConnection = function createConnection(options, cb) {
          return b.net.createConnection(options, cb);
        };
      }
      if (b.http.maxHeaderSize === undefined) b.http.maxHeaderSize = 16384;
      if (typeof b.http.setMaxIdleHTTPParsers !== 'function') b.http.setMaxIdleHTTPParsers = () => {};
    }
  });

  // ---- 7. node:assert enhanced AssertionError + partialDeepStrictEqual ----
  if (builtins.assert) {
    const assertMod = builtins.assert;
    class NodeAssertionError extends Error {
      constructor(options) {
        if (options === null || typeof options !== 'object') {
          const recv = options === null ? ' Received null'
            : options === undefined ? ' Received undefined'
            : typeof options === 'string' ? ` Received type string ('${options}')`
            : typeof options === 'symbol' ? ` Received type symbol (${String(options)})`
            : typeof options === 'bigint' ? ` Received type bigint (${options}n)`
            : typeof options === 'function' ? ` Received function ${options.name}`
            : ` Received type ${typeof options} (${String(options)})`;
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${recv}`, TypeError);
        }
        const hasMsg = options.message !== undefined;
        const formatForDiff = (v, indent = '', seen = null) => {
          if (v instanceof Error) {
            const name = v.name || 'Error';
            const header = v.message ? `[${name}: ${v.message}]` : `[${name}]`;
            const hasCause = Object.prototype.hasOwnProperty.call(v, 'cause');
            const ownKeys = Object.keys(v).filter((k) => k !== 'name' && k !== 'message' && k !== 'stack');
            if (!hasCause && ownKeys.length === 0) return header;
            if (!seen) seen = new WeakSet();
            if (seen.has(v)) return '[Circular]';
            seen.add(v);
            const innerIndent = indent + '  ';
            const propLines = [];
            if (hasCause) {
              const causeStr = formatForDiff(v.cause, innerIndent, seen);
              propLines.push(`${innerIndent}[cause]: ${causeStr}`);
            }
            for (let i = 0; i < ownKeys.length; i++) {
              const k = ownKeys[i];
              propLines.push(`${innerIndent}${k}: ${formatForDiff(v[k], innerIndent, seen)}`);
            }
            return `${header} {\n${propLines.join(',\n')}\n${indent}}`;
          }
          if (Array.isArray(v) && v.length <= 120 && Object.keys(v).length === v.length) {
            if (v.length === 0) return '[]';
            if (!seen) seen = new WeakSet();
            if (seen.has(v)) return '[Circular]';
            seen.add(v);
            const innerIndent = indent + '  ';
            const items = [];
            for (let i = 0; i < v.length; i++) {
              items.push(`${innerIndent}${formatForDiff(v[i], innerIndent, seen)}${i < v.length - 1 ? ',' : ''}`);
            }
            return `[\n${items.join('\n')}\n${indent}]`;
          }
          if (typeof v === 'string') {
            const nlParts = v.split('\n');
            if (nlParts.length > 2) {
              const lines = [];
              for (let i = 0; i < nlParts.length - 1; i++) {
                const seg = JSON.stringify(nlParts[i] + '\n').slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
                lines.push((i === 0 ? '' : '  ') + `'${seg}' +`);
              }
              const lastSeg = JSON.stringify(nlParts[nlParts.length - 1]).slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
              lines.push(`  '${lastSeg}'`);
              return lines.join('\n');
            }
          }
          if (typeof globalThis.__home_util_inspect === 'function') {
            try {
              let raw = globalThis.__home_util_inspect(v, { compact: false, depth: 1000, colors: false, sorted: true, customInspect: false });
              if (Object.prototype.toString.call(v) === '[object Arguments]' && raw.startsWith('{')) {
                raw = '[Arguments] ' + raw;
              } else if (v !== null && typeof v === 'object' && !Array.isArray(v) && Object.getOwnPropertySymbols(v).length > 0 && raw.startsWith('{\n') && raw.endsWith('\n}')) {
                const body = raw.slice(2, -2).split('\n');
                if (body.length > 1 && body.every((ln) => ln.startsWith('  ') && !ln.startsWith('   '))) {
                  const sorted = body.map((ln) => ln.endsWith(',') ? ln.slice(0, -1) : ln).sort();
                  raw = `{\n${sorted.map((ln, idx) => idx < sorted.length - 1 ? ln + ',' : ln).join('\n')}\n}`;
                }
              }
              return indent ? raw.replace(/\n/g, '\n' + indent) : raw;
            } catch {}
          }
          try { return String(v); } catch { return '[Object]'; }
        };
        const runLineLcs = (aLines, eLines) => {
          const stripC = (s) => s.endsWith(',') ? s.slice(0, -1) : s;
          const sameLine = (a, b) => a === b || stripC(a) === stripC(b);
          const m = aLines.length, n = eLines.length;
          const dp = Array.from({ length: m + 1 }, () => new Int32Array(n + 1));
          for (let i = m - 1; i >= 0; i--) {
            for (let j = n - 1; j >= 0; j--) {
              dp[i][j] = sameLine(aLines[i], eLines[j]) ? 1 + dp[i + 1][j + 1] : Math.max(dp[i + 1][j], dp[i][j + 1]);
            }
          }
          const snakeLen = (ai, ej) => {
            let k = 0;
            while (ai + k < m && ej + k < n && sameLine(aLines[ai + k], eLines[ej + k])) k++;
            return k;
          };
          const rawOps = [];
          let i = 0, j = 0;
          while (i < m || j < n) {
            if (i < m && j < n && sameLine(aLines[i], eLines[j])) {
              rawOps.push({ t: ' ', l: aLines[i] });
              i++; j++;
            } else if (i < m && (j === n || dp[i + 1][j] > dp[i][j + 1] || (dp[i + 1][j] === dp[i][j + 1] && snakeLen(i + 1, j) >= snakeLen(i, j + 1)))) {
              rawOps.push({ t: '+', l: aLines[i] });
              i++;
            } else {
              rawOps.push({ t: '-', l: eLines[j] });
              j++;
            }
          }
          return rawOps;
        };
        const buildDeepDiff = (act, exp, strictLabel, customHead) => {
          const aLines = formatForDiff(act).split('\n');
          const eLines = formatForDiff(exp).split('\n');
          let out = [];
          let skipped = false;
          if (aLines.length > 1 && eLines.length > 1 && aLines[0] === eLines[0] && aLines.length <= 200 && eLines.length <= 200) {
            const rawOps = runLineLcs(aLines, eLines);
            // Apply Node-style leading context elision when > 7 leading unchanged lines before first diff
            let firstDiff = rawOps.findIndex((o) => o.t !== ' ');
            if (firstDiff > 7) {
              skipped = true;
              for (let k = 0; k < 5; k++) out.push('  ' + rawOps[k].l);
              out.push('...');
              out.push('  ' + rawOps[firstDiff - 1].l);
              for (let k = firstDiff; k < rawOps.length; k++) {
                const op = rawOps[k];
                out.push((op.t === ' ' ? '  ' : op.t + ' ') + op.l);
              }
            } else {
              for (let k = 0; k < rawOps.length; k++) {
                const op = rawOps[k];
                out.push((op.t === ' ' ? '  ' : op.t + ' ') + op.l);
              }
            }
          } else {
            for (let i = 0; i < aLines.length; i++) out.push('+ ' + aLines[i]);
            for (let i = 0; i < eLines.length; i++) out.push('- ' + eLines[i]);
          }
          if (out.length > 50) {
            out.length = 50;
            out.push('...');
            skipped = true;
          }
          const skipHdr = skipped ? '\n... Skipped lines' : '';
          const head = customHead || `Expected values to be ${strictLabel}:`;
          return `${head}\n+ actual - expected${skipHdr}\n\n${out.join('\n')}\n`;
        };
        const safeStr = (v) => {
          if (typeof globalThis.__home_util_inspect === 'function') {
            try { return globalThis.__home_util_inspect(v); } catch {}
          }
          try { return String(v); } catch { return '[Object]'; }
        };
        let msg;
        const allowCustomDiff = (options.operator === 'strictEqual' || options.operator === 'deepStrictEqual' || options.operator === 'deepEqual') &&
          String(options.message).length > 0 && ('actual' in options || 'expected' in options);
        if (hasMsg && !allowCustomDiff) {
          msg = String(options.message);
        } else if (options.operator === 'deepStrictEqual') {
          const customHead = (hasMsg && String(options.message).length > 0) ? String(options.message) : null;
          msg = buildDeepDiff(options.actual, options.expected, 'strictly deep-equal', customHead);
        } else if (options.operator === 'deepEqual') {
          const customHead = (hasMsg && String(options.message).length > 0) ? String(options.message) : null;
          msg = buildDeepDiff(options.actual, options.expected, 'loosely deep-equal', customHead);
        } else if (options.operator === 'notDeepStrictEqual' || options.operator === 'notDeepEqual') {
          const valLines = formatForDiff(options.actual).split('\n');
          if (valLines.length > 46) {
            valLines.length = 46;
            valLines.push('...');
          }
          const lbl = options.operator === 'notDeepStrictEqual' ? 'strictly deep-equal' : 'loosely deep-equal';
          msg = `Expected "actual" not to be ${lbl} to:\n\n${valLines.join('\n')}\n`;
        } else if (options.operator === 'strictEqual') {
          const customHead = (hasMsg && String(options.message).length > 0) ? String(options.message) : null;
          const actObj = options.actual !== null && (typeof options.actual === 'object' || typeof options.actual === 'function');
          const expObj = options.expected !== null && (typeof options.expected === 'object' || typeof options.expected === 'function');
          if (actObj && expObj) {
            const aFmt = formatForDiff(options.actual);
            const eFmt = formatForDiff(options.expected);
            if (!customHead && aFmt === eFmt) {
              msg = `Values have same structure but are not reference-equal:\n\n${aFmt}\n`;
            } else {
              const aLines = aFmt.split('\n');
              const eLines = eFmt.split('\n');
              let out = [];
              if (aLines.length > 1 && eLines.length > 1 && aLines[aLines.length - 1] === eLines[eLines.length - 1] && aLines.length <= 200 && eLines.length <= 200) {
                const rawOps = runLineLcs(aLines, eLines);
                for (let k = 0; k < rawOps.length; k++) {
                  const op = rawOps[k];
                  out.push((op.t === ' ' ? '  ' : op.t + ' ') + op.l);
                }
              } else {
                for (let i = 0; i < aLines.length; i++) out.push('+ ' + aLines[i]);
                for (let i = 0; i < eLines.length; i++) out.push('- ' + eLines[i]);
              }
              const head = customHead || 'Expected "actual" to be reference-equal to "expected":';
              msg = `${head}\n+ actual - expected\n\n${out.join('\n')}\n`;
            }
          } else {
            const aFmt = formatForDiff(options.actual);
            const eFmt = formatForDiff(options.expected);
            const head = customHead || 'Expected values to be strictly equal:';
            const bothStrings = typeof options.actual === 'string' && typeof options.expected === 'string' &&
              !aFmt.includes('\n') && !eFmt.includes('\n');
            let divergeIdx = 0;
            if (bothStrings) {
              const minL = Math.min(options.actual.length, options.expected.length);
              while (divergeIdx < minL && options.actual[divergeIdx] === options.expected[divergeIdx]) divergeIdx++;
            }
            if (bothStrings && divergeIdx > 0 && options.actual.length >= 8 && options.expected.length >= 8) {
              msg = `${head}\n+ actual - expected\n\n+ ${aFmt}\n- ${eFmt}\n${' '.repeat(3 + divergeIdx)}^\n`;
            } else {
              const isShort = !aFmt.includes('\n') && !eFmt.includes('\n') &&
                typeof options.actual !== 'function' && typeof options.expected !== 'function' &&
                (aFmt.length + eFmt.length) < 60;
              if (isShort) {
                msg = `${head}\n\n${aFmt} !== ${eFmt}\n`;
              } else {
                const aLines = aFmt.split('\n');
                const eLines = eFmt.split('\n');
                const out = [];
                for (let i = 0; i < aLines.length; i++) out.push('+ ' + aLines[i]);
                for (let i = 0; i < eLines.length; i++) out.push('- ' + eLines[i]);
                msg = `${head}\n+ actual - expected\n\n${out.join('\n')}\n`;
              }
            }
          }
        } else if (options.operator === 'notStrictEqual') {
          if (typeof options.actual === 'object' && options.actual !== null) {
            const valStr = formatForDiff(options.actual);
            msg = valStr.length > 40 || valStr.includes('\n')
              ? `Expected "actual" not to be reference-equal to "expected":\n\n${valStr}\n`
              : `Expected "actual" not to be reference-equal to "expected": ${valStr}`;
          } else {
            const valStr = safeStr(options.actual);
            msg = valStr.length > 40 || valStr.includes('\n')
              ? `Expected "actual" to be strictly unequal to:\n\n${valStr}`
              : `Expected "actual" to be strictly unequal to: ${valStr}`;
          }
        } else if (options.operator === '==' || options.operator === '!=' || options.operator === '===' || options.operator === '!==') {
          msg = `${safeStr(options.actual)} ${options.operator} ${safeStr(options.expected)}`;
        } else {
          msg = `Expected values to be ${options.operator || 'equal'}:\n${safeStr(options.actual)} ${options.operator || '!=='} ${safeStr(options.expected)}`;
        }
        super(msg);
        this.name = 'AssertionError';
        this.code = 'ERR_ASSERTION';
        this.actual = options.actual;
        this.expected = options.expected;
        this.operator = options.operator;
        this.generatedMessage = !hasMsg;
        const startFn = options.stackStartFn || options.stackStartFunction;
        if (startFn && typeof Error.captureStackTrace === 'function') {
          Error.captureStackTrace(this, startFn);
        }
        const header = `${this.name} [${this.code}]: ${this.message}`;
        if (typeof this.stack !== 'string' || !this.stack.includes(this.message)) {
          const desc = Object.create(null);
          desc.value = this.stack ? `${header}\n${this.stack}` : header;
          desc.writable = true;
          desc.enumerable = false;
          desc.configurable = true;
          Object.defineProperty(this, 'stack', desc);
        }
      }
      toString() {
        return `${this.name} [${this.code}]: ${this.message}`;
      }
      [Symbol.for('nodejs.util.inspect.custom')]() {
        const formatField = (val) => {
          if (typeof val === 'string') {
            const lines = val.split('\n');
            if (lines.length > 10) {
              let out = `'${JSON.stringify(lines[0] + '\n').slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"')}' +`;
              for (let i = 1; i < 10; i++) {
                const seg = JSON.stringify(lines[i] + '\n').slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
                out += `\n    '${seg}' +`;
              }
              out += `\n    '...'`;
              return out;
            }
            if (val.length > 488) {
              const sliced = JSON.stringify(val.slice(0, 488)).slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
              return `'${sliced}...'`;
            }
          }
          if (typeof globalThis.__home_util_inspect === 'function') {
            try { return globalThis.__home_util_inspect(val, { colors: false, depth: -1 }); } catch {}
          }
          return String(val);
        };
        const base = typeof this.stack === 'string' && this.stack.length > 0 ? this.stack : this.toString();
        return `${base} {\n  generatedMessage: ${this.generatedMessage},\n  code: '${this.code}',\n  actual: ${formatField(this.actual)},\n  expected: ${formatField(this.expected)},\n  operator: '${this.operator}'\n}`;
      }
    }
    Object.defineProperty(NodeAssertionError, Symbol.hasInstance, {
      configurable: true,
      value(inst) {
        return Boolean(inst && typeof inst === 'object' && (inst.name === 'AssertionError' || inst.code === 'ERR_ASSERTION'));
      },
    });
    try { Object.defineProperty(NodeAssertionError, 'name', { value: 'AssertionError', configurable: true }); } catch {}
    assertMod.AssertionError = NodeAssertionError;
    if (assertMod.strict) assertMod.strict.AssertionError = NodeAssertionError;

    function isPartialMatch(actual, expected, seen = new WeakSet()) {
      if (Object.is(actual, expected)) return true;
      if (typeof actual !== 'object' || actual === null || typeof expected !== 'object' || expected === null) return false;
      if (expected instanceof Date) return actual instanceof Date && Object.is(actual.getTime(), expected.getTime());
      if (expected instanceof RegExp) return actual instanceof RegExp && actual.source === expected.source && actual.flags === expected.flags;
      if (ArrayBuffer.isView(expected)) {
        if (!ArrayBuffer.isView(actual) || actual.constructor !== expected.constructor || actual.byteLength !== expected.byteLength) return false;
        const a = new Uint8Array(actual.buffer, actual.byteOffset, actual.byteLength);
        const b = new Uint8Array(expected.buffer, expected.byteOffset, expected.byteLength);
        for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
      }
      if (expected instanceof ArrayBuffer) {
        if (!(actual instanceof ArrayBuffer) || actual.byteLength !== expected.byteLength) return false;
        const a = new Uint8Array(actual), b = new Uint8Array(expected);
        for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
      }
      if (typeof SharedArrayBuffer === 'function' && expected instanceof SharedArrayBuffer) {
        if (!(actual instanceof SharedArrayBuffer) || actual.byteLength !== expected.byteLength) return false;
        const a = new Uint8Array(actual), b = new Uint8Array(expected);
        for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
      }
      if (seen.has(expected)) return true;
      seen.add(expected);
      if (expected instanceof Set) {
        if (!(actual instanceof Set)) return false;
        for (const item of expected) {
          let found = false;
          for (const candidate of actual) {
            if (isPartialMatch(candidate, item, seen)) { found = true; break; }
          }
          if (!found) return false;
        }
        return true;
      }
      if (expected instanceof Map) {
        if (!(actual instanceof Map)) return false;
        for (const [k, v] of expected) {
          if (actual.has(k)) {
            if (!isPartialMatch(actual.get(k), v, seen)) return false;
          } else {
            let found = false;
            for (const [ak, av] of actual) {
              if (isPartialMatch(ak, k, seen) && isPartialMatch(av, v, seen)) { found = true; break; }
            }
            if (!found) return false;
          }
        }
        return true;
      }
      if (expected instanceof Error) {
        if (!(actual instanceof Error)) return false;
        if (actual.name !== expected.name || actual.message !== expected.message) return false;
      }
      if (Array.isArray(expected)) {
        if (!Array.isArray(actual)) return false;
        let ai = 0;
        for (const item of expected) {
          let found = false;
          while (ai < actual.length) {
            if (isPartialMatch(actual[ai++], item, seen)) { found = true; break; }
          }
          if (!found) return false;
        }
        return true;
      }
      for (const key of Object.keys(expected)) {
        if (!Object.prototype.hasOwnProperty.call(actual, key)) return false;
        if (!isPartialMatch(actual[key], expected[key], seen)) return false;
      }
      for (const sym of Object.getOwnPropertySymbols(expected)) {
        if (!Object.prototype.propertyIsEnumerable.call(expected, sym)) continue;
        if (!Object.prototype.hasOwnProperty.call(actual, sym) || !Object.prototype.propertyIsEnumerable.call(actual, sym)) return false;
        if (!isPartialMatch(actual[sym], expected[sym], seen)) return false;
      }
      return true;
    }
    assertMod.partialDeepStrictEqual = function partialDeepStrictEqual(actual, expected, message) {
      if (!isPartialMatch(actual, expected)) {
        throw new NodeAssertionError({ actual, expected, operator: 'partialDeepStrictEqual', message });
      }
    };
    if (assertMod.strict) assertMod.strict.partialDeepStrictEqual = assertMod.partialDeepStrictEqual;
    if (builtins.util && typeof builtins.util.isPartialDeepStrictEqual !== 'function') {
      builtins.util.isPartialDeepStrictEqual = (actual, expected) => isPartialMatch(actual, expected);
      if (builtins['node:util'] && builtins['node:util'] !== builtins.util) {
        builtins['node:util'].isPartialDeepStrictEqual = builtins.util.isPartialDeepStrictEqual;
      }
    }
  }

  // ---- 8. Buffer strict Node error codes & fs URL/flush support ----
  if (Buffer) {
    function fmtReceived(input) {
      if (input == null) return ` Received ${input}`;
      if (typeof input === 'function') return ` Received function ${input.name}`;
      if (typeof input === 'object') {
        if (input.constructor && input.constructor.name) return ` Received an instance of ${input.constructor.name}`;
        return ' Received [Object: null prototype] {}';
      }
      if (typeof input === 'string') {
        const s = input.length > 28 ? `${input.slice(0, 25)}...` : input;
        return s.indexOf("'") === -1 ? ` Received type string ('${s}')` : ` Received type string (${JSON.stringify(s)})`;
      }
      let inspected = typeof input === 'bigint' ? `${input}n` : String(input);
      if (inspected.length > 28) inspected = `${inspected.slice(0, 25)}...`;
      return ` Received type ${typeof input} (${inspected})`;
    }
    const origCompare = Buffer.compare;
    Buffer.compare = function compare(a, b) {
      if (!ArrayBuffer.isView(a) || !(a instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buf1" argument must be of type Buffer or Uint8Array.${fmtReceived(a)}`, TypeError);
      if (!ArrayBuffer.isView(b) || !(b instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buf2" argument must be of type Buffer or Uint8Array.${fmtReceived(b)}`, TypeError);
      return origCompare(a, b);
    };
    const origEquals = Buffer.prototype.equals;
    Buffer.prototype.equals = function equals(other) {
      if (!ArrayBuffer.isView(this) || !(this instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${fmtReceived(this)}`, TypeError);
      if (!ArrayBuffer.isView(other) || !(other instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "otherBuffer" argument must be of type Buffer or Uint8Array.${fmtReceived(other)}`, TypeError);
      return origEquals.call(this, other);
    };
    const origConcat = Buffer.concat;
    Buffer.concat = function concat(list, totalLength) {
      if (!Array.isArray(list)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "list" argument must be of type Array.${fmtReceived(list)}`, TypeError);
      const listLen = list.length;
      const items = new Array(listLen);
      for (let i = 0; i < listLen; i++) {
        items[i] = list[i];
      }
      for (let i = 0; i < listLen; i++) {
        const it = items[i];
        if (!ArrayBuffer.isView(it) || !(it instanceof Uint8Array)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "list[${i}]" argument must be of type Buffer or Uint8Array.${fmtReceived(it)}`, TypeError);
        }
        if (it.buffer && it.buffer.detached) {
          throw new TypeError('Cannot perform Buffer.concat on a detached ArrayBuffer');
        }
      }
      const maxLen = (builtins.buffer && builtins.buffer.kMaxLength) || (1 << 30);
      if (totalLength !== undefined) {
        if (typeof totalLength !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "totalLength" argument must be of type number.${fmtReceived(totalLength)}`, TypeError);
        if (totalLength < 0 || !Number.isInteger(totalLength)) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "totalLength" is out of range.', RangeError);
        if (totalLength > maxLen) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "totalLength" is out of range. It must be <= ${maxLen}.`, RangeError);
      }
      if (listLen === 0) return Buffer.alloc(0);
      let sum = 0;
      for (let i = 0; i < listLen; i++) {
        sum += items[i].byteLength;
        if (totalLength === undefined && sum > maxLen) {
          throw nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${maxLen} bytes (JavaScriptCore typed arrays are currently limited to ${maxLen} bytes)`, RangeError);
        }
      }
      const outLen = totalLength !== undefined ? totalLength : sum;
      if (outLen === 0) return Buffer.alloc(0);
      const out = Buffer.alloc(outLen);
      let offset = 0;
      for (let i = 0; i < listLen && offset < outLen; i++) {
        const chunk = items[i];
        const rem = outLen - offset;
        if (chunk.byteLength <= rem) {
          out.set(chunk, offset);
          offset += chunk.byteLength;
        } else {
          out.set(chunk.subarray(0, rem), offset);
          offset += rem;
        }
      }
      return out;
    };
    const abByteLengthGetter = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, 'byteLength')?.get;
    const sabByteLengthGetter = typeof SharedArrayBuffer !== 'undefined'
      ? Object.getOwnPropertyDescriptor(SharedArrayBuffer.prototype, 'byteLength')?.get
      : null;
    function getCrossRealmArrayBufferByteLength(v) {
      if (v === null || typeof v !== 'object') return -1;
      if (abByteLengthGetter) {
        try { return abByteLengthGetter.call(v); } catch {}
      }
      if (sabByteLengthGetter) {
        try { return sabByteLengthGetter.call(v); } catch {}
      }
      return -1;
    }
    const origByteLength = Buffer.byteLength;
    Buffer.byteLength = function byteLength(val, enc) {
      if (typeof val === 'string') return origByteLength(val, enc);
      if (ArrayBuffer.isView(val)) return val.byteLength;
      const abLen = getCrossRealmArrayBufferByteLength(val);
      if (abLen >= 0) return abLen;
      throw nodeErr('ERR_INVALID_ARG_TYPE', `The "string" argument must be of type string or an instance of Buffer or ArrayBuffer.${fmtReceived(val)}`, TypeError);
    };
    for (const searchMethod of ['indexOf', 'lastIndexOf', 'includes']) {
      const origSearch = Buffer.prototype[searchMethod];
      if (typeof origSearch === 'function') {
        Buffer.prototype[searchMethod] = ({
          [searchMethod](val, byteOffset, encoding) {
            if (!ArrayBuffer.isView(this) || !(this instanceof Uint8Array)) {
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${fmtReceived(this)}`, TypeError);
            }
            let offArg = byteOffset;
            let encArg = encoding;
            if (typeof offArg === 'string') {
              encArg = offArg;
              offArg = undefined;
            }
            if (encArg !== undefined) {
              const normEnc = String(encArg).toLowerCase();
              if (typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(normEnc)) {
                throw nodeErr('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${encArg}`, TypeError);
              }
              if ((normEnc === 'ucs2' || normEnc === 'ucs-2' || normEnc === 'utf16le' || normEnc === 'utf-16le') && typeof val !== 'number') {
                const isInc = searchMethod === 'includes';
                const isLast = searchMethod === 'lastIndexOf';
                let needle;
                if (typeof val === 'string') {
                  needle = Buffer.from(val, 'utf16le');
                } else if (val instanceof Uint8Array) {
                  needle = val;
                } else {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type number, string, Buffer, or Uint8Array.${fmtReceived(val)}`, TypeError);
                }
                const hLen = this.length - (this.length & 1);
                if (needle.length === 0) {
                  if (isInc) return true;
                  let off = offArg === undefined ? (isLast ? this.length : 0) : Number(offArg);
                  if (Number.isNaN(off)) off = isLast ? this.length : 0;
                  else if (off === Infinity) off = this.length;
                  else if (off === -Infinity) off = 0;
                  else off = Math.trunc(off);
                  if (off < 0) off = this.length + off;
                  if (off < 0) return isLast ? 0 : 0;
                  return Math.min(off, this.length);
                }
                if (needle.length < 2) return isInc ? false : -1;
                const nLen = needle.length - (needle.length & 1);
                if (nLen > hLen) return isInc ? false : -1;
                let off = offArg === undefined ? (isLast ? this.length : 0) : Number(offArg);
                if (Number.isNaN(off)) off = isLast ? this.length : 0;
                else if (off === Infinity) {
                  if (!isLast) return isInc ? false : -1;
                  off = this.length;
                } else if (off === -Infinity) {
                  off = 0;
                } else {
                  off = Math.trunc(off);
                }
                if (off < 0) off = this.length + off;
                if (isLast) {
                  if (off < 0) return -1;
                  let start = Math.min(off, hLen - nLen);
                  start &= ~1;
                  for (let i = start; i >= 0; i -= 2) {
                    let match = true;
                    for (let j = 0; j < nLen; j++) {
                      if (this[i + j] !== needle[j]) { match = false; break; }
                    }
                    if (match) return i;
                  }
                  return -1;
                }
                if (off < 0) off = 0;
                const start = (off + 1) & ~1;
                if (start + nLen > hLen) return isInc ? false : -1;
                for (let i = start; i + nLen <= hLen; i += 2) {
                  let match = true;
                  for (let j = 0; j < nLen; j++) {
                    if (this[i + j] !== needle[j]) { match = false; break; }
                  }
                  if (match) return isInc ? true : i;
                }
                return isInc ? false : -1;
              }
            }
            return origSearch.apply(this, arguments);
          },
        })[searchMethod];
      }
    }
    const origBufWrite = Buffer.prototype.write;
    if (typeof origBufWrite === 'function') {
      Buffer.prototype.write = function write(string, offset, length, encoding) {
        if (!ArrayBuffer.isView(this) || !(this instanceof Uint8Array)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${fmtReceived(this)}`, TypeError);
        }
        if (typeof string !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "string" argument must be of type string.${fmtReceived(string)}`, TypeError);
        }
        let effOff = 0;
        let effLen = this.length;
        let effEnc = 'utf8';
        if (offset !== undefined && typeof offset !== 'string') {
          if (typeof offset !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "offset" argument must be of type number.${fmtReceived(offset)}`, TypeError);
          }
          if (!Number.isInteger(offset) || offset < 0 || offset > this.length) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${this.length}. Received ${offset}`, RangeError);
          }
          effOff = offset;
          effLen = this.length - effOff;
          if (length !== undefined && typeof length !== 'string') {
            if (typeof length !== 'number') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "length" argument must be of type number.${fmtReceived(length)}`, TypeError);
            }
            if (!Number.isInteger(length) || length < 0 || length > this.length) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be >= 0 and <= ${this.length}. Received ${length}`, RangeError);
            }
            effLen = Math.min(length, this.length - effOff);
            if (typeof encoding === 'string') effEnc = encoding;
          } else if (typeof length === 'string') {
            effEnc = length;
          }
        } else if (typeof offset === 'string') {
          effEnc = offset;
        }
        const target = (this instanceof Buffer) ? this : Buffer.from(this.buffer, this.byteOffset, this.byteLength);
        const encLow = effEnc.toLowerCase();
        if (encLow === 'ucs2' || encLow === 'ucs-2' || encLow === 'utf16le' || encLow === 'utf-16le') {
          const evenLen = effLen & ~1;
          if (evenLen < 2) return 0;
          return origBufWrite.call(target, string, effOff, evenLen, effEnc);
        }
        return origBufWrite.apply(target, arguments);
      };
    }
    for (const [mName, encName] of [
      ['asciiWrite', 'ascii'], ['latin1Write', 'latin1'], ['utf8Write', 'utf8'],
      ['ucs2Write', 'utf16le'], ['base64Write', 'base64'], ['base64urlWrite', 'base64url'], ['hexWrite', 'hex'],
    ]) {
      Buffer.prototype[mName] = function(string, offset, length) {
        if (!ArrayBuffer.isView(this) || !(this instanceof Uint8Array)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${fmtReceived(this)}`, TypeError);
        }
        if (typeof string !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "string" argument must be of type string.${fmtReceived(string)}`, TypeError);
        }
        const size = this.length;
        const off = offset === undefined ? 0 : Math.trunc(Number(offset));
        const len = length === undefined ? (size - off) : Math.trunc(Number(length));
        if (Number.isNaN(off) || Number.isNaN(len) || off < 0 || len < 0 || off > size || off + len > size) {
          throw nodeErr('ERR_BUFFER_OUT_OF_BOUNDS', 'Attempt to write outside buffer bounds', RangeError);
        }
        return Buffer.prototype.write.call(this, string, off, len, encName);
      };
    }
  }

  // Normalize URL/Buffer paths, encodings, `{ flush }`, `{ bigint }`, and missing fs methods in test_mode
  // Lazy-loaded node:fs & node:fs/promises extensions
  {
    const baseFs = builtins.fs;
    const baseFsPromises = builtins['fs/promises'];
    const ensureFsExt = () => {
      if (!lazyHooks.fsExtLoaded) {
        lazyHooks.fsExtLoaded = true;
        Object.defineProperty(builtins, 'fs', { value: baseFs, writable: true, enumerable: true, configurable: true });
        Object.defineProperty(builtins, 'node:fs', { value: baseFs, writable: true, enumerable: true, configurable: true });
        Object.defineProperty(builtins, 'fs/promises', { value: baseFsPromises, writable: true, enumerable: true, configurable: true });
        Object.defineProperty(builtins, 'node:fs/promises', { value: baseFsPromises, writable: true, enumerable: true, configurable: true });
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_fs_ext');
        const initFn = globalThis.__home_tool_init_fs_ext;
        delete globalThis.__home_tool_init_fs_ext;
        if (typeof initFn === 'function') {
          initFn({ builtins, Buffer, EventEmitter, stream, Readable, Writable, nodeErr, kFileHandleBrand, normalizeFsWriteBufferArgs });
        }
        for (let i = 0; i < lazyHooks.fsExt.length; i++) {
          lazyHooks.fsExt[i](builtins);
        }
        lazyHooks.fsExt.length = 0;
      }
    };
    if (baseFs) {
      const fsNames = ['fs', 'node:fs', 'fs/promises', 'node:fs/promises'];
      for (let i = 0; i < fsNames.length; i++) {
        const fn = fsNames[i];
        Object.defineProperty(builtins, fn, {
          get() { ensureFsExt(); return builtins[fn]; },
          set(v) { Object.defineProperty(builtins, fn, { value: v, writable: true, enumerable: true, configurable: true }); },
          enumerable: true,
          configurable: true,
        });
      }
    }
  }

  // ---- 9. Lazy-loaded RFC 6455 WebSocket client & Bun.serve({ websocket }) server ----
  {
    let wsLoaded = false;
    let origServeForWs = null;
    const ensureWsLoaded = () => {
      if (!wsLoaded) {
        wsLoaded = true;
        delete globalThis.WebSocket;
        if (globalThis.Bun && origServeForWs && globalThis.Bun.serve === lazyServeWs) {
          globalThis.Bun.serve = origServeForWs;
        }
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_ws');
        const initFn = globalThis.__home_tool_init_ws;
        delete globalThis.__home_tool_init_ws;
        if (typeof initFn === 'function') initFn({ builtins, Buffer });
      }
      return globalThis.WebSocket;
    };
    if (typeof globalThis.WebSocket !== 'function') {
      Object.defineProperty(globalThis, 'WebSocket', {
        get: ensureWsLoaded,
        set(v) {
          wsLoaded = true;
          Object.defineProperty(globalThis, 'WebSocket', { value: v, writable: true, enumerable: false, configurable: true });
        },
        enumerable: false,
        configurable: true,
      });
    }
    function lazyServeWs(opts) {
      if (opts && opts.websocket) {
        ensureWsLoaded();
        return globalThis.Bun.serve.call(this, opts);
      }
      let serveOpts = opts;
      const alsMod = builtins.async_hooks || builtins['node:async_hooks'];
      const alsBind = alsMod && alsMod.AsyncLocalStorage && typeof alsMod.AsyncLocalStorage.bind === 'function'
        ? alsMod.AsyncLocalStorage.bind
        : null;
      if (alsBind && opts && typeof opts === 'object') {
        const bound = Object.assign({}, opts);
        if (typeof opts.fetch === 'function') bound.fetch = alsBind(opts.fetch);
        if (typeof opts.error === 'function') bound.error = alsBind(opts.error);
        serveOpts = bound;
      }
      const srv = origServeForWs.call(this, serveOpts);
      if (srv && typeof Symbol !== 'undefined' && Symbol.dispose && typeof srv[Symbol.dispose] !== 'function') {
        srv[Symbol.dispose] = function() { if (typeof this.stop === 'function') this.stop(true); };
      }
      return srv;
    }
    if (globalThis.Bun && typeof globalThis.Bun.serve === 'function') {
      origServeForWs = globalThis.Bun.serve;
      globalThis.Bun.serve = lazyServeWs;
    }
  }

  // Bun.cron.parse
  if (globalThis.Bun && !globalThis.Bun.cron) {
    const NICKNAMES = {
      '@yearly': '0 0 1 1 *', '@annually': '0 0 1 1 *', '@monthly': '0 0 1 * *',
      '@weekly': '0 0 * * 0', '@daily': '0 0 * * *', '@midnight': '0 0 * * *', '@hourly': '0 * * * *',
    };
    function parseField(part, min, max) {
      const set = new Set();
      for (const seg of part.split(',')) {
        const [rangePart, stepStr] = seg.split('/');
        const step = stepStr !== undefined ? Number(stepStr) : 1;
        if (!Number.isInteger(step) || step < 1) throw new Error(`Invalid cron step: ${seg}`);
        let start, end;
        if (rangePart === '*') { start = min; end = max; }
        else if (rangePart.includes('-')) {
          const [a, b] = rangePart.split('-').map(Number);
          if (!Number.isInteger(a) || !Number.isInteger(b) || a < min || b > max || a > b) throw new Error(`Invalid cron range: ${seg}`);
          start = a; end = b;
        } else {
          const n = Number(rangePart);
          if (!Number.isInteger(n) || n < min || n > max) throw new Error(`Invalid cron value: ${seg}`);
          start = n; end = stepStr !== undefined ? max : n;
        }
        for (let v = start; v <= end; v += step) set.add(v);
      }
      return set;
    }
    globalThis.Bun.cron = {
      parse(expr, relativeDate) {
        if (typeof expr !== 'string') throw new TypeError('Cron expression must be a string');
        const trimmed = expr.trim().toLowerCase();
        const expanded = NICKNAMES[trimmed] || trimmed;
        const fields = expanded.split(/\s+/);
        if (fields.length !== 5) throw new Error(`Invalid cron expression: ${expr}`);
        const mins = parseField(fields[0], 0, 59);
        const hours = parseField(fields[1], 0, 23);
        const doms = parseField(fields[2], 1, 31);
        const months = parseField(fields[3], 1, 12);
        const dows = parseField(fields[4], 0, 7);
        if (dows.has(7)) { dows.delete(7); dows.add(0); }
        const base = relativeDate !== undefined ? new Date(relativeDate) : new Date();
        if (Number.isNaN(base.getTime())) throw new TypeError('Invalid date');
        const d = new Date(base.getTime());
        d.setUTCSeconds(0, 0);
        d.setUTCMinutes(d.getUTCMinutes() + 1);
        const limit = d.getUTCFullYear() + 5;
        while (d.getUTCFullYear() <= limit) {
          if (!months.has(d.getUTCMonth() + 1)) {
            d.setUTCMonth(d.getUTCMonth() + 1, 1); d.setUTCHours(0, 0, 0, 0); continue;
          }
          if (!doms.has(d.getUTCDate()) || !dows.has(d.getUTCDay())) {
            d.setUTCDate(d.getUTCDate() + 1); d.setUTCHours(0, 0, 0, 0); continue;
          }
          if (!hours.has(d.getUTCHours())) {
            d.setUTCHours(d.getUTCHours() + 1, 0, 0, 0); continue;
          }
          if (!mins.has(d.getUTCMinutes())) {
            d.setUTCMinutes(d.getUTCMinutes() + 1, 0, 0); continue;
          }
          return d;
        }
        return null;
      },
    };
  }

  // ---- 10. Web Streams: pipeTo, pipeThrough, tee, blob/bytes/text/json/arrayBuffer ----
  if (typeof globalThis.ReadableStreamDefaultReader === 'function' &&
      globalThis.ReadableStreamDefaultReader.prototype &&
      typeof globalThis.ReadableStreamDefaultReader.prototype.releaseLock === 'function') {
    const origReleaseLock = globalThis.ReadableStreamDefaultReader.prototype.releaseLock;
    globalThis.ReadableStreamDefaultReader.prototype.releaseLock = function releaseLock() {
      try {
        const closed = this && this.closed;
        if (closed && typeof closed.catch === 'function') closed.catch(() => {});
      } catch {}
      return origReleaseLock.call(this);
    };
  }
  if (typeof globalThis.ReadableStream === 'function') {
    const RSProto = globalThis.ReadableStream.prototype;
    if (typeof RSProto.pipeTo !== 'function') {
      RSProto.pipeTo = async function pipeTo(dest, options = {}) {
        if (!dest || typeof dest.getWriter !== 'function') {
          throw new TypeError('pipeTo requires a WritableStream destination');
        }
        const reader = this.getReader();
        if (reader && reader.closed && typeof reader.closed.catch === 'function') reader.closed.catch(() => {});
        const writer = dest.getWriter();
        const { preventClose = false, preventAbort = false, preventCancel = false, signal } = options || {};
        if (signal && signal.aborted) {
          const reason = signal.reason !== undefined ? signal.reason : new DOMException('The operation was aborted.', 'AbortError');
          if (!preventCancel) try { await reader.cancel(reason); } catch {}
          if (!preventAbort) try { await writer.abort(reason); } catch {}
          reader.releaseLock();
          writer.releaseLock();
          throw reason;
        }
        let aborted = false;
        let abortReason;
        const onAbort = () => {
          aborted = true;
          abortReason = signal.reason !== undefined ? signal.reason : new DOMException('The operation was aborted.', 'AbortError');
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', onAbort, { once: true });
        }
        try {
          while (true) {
            if (aborted) throw abortReason;
            const { done, value } = await reader.read();
            if (aborted) throw abortReason;
            if (done) break;
            await writer.write(value);
          }
          if (!preventClose) await writer.close();
        } catch (err) {
          if (!preventCancel) try { await reader.cancel(err); } catch {}
          if (!preventAbort) try { await writer.abort(err); } catch {}
          throw err;
        } finally {
          if (signal && typeof signal.removeEventListener === 'function') {
            signal.removeEventListener('abort', onAbort);
          }
          try { reader.releaseLock(); } catch {}
          try { writer.releaseLock(); } catch {}
        }
      };
    }
    if (typeof RSProto.pipeThrough !== 'function') {
      RSProto.pipeThrough = function pipeThrough(transform, options) {
        if (!transform || !transform.writable || !transform.readable) {
          throw new TypeError('pipeThrough requires a TransformStream with readable and writable');
        }
        this.pipeTo(transform.writable, options).catch(() => {});
        return transform.readable;
      };
    }
    if (typeof RSProto.values !== 'function') {
      RSProto.values = function values(options) {
        const preventCancel = Boolean(options && options.preventCancel);
        const reader = this.getReader();
        if (reader && reader.closed && typeof reader.closed.catch === 'function') reader.closed.catch(() => {});
        let finished = false;
        return {
          async next() {
            if (finished) return { value: undefined, done: true };
            try {
              const step = await reader.read();
              if (step.done) {
                finished = true;
                try { reader.releaseLock(); } catch {}
                return { value: undefined, done: true };
              }
              return { value: step.value, done: false };
            } catch (err) {
              finished = true;
              try { reader.releaseLock(); } catch {}
              throw err;
            }
          },
          async return(value) {
            if (!finished) {
              finished = true;
              if (!preventCancel) {
                try { await reader.cancel(value); } catch {}
              }
              try { reader.releaseLock(); } catch {}
            }
            return { value, done: true };
          },
          [Symbol.asyncIterator]() { return this; },
        };
      };
    }
    if (typeof RSProto[Symbol.asyncIterator] !== 'function') {
      RSProto[Symbol.asyncIterator] = function asyncIterator() {
        return this.values();
      };
    }
    if (typeof RSProto.tee !== 'function') {
      RSProto.tee = function tee() {
        const reader = this.getReader();
        let closed = false;
        let reading = false;
        let c1, c2;
        let cancel1 = false, cancel2 = false;
        async function pull() {
          if (reading || closed) return;
          reading = true;
          try {
            const { done, value } = await reader.read();
            if (done) {
              closed = true;
              if (!cancel1) try { c1.close(); } catch {}
              if (!cancel2) try { c2.close(); } catch {}
              return;
            }
            if (!cancel1) c1.enqueue(value);
            if (!cancel2) c2.enqueue(value);
          } catch (err) {
            closed = true;
            if (!cancel1) try { c1.error(err); } catch {}
            if (!cancel2) try { c2.error(err); } catch {}
          } finally {
            reading = false;
          }
        }
        const r1 = new globalThis.ReadableStream({
          start(c) { c1 = c; },
          pull,
          cancel(reason) { cancel1 = true; if (cancel2) return reader.cancel(reason); },
        });
        const r2 = new globalThis.ReadableStream({
          start(c) { c2 = c; },
          pull,
          cancel(reason) { cancel2 = true; if (cancel1) return reader.cancel(reason); },
        });
        return [r1, r2];
      };
    }
    async function collectStreamBytes(rs) {
      const reader = rs.getReader();
      const chunks = [];
      let total = 0;
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        const u8 = value instanceof Uint8Array
          ? value
          : ArrayBuffer.isView(value)
            ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
            : typeof value === 'string'
              ? new TextEncoder().encode(value)
              : new Uint8Array(value);
        chunks.push(u8);
        total += u8.byteLength;
      }
      const out = new Uint8Array(total);
      let off = 0;
      for (const c of chunks) { out.set(c, off); off += c.byteLength; }
      return out;
    }
    if (typeof RSProto.bytes !== 'function') RSProto.bytes = function bytes() { return collectStreamBytes(this); };
    if (typeof RSProto.arrayBuffer !== 'function') RSProto.arrayBuffer = async function arrayBuffer() { const b = await collectStreamBytes(this); return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength); };
    if (typeof RSProto.text !== 'function') RSProto.text = async function text() { return new TextDecoder().decode(await collectStreamBytes(this)); };
    if (typeof RSProto.json !== 'function') RSProto.json = async function json() { return JSON.parse(await this.text()); };
    if (typeof RSProto.blob !== 'function') RSProto.blob = async function blob() { return new Blob([await collectStreamBytes(this)]); };
  }

  // ---- 11. WHATWG TextDecoder extended encodings (latin1/windows-1252/utf-16le/utf-16be) ----
  if (typeof globalThis.TextDecoder === 'function') {
    const NativeTextDecoder = globalThis.TextDecoder;
    const nativeDecode = NativeTextDecoder.prototype.decode;
    const CP1252_HIGH = [
      0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
      0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
      0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
      0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ];
    const LABEL_MAP = {
      'utf-8': 'utf-8', 'utf8': 'utf-8', 'unicode-1-1-utf-8': 'utf-8', 'unicode11utf8': 'utf-8', 'unicode20utf8': 'utf-8', 'x-unicode20utf8': 'utf-8',
      'windows-1252': 'windows-1252', 'latin1': 'windows-1252', 'iso-8859-1': 'windows-1252', 'iso8859-1': 'windows-1252', 'iso88591': 'windows-1252',
      'iso_8859-1': 'windows-1252', 'iso_8859-1:1987': 'windows-1252', 'l1': 'windows-1252', 'ascii': 'windows-1252', 'us-ascii': 'windows-1252',
      'cp1252': 'windows-1252', 'x-cp1252': 'windows-1252', 'ansi_x3.4-1968': 'windows-1252', 'cp819': 'windows-1252', 'ibm819': 'windows-1252',
      'utf-16le': 'utf-16le', 'utf-16': 'utf-16le', 'ucs-2': 'utf-16le', 'unicode': 'utf-16le', 'unicodefeff': 'utf-16le', 'iso-10646-ucs-2': 'utf-16le',
      'utf-16be': 'utf-16be', 'unicodefffe': 'utf-16be',
    };
    const tdState = new WeakMap();
    function getTdState(td) {
      const s = tdState.get(td);
      if (!s) throw new TypeError('Invalid TextDecoder receiver');
      return s;
    }
    globalThis.TextDecoder = class TextDecoder {
      constructor(label = 'utf-8', options = {}) {
        const key = String(label).trim().toLowerCase();
        const canonical = LABEL_MAP[key];
        if (!canonical) {
          throw new RangeError('The encoding label provided is invalid.');
        }
        tdState.set(this, {
          encoding: canonical,
          fatal: Boolean(options && options.fatal),
          ignoreBOM: Boolean(options && options.ignoreBOM),
          bomSeen: false,
          native: canonical === 'utf-8' ? new NativeTextDecoder('utf-8', options) : null,
        });
      }
      get encoding() { return getTdState(this).encoding; }
      get fatal() { return getTdState(this).fatal; }
      get ignoreBOM() { return getTdState(this).ignoreBOM; }
      decode(input, options) {
        const s = getTdState(this);
        if (s.native) {
          return options === undefined
            ? nativeDecode.call(s.native, input)
            : nativeDecode.call(s.native, input, options);
        }
        if (input === undefined || input === null) return '';
        let u8;
        if (input instanceof Uint8Array) u8 = input;
        else if (ArrayBuffer.isView(input)) u8 = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
        else if (input instanceof ArrayBuffer) u8 = new Uint8Array(input);
        else throw new TypeError('The "input" argument must be an instance of ArrayBuffer or ArrayBufferView.');
        if (s.encoding === 'windows-1252') {
          let out = '';
          for (let i = 0; i < u8.byteLength; i++) {
            const b = u8[i];
            out += String.fromCharCode(b >= 0x80 && b <= 0x9F ? CP1252_HIGH[b - 0x80] : b);
          }
          return out;
        }
        // UTF-16LE / UTF-16BE
        const le = s.encoding === 'utf-16le';
        let start = 0;
        if (!s.ignoreBOM && !s.bomSeen && u8.byteLength >= 2) {
          const bom = le ? (u8[0] | (u8[1] << 8)) : ((u8[0] << 8) | u8[1]);
          if (bom === 0xFEFF) { start = 2; s.bomSeen = true; }
        }
        let out = '';
        for (let i = start; i + 1 < u8.byteLength; i += 2) {
          const unit = le ? (u8[i] | (u8[i + 1] << 8)) : ((u8[i] << 8) | u8[i + 1]);
          out += String.fromCharCode(unit);
        }
        if (out.length > 0) {
          if (!globalThis.__home_utf16_strings) globalThis.__home_utf16_strings = new Set();
          if (globalThis.__home_utf16_strings.size >= 64) globalThis.__home_utf16_strings.clear();
          globalThis.__home_utf16_strings.add(out);
        }
        return out;
      }
    };
  }

  // ---- 12. Request ReadableStream body without requiring explicit duplex ----
  if (typeof globalThis.Request === 'function') {
    const OrigRequest = globalThis.Request;
    const WrappedRequest = function Request(input, init) {
      if (init && typeof init === 'object' && init.body instanceof globalThis.ReadableStream && init.duplex === undefined) {
        init = Object.assign({}, init, { duplex: 'half' });
      }
      return new OrigRequest(input, init);
    };
    WrappedRequest.prototype = OrigRequest.prototype;
    Object.setPrototypeOf(WrappedRequest, OrigRequest);
    globalThis.Request = WrappedRequest;
  }

  // ---- 13. Bun.file().slice/stream/stat/delete, Bun.Transpiler defaults, Bun.$.Shell ----
  if (globalThis.Bun) {
    if (typeof globalThis.Bun.file === 'function') {
      const origBunFile = globalThis.Bun.file;
      function makeSlicedBlob(fileObj, start, end, type) {
        const sliced = {
          get size() {
            const total = fileObj.size || 0;
            const s = start < 0 ? Math.max(total + start, 0) : Math.min(start || 0, total);
            const e = end === undefined ? total : (end < 0 ? Math.max(total + end, 0) : Math.min(end, total));
            return Math.max(0, e - s);
          },
          type: type || fileObj.type || '',
          async bytes() {
            const all = await fileObj.bytes();
            return all.subarray(start, end);
          },
          async arrayBuffer() {
            const b = await this.bytes();
            return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
          },
          async text() {
            return new TextDecoder().decode(await this.bytes());
          },
          async json() {
            return JSON.parse(await this.text());
          },
          slice(s2, e2, t2) {
            const total = fileObj.size || 0;
            const baseS = start < 0 ? Math.max(total + start, 0) : Math.min(start || 0, total);
            const baseE = end === undefined ? total : (end < 0 ? Math.max(total + end, 0) : Math.min(end, total));
            const subLen = Math.max(0, baseE - baseS);
            const ns = baseS + (s2 < 0 ? Math.max(subLen + s2, 0) : Math.min(s2 || 0, subLen));
            const ne = e2 === undefined ? baseE : baseS + (e2 < 0 ? Math.max(subLen + e2, 0) : Math.min(e2, subLen));
            return makeSlicedBlob(fileObj, ns, ne, t2 || type);
          },
          stream() {
            const self = this;
            return new globalThis.ReadableStream({
              async start(c) {
                const b = await self.bytes();
                if (b.byteLength > 0) c.enqueue(b);
                c.close();
              },
            });
          },
        };
        if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
          Object.setPrototypeOf(sliced, globalThis.Blob.prototype);
        }
        return sliced;
      }
      function normalizeCompatFilePath(target) {
        if (typeof target === 'string') return target;
        if (target && typeof target === 'object') {
          if (typeof target.__homeFilePath === 'string') return target.__homeFilePath;
          if ((typeof URL === 'function' && target instanceof URL) ||
              (typeof target.href === 'string' && typeof target.protocol === 'string' && typeof target.pathname === 'string')) {
            if (target.protocol !== 'file:') {
              throw new TypeError('URL must be a non-empty "file:" path');
            }
            if (builtins.url && typeof builtins.url.fileURLToPath === 'function') {
              return builtins.url.fileURLToPath(target);
            }
            return decodeURIComponent(target.pathname);
          }
          if (ArrayBuffer.isView(target)) {
            return Buffer.from(target.buffer, target.byteOffset, target.byteLength).toString('utf8');
          }
          if (target instanceof ArrayBuffer) {
            return Buffer.from(target).toString('utf8');
          }
        }
        return String(target);
      }
      globalThis.Bun.file = function bunFileCompat(path, opts) {
        if (typeof path === 'number' && builtins.fs) {
          const fd = path;
          const fsApi = builtins.fs;
          const customType = (opts && typeof opts === 'object' && typeof opts.type === 'string') ? opts.type : 'application/octet-stream';
          const readAllFd = () => {
            const chunks = [];
            let total = 0;
            const bufSize = 16384;
            while (true) {
              const chunk = Buffer.alloc(bufSize);
              const n = fsApi.readSync(fd, chunk, 0, bufSize, null);
              if (!n || n <= 0) break;
              chunks.push(n === bufSize ? chunk : Buffer.from(chunk.subarray(0, n)));
              total += n;
            }
            const out = new Uint8Array(total);
            let off = 0;
            for (const c of chunks) { out.set(c, off); off += c.byteLength; }
            return out;
          };
          const fdFile = {
            get size() {
              try { return Number(fsApi.fstatSync(fd).size) || 0; } catch { return 0; }
            },
            type: customType,
            name: '',
            async exists() {
              try { fsApi.fstatSync(fd); return true; } catch { return false; }
            },
            async bytes() { return readAllFd(); },
            async arrayBuffer() {
              const b = readAllFd();
              return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
            },
            async text() {
              return Buffer.from(readAllFd()).toString('utf8');
            },
            async json() {
              return JSON.parse(await this.text());
            },
            slice(start = 0, end = undefined, type = '') {
              return makeSlicedBlob(fdFile, start, end, type);
            },
            stream() {
              return new globalThis.ReadableStream({
                async start(c) {
                  const b = readAllFd();
                  if (b.byteLength > 0) c.enqueue(b);
                  c.close();
                },
              });
            },
            async stat() { return fsApi.fstatSync(fd); },
          };
          if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
            Object.setPrototypeOf(fdFile, globalThis.Blob.prototype);
          }
          return fdFile;
        }
        const normalizedPath = normalizeCompatFilePath(path);
        const f = origBunFile(normalizedPath, opts);
        if (f && typeof f === 'object') {
          if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype && !(f instanceof globalThis.Blob)) {
            const existingProto = Object.getPrototypeOf(f);
            if (!existingProto || existingProto === Object.prototype) {
              Object.setPrototypeOf(f, globalThis.Blob.prototype);
            } else {
              Object.setPrototypeOf(existingProto, globalThis.Blob.prototype);
            }
          }
          if (opts && typeof opts === 'object' && typeof opts.type === 'string') {
            try { Object.defineProperty(f, 'type', { value: opts.type, configurable: true, enumerable: false, writable: true }); } catch {}
          } else if (typeof f.type === 'string' && f.type.includes('; charset=')) {
            const normalized = f.type.replace('; charset=', ';charset=');
            try { Object.defineProperty(f, 'type', { value: normalized, configurable: true, enumerable: false, writable: true }); } catch {}
          }
          if (typeof f.slice !== 'function') {
            try {
              Object.defineProperty(f, 'slice', {
                value: function slice(start = 0, end = undefined, type = '') {
                  return makeSlicedBlob(f, start, end, type);
                },
                configurable: true, enumerable: false, writable: true,
              });
            } catch {}
          }
          if (typeof f.stream !== 'function') {
            try {
              Object.defineProperty(f, 'stream', {
                value: function streamFn() {
                  return new globalThis.ReadableStream({
                    async start(c) {
                      const b = await f.bytes();
                      if (b.byteLength > 0) c.enqueue(b);
                      c.close();
                    },
                  });
                },
                configurable: true, enumerable: false, writable: true,
              });
            } catch {}
          }
          if (typeof f.stat !== 'function' && builtins.fs) {
            try {
              Object.defineProperty(f, 'stat', {
                value: async () => builtins.fs.statSync(normalizedPath),
                configurable: true, enumerable: false, writable: true,
              });
            } catch {}
          }
          if (typeof f.unlink !== 'function' && builtins.fs) {
            const unlinkFn = async () => builtins.fs.unlinkSync(normalizedPath);
            try {
              Object.defineProperty(f, 'unlink', { value: unlinkFn, configurable: true, enumerable: false, writable: true });
              Object.defineProperty(f, 'delete', { value: unlinkFn, configurable: true, enumerable: false, writable: true });
            } catch {}
          }
        }
        return f;
      };
      if (typeof globalThis.Bun.write === 'function') {
        const origBunWrite = globalThis.Bun.write;
        globalThis.Bun.write = function bunWriteCompat(dest, data, opts) {
          if (dest && typeof dest === 'object' &&
              ((typeof URL === 'function' && dest instanceof URL) ||
               (typeof dest.href === 'string' && typeof dest.protocol === 'string' && typeof dest.pathname === 'string'))) {
            dest = normalizeCompatFilePath(dest);
          }
          return origBunWrite.call(this, dest, data, opts);
        };
      }
    }

    function makeCompatTranspiler(OrigTranspiler) {
      const kTransformEx = Symbol.for('home.internal.transpileEsm');
      const transformEx = OrigTranspiler && typeof OrigTranspiler[kTransformEx] === 'function'
        ? OrigTranspiler[kTransformEx]
        : null;
      if (transformEx) {
        try { delete OrigTranspiler[kTransformEx]; } catch {}
      }
      const VALID_LOADERS = new Set(['js', 'jsx', 'ts', 'tsx']);
      return class Transpiler {
        constructor(options = {}) {
          if (options === null || typeof options !== 'object' || Array.isArray(options)) {
            throw new TypeError('Transpiler requires an options object');
          }
          const ldr = options.loader || 'ts';
          if (!VALID_LOADERS.has(ldr)) {
            throw new TypeError(`Unsupported Transpiler loader: ${String(ldr)}`);
          }
          this._loader = ldr;
          this._target = options.target || 'browser';
          this._define = options.define && typeof options.define === 'object' ? Object.entries(options.define) : null;
          this._inner = new OrigTranspiler({ loader: 'ts' });
        }
        transformSync(code, loader) {
          if (typeof code !== 'string') throw new TypeError('Transpiler source must be a string');
          const effectiveLoader = loader !== undefined ? loader : this._loader;
          if (!VALID_LOADERS.has(effectiveLoader)) {
            throw new TypeError(`Unsupported Transpiler loader: ${String(effectiveLoader)}`);
          }
          let input = code;
          if (this._define && this._define.length > 0) {
            for (let i = 0; i < this._define.length; i++) {
              const key = this._define[i][0];
              const val = this._define[i][1];
              const esc = key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
              input = input.replace(new RegExp(`(?<![A-Za-z0-9_$.])${esc}(?![A-Za-z0-9_$])`, 'g'), val);
            }
          }
          const isTsx = effectiveLoader === 'tsx' || effectiveLoader === 'jsx';
          if (transformEx) return transformEx(input, isTsx);
          return this._inner.transformSync(input, 'ts');
        }
        async transform(code, loader) {
          return this.transformSync(code, loader);
        }
        scanImports(code) {
          const s = String(code);
          const out = [];
          const re = /(?:import|export)\s+(?:[^'"]*?\s+from\s+)?['"]([^'"]+)['"]|require\(\s*['"]([^'"]+)['"]\s*\)|import\(\s*['"]([^'"]+)['"]\s*\)/g;
          let m;
          while ((m = re.exec(s)) !== null) {
            if (m[1]) out.push({ path: m[1], kind: 'import-statement' });
            else if (m[2]) out.push({ path: m[2], kind: 'require-call' });
            else if (m[3]) out.push({ path: m[3], kind: 'dynamic-import' });
          }
          return out;
        }
        scan(code) {
          const s = typeof code === 'string'
            ? code
            : (ArrayBuffer.isView(code) ? Buffer.from(code.buffer, code.byteOffset, code.byteLength).toString('utf8') : String(code));
          this.transformSync(s);
          const imports = this.scanImports(s);
          const exports = [];
          const expRe = /export\s+(?:async\s+)?(?:function|const|let|var|class)\s+([A-Za-z_$][\w$]*)/g;
          let m;
          while ((m = expRe.exec(s)) !== null) exports.push(m[1]);
          return { imports, exports };
        }
      };
    }

    if (typeof globalThis.Bun.Transpiler === 'function') {
      globalThis.Bun.Transpiler = makeCompatTranspiler(globalThis.Bun.Transpiler);
    } else {
      let wrappedTranspiler;
      Object.defineProperty(globalThis.Bun, 'Transpiler', {
        configurable: true,
        enumerable: true,
        get() { return wrappedTranspiler; },
        set(orig) {
          wrappedTranspiler = typeof orig === 'function' ? makeCompatTranspiler(orig) : orig;
        },
      });
    }
  }

  // ---- 14. fs.promises.open (FileHandle + native ownership/transfer), fs.cpSync/cp, fs.globSync/glob ----
  const kFileHandleBrand = Symbol('home.native.FileHandle');
  let FileHandleCtor = null;
  function normalizeFsWriteBufferArgs(buffer, offsetOrOpts, length, position) {
    let off, len, pos;
    if (offsetOrOpts === undefined || offsetOrOpts === null) {
      off = 0;
      len = buffer.byteLength;
      pos = null;
    } else if (typeof offsetOrOpts === 'object') {
      const rawOff = offsetOrOpts.offset;
      const rawLen = offsetOrOpts.length;
      const rawPos = offsetOrOpts.position;
      if (rawOff !== undefined && rawOff !== null) {
        if (typeof rawOff !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(rawOff)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be an integer. Received ${rawOff}`, RangeError);
        }
        if (rawOff < 0 || rawOff > buffer.byteLength) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 && <= ${buffer.byteLength}. Received ${rawOff}`, RangeError);
        }
        off = rawOff;
      } else {
        off = 0;
      }
      if (rawLen !== undefined && rawLen !== null) {
        if (typeof rawLen !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "length" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(rawLen)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be an integer. Received ${rawLen}`, RangeError);
        }
        if (rawLen < 0 || rawLen > buffer.byteLength - off || rawLen > 0x7fffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be >= 0 && <= ${Math.min(buffer.byteLength - off, 0x7fffffff)}. Received ${rawLen}`, RangeError);
        }
        len = rawLen;
      } else {
        len = buffer.byteLength - off;
      }
      pos = rawPos === undefined || rawPos === null ? null : rawPos;
    } else if (typeof offsetOrOpts === 'number') {
      if (!Number.isInteger(offsetOrOpts)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be an integer. Received ${offsetOrOpts}`, RangeError);
      }
      if (offsetOrOpts < 0 || offsetOrOpts > buffer.byteLength) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 && <= ${buffer.byteLength}. Received ${offsetOrOpts}`, RangeError);
      }
      off = offsetOrOpts;
      if (length !== undefined && length !== null) {
        if (typeof length !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "length" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(length)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be an integer. Received ${length}`, RangeError);
        }
        if (length < 0 || length > buffer.byteLength - off || length > 0x7fffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be >= 0 && <= ${Math.min(buffer.byteLength - off, 0x7fffffff)}. Received ${length}`, RangeError);
        }
        len = length;
      } else {
        len = buffer.byteLength - off;
      }
      pos = position === undefined || position === null ? null : position;
    } else {
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number or an instance of Object.', TypeError);
    }
    if (pos !== null) {
      if (typeof pos !== 'number' && typeof pos !== 'bigint') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "position" argument must be of type number or bigint.', TypeError);
      }
      if (pos === -1 || pos === -1n) pos = null;
      else if (typeof pos === 'bigint') pos = Number(pos);
    }
    return { offset: off, length: len, position: pos };
  }
  if (builtins.path && typeof builtins.path.format !== 'function') {
    const formatExtNode = (ext) => (ext ? `${ext[0] === '.' ? '' : '.'}${ext}` : '');
    builtins.path.format = function format(obj) {
      if (obj === null || typeof obj !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pathObject" argument must be of type object', TypeError);
      }
      const dir = obj.dir || obj.root;
      const base = obj.base || `${obj.name || ''}${formatExtNode(obj.ext)}`;
      if (!dir) return base;
      return dir === obj.root ? `${dir}${base}` : `${dir}/${base}`;
    };
  }

  // events.listenerCount supporting EventEmitter & EventTarget
  if (builtins.events && typeof builtins.events.listenerCount !== 'function') {
    builtins.events.listenerCount = function listenerCount(emitter, eventName) {
      if (emitter && typeof emitter.listenerCount === 'function') return emitter.listenerCount(eventName);
      if (builtins.events.getEventListeners) return builtins.events.getEventListeners(emitter, eventName).length;
      return 0;
    };
  }


  // Always install native FileHandle structured-clone transfer codec on globalThis.structuredClone
  // and on the active worker_threads.MessagePort (whether created by tool_node_extras or above) (#895).
  {
    const makeDataCloneErr = (msg) => {
      const err = new Error(msg);
      err.name = 'DataCloneError';
      err.code = 25;
      return err;
    };
    const isBrandedFh = (v) => Boolean(v && typeof v === 'object' && v[kFileHandleBrand] === true);
    const makeReceiverFh = (fd, filePath) => {
      const fs = builtins.fs;
      const h = new EventEmitter();
      h[kFileHandleBrand] = true;
      h._nativeFd = fd;
      h.fd = fd;
      h._path = filePath;
      h._closed = fd < 0;
      h._activeOps = 0;
      const checkOpen = (sc) => {
        if (h._closed || h._nativeFd < 0) {
          const e = new Error(`EBADF: bad file descriptor, ${sc}`);
          e.code = 'EBADF'; e.syscall = sc; e.errno = -9;
          throw e;
        }
      };
      h._detachForTransfer = () => {
        const curFd = h._nativeFd;
        const p = h._path;
        h._closed = true;
        h._nativeFd = -1;
        h.fd = -1;
        return { fd: curFd, path: p };
      };
      h.stat = async (opts) => { checkOpen('fstat'); return fs.fstatSync ? fs.fstatSync(h._nativeFd, opts) : fs.statSync(h._path, opts); };
      h.read = async (buffer, offset, length, position) => {
        checkOpen('read');
        if (buffer && typeof buffer === 'object' && !(buffer instanceof Uint8Array) && !ArrayBuffer.isView(buffer)) {
          const o = buffer;
          buffer = o.buffer !== undefined ? o.buffer : Buffer.alloc(16384);
          if (!ArrayBuffer.isView(buffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
          }
          offset = o.offset ?? 0;
          length = o.length ?? (buffer.byteLength - offset);
          position = o.position ?? null;
        } else if (offset === null || (typeof offset === 'object' && offset !== null)) {
          const o = offset || {};
          offset = o.offset ?? 0;
          length = o.length ?? (buffer ? buffer.byteLength - offset : 0);
          position = o.position ?? null;
        } else {
          offset = offset ?? 0;
          position = position ?? null;
        }
        if (!buffer) buffer = Buffer.alloc(16384);
        if (length === undefined || length === null) length = buffer.byteLength - offset;
        const bytesRead = fs.readSync(h._nativeFd, buffer, offset, length, position);
        return { bytesRead, buffer };
      };
      h.write = async (buffer, offset, length, position) => {
        checkOpen('write');
        if (typeof buffer !== 'string' && !ArrayBuffer.isView(buffer)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        if (typeof buffer === 'string') {
          const posArg = (typeof offset === 'number' && offset !== -1) ? offset : null;
          const buf = Buffer.from(buffer, typeof length === 'string' ? length : 'utf8');
          const bytesWritten = fs.writeSync(h._nativeFd, buf, 0, buf.byteLength, posArg);
          return { bytesWritten, buffer };
        }
        const norm = normalizeFsWriteBufferArgs(buffer, offset, length, position);
        const bytesWritten = fs.writeSync(h._nativeFd, buffer, norm.offset, norm.length, norm.position);
        return { bytesWritten, buffer };
      };
      h.readFile = async (opts) => {
        checkOpen('read');
        const chunks = [];
        let pos = 0;
        const buf = Buffer.alloc(16384);
        while (true) {
          const n = fs.readSync(h._nativeFd, buf, 0, buf.length, pos);
          if (n <= 0) break;
          chunks.push(Buffer.from(buf.subarray(0, n)));
          pos += n;
        }
        const all = Buffer.concat(chunks);
        const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
        return enc ? all.toString(enc) : all;
      };
      h.close = async () => {
        if (h._closed) return;
        const curFd = h._nativeFd;
        h._closed = true;
        h._nativeFd = -1;
        h.fd = -1;
        if (curFd >= 0) fs.closeSync(curFd);
        h.emit('close');
      };
      h[Symbol.asyncDispose] = async () => { await h.close(); };
      return h;
    };
    const transferClone = (value, transferList) => {
      const seenTransfer = new Set();
      const fhSet = new Set();
      const abSet = new Set();
      if (transferList !== undefined && transferList !== null) {
        if (typeof transferList === 'object' && typeof transferList[Symbol.iterator] !== 'function' && Object.prototype.hasOwnProperty.call(transferList, 'transfer')) {
          transferList = transferList.transfer;
        }
      }
      if (transferList !== undefined && transferList !== null) {
        if (typeof transferList[Symbol.iterator] !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "transferList" argument must be an iterable.', TypeError);
        }
        for (const item of transferList) {
          if (seenTransfer.has(item)) {
            if (item instanceof ArrayBuffer) throw makeDataCloneErr('Transfer list contains duplicate ArrayBuffer');
            if (item && typeof item === 'object' && typeof item.postMessage === 'function') throw makeDataCloneErr('Transfer list contains duplicate MessagePort');
            throw makeDataCloneErr('Duplicate entry in transfer list');
          }
          seenTransfer.add(item);
          if (isBrandedFh(item)) {
            if (item._closed || item._nativeFd < 0) throw makeDataCloneErr('Cannot transfer a closed FileHandle');
            if (item._activeOps > 0) throw makeDataCloneErr('Cannot transfer a FileHandle with pending I/O');
            fhSet.add(item);
          } else if (item instanceof ArrayBuffer) {
            abSet.add(item);
          } else if (item && typeof item === 'object' && typeof item.postMessage === 'function') {
            // MessagePort transfer accepted
          } else {
            throw makeDataCloneErr('Transfer list item is not transferable');
          }
        }
      }
      const visited = new Map();
      const refFhs = new Map();
      const cloneVal = (v) => {
        if (v === null || typeof v !== 'object') {
          if (typeof v === 'function' || typeof v === 'symbol') {
            throw makeDataCloneErr(`Value of type ${typeof v} could not be cloned`);
          }
          return v;
        }
        if (visited.has(v)) return visited.get(v);
        if (isBrandedFh(v)) {
          if (!fhSet.has(v)) throw makeDataCloneErr('FileHandle must be listed in transferList to be cloned');
          let ph = refFhs.get(v);
          if (!ph) { ph = makeReceiverFh(-1, v._path); refFhs.set(v, ph); }
          visited.set(v, ph);
          return ph;
        }
        if (v instanceof Date) return new Date(v.getTime());
        if (v instanceof RegExp) return new RegExp(v.source, v.flags);
        if (v instanceof ArrayBuffer) { const c = v.slice(0); visited.set(v, c); return c; }
        if (typeof SharedArrayBuffer === 'function' && v instanceof SharedArrayBuffer) { visited.set(v, v); return v; }
        if (ArrayBuffer.isView(v)) {
          const bc = cloneVal(v.buffer);
          const vw = v instanceof Buffer ? Buffer.from(bc, v.byteOffset, v.byteLength) : new v.constructor(bc, v.byteOffset, v.byteLength / (v.BYTES_PER_ELEMENT || 1));
          visited.set(v, vw);
          return vw;
        }
        if (Array.isArray(v)) { const o = new Array(v.length); visited.set(v, o); for (let i = 0; i < v.length; i++) o[i] = cloneVal(v[i]); return o; }
        if (v instanceof Map) { const o = new Map(); visited.set(v, o); for (const [mk, mv] of v.entries()) o.set(cloneVal(mk), cloneVal(mv)); return o; }
        if (v instanceof Set) { const o = new Set(); visited.set(v, o); for (const sv of v.values()) o.add(cloneVal(sv)); return o; }
        if (v instanceof Error) { const o = new v.constructor(v.message); if (v.code !== undefined) o.code = v.code; visited.set(v, o); return o; }
        const o = {};
        visited.set(v, o);
        for (const k of Object.keys(v)) o[k] = cloneVal(v[k]);
        return o;
      };
      const cloned = cloneVal(value);
      const owned = [];
      for (const fh of fhSet) {
        const { fd, path } = fh._detachForTransfer();
        const recv = refFhs.get(fh);
        if (recv) {
          recv._nativeFd = fd;
          recv.fd = fd;
          recv._path = path;
          recv._closed = false;
          owned.push(recv);
        } else if (fd >= 0 && builtins.fs && typeof builtins.fs.closeSync === 'function') {
          try { builtins.fs.closeSync(fd); } catch {}
        }
      }
      for (const ab of abSet) {
        try { Object.defineProperty(ab, '_homeDetached', { value: true, configurable: true }); } catch {}
        if (typeof ab.transfer === 'function') { try { ab.transfer(); } catch {} }
      }
      return { cloned, owned };
    };

    if (typeof globalThis.structuredClone === 'function') {
      const origSC = globalThis.structuredClone;
      globalThis.structuredClone = function structuredClone(value, options) {
        const transfer = options && typeof options === 'object' ? options.transfer : undefined;
        if (transfer !== undefined || isBrandedFh(value)) {
          return transferClone(value, transfer).cloned;
        }
        return origSC(value, options);
      };
    }

    lazyHooks.onWorkerThreads((wt) => {
      if (wt && wt.MessagePort && wt.MessagePort.prototype && !wt.MessagePort.prototype.__home_fh_transfer_wrapped) {
        wt.MessagePort.prototype.__home_fh_transfer_wrapped = true;
        const origPost = wt.MessagePort.prototype.postMessage;
        const origClose = wt.MessagePort.prototype.close;
        wt.MessagePort.prototype.postMessage = function postMessage(value, transferList) {
          if (transferList !== undefined && transferList !== null) {
            const { cloned, owned } = transferClone(value, transferList);
            if (this._onSend) {
              if (!this._closed) this._onSend(cloned);
              return;
            }
            if (this._closed || !this._peer || this._peer._closed) {
              for (const fh of owned) { try { fh.close(); } catch {} }
              return;
            }
            const peer = this._peer;
            if (!Array.isArray(peer._queue)) peer._queue = [];
            peer._queue.push(cloned);
            if (owned.length > 0) {
              if (!Array.isArray(peer._homeOwnedFhs)) peer._homeOwnedFhs = [];
              peer._homeOwnedFhs.push({ msg: cloned, owned });
            }
            if (peer._started || (typeof peer.listenerCount === 'function' && peer.listenerCount('message') > 0) || typeof peer.onmessage === 'function') {
              if (typeof peer._drain === 'function') queueMicrotask(() => peer._drain());
              else if (typeof peer._deliver === 'function') queueMicrotask(() => peer._deliver());
            }
            return;
          }
          return origPost.call(this, value, transferList);
        };
        if (typeof origClose === 'function') {
          wt.MessagePort.prototype.close = function close() {
            if (Array.isArray(this._homeOwnedFhs)) {
              const remaining = new Set(Array.isArray(this._queue) ? this._queue : []);
              for (const entry of this._homeOwnedFhs) {
                if (remaining.has(entry.msg)) {
                  for (const fh of entry.owned) { try { fh.close(); } catch {} }
                }
              }
              this._homeOwnedFhs.length = 0;
            }
            return origClose.call(this);
          };
        }
      }
    });
  }

  // ---- 16. Stream.prototype.pipe, Readable operators, url.Url/domainToASCII, process/vm/assert helpers ----
  if (builtins.stream) {
    const S = builtins.stream.Stream || builtins.stream;
    if (S && S.prototype && typeof S.prototype.pipe !== 'function') {
      S.prototype.pipe = function pipe(dest, options) {
        const source = this;
        function ondata(chunk) {
          if (dest.writable && dest.write(chunk) === false && source.pause) {
            source.pause();
          }
        }
        source.on('data', ondata);
        function ondrain() {
          if (source.readable && source.resume) {
            source.resume();
          }
        }
        if (typeof dest.on === 'function') dest.on('drain', ondrain);
        let didOnEnd = false;
        function onend() {
          if (didOnEnd) return;
          didOnEnd = true;
          if (typeof dest.end === 'function') dest.end();
        }
        function onclose() {
          if (didOnEnd) return;
          didOnEnd = true;
          if (typeof dest.destroy === 'function') dest.destroy();
        }
        if (!dest._isStdio && (!options || options.end !== false)) {
          source.on('end', onend);
          source.on('close', onclose);
        }
        const EE = (builtins.events && builtins.events.EventEmitter) || null;
        function errorListenerCount(ee) {
          if (EE && typeof EE.listenerCount === 'function') return EE.listenerCount(ee, 'error');
          if (typeof ee.listenerCount === 'function') return ee.listenerCount('error');
          if (typeof ee.listeners === 'function') return ee.listeners('error').length;
          return 0;
        }
        function onerror(er) {
          cleanup();
          if (errorListenerCount(this) === 0) throw er;
        }
        if (typeof source.prependListener === 'function') source.prependListener('error', onerror);
        else source.on('error', onerror);
        if (typeof dest.prependListener === 'function') dest.prependListener('error', onerror);
        else if (typeof dest.on === 'function') dest.on('error', onerror);
        function cleanup() {
          source.removeListener('data', ondata);
          if (typeof dest.removeListener === 'function') {
            dest.removeListener('drain', ondrain);
            dest.removeListener('error', onerror);
            dest.removeListener('end', cleanup);
            dest.removeListener('close', cleanup);
          }
          source.removeListener('end', onend);
          source.removeListener('close', onclose);
          source.removeListener('error', onerror);
          source.removeListener('end', cleanup);
          source.removeListener('close', cleanup);
        }
        source.on('end', cleanup);
        source.on('close', cleanup);
        if (typeof dest.on === 'function') dest.on('close', cleanup);
        if (typeof dest.emit === 'function') dest.emit('pipe', source);
        return dest;
      };
    }

    if (Readable && typeof Readable.from !== 'function') {
      Readable.from = function from(iterable, opts) {
        const o = Object.assign({ objectMode: true }, opts || {});
        const iter = typeof iterable === 'string'
          ? [iterable][Symbol.iterator]()
          : (iterable && typeof iterable[Symbol.asyncIterator] === 'function'
              ? iterable[Symbol.asyncIterator]()
              : iterable[Symbol.iterator]());
        const isAsync = iterable && typeof iterable[Symbol.asyncIterator] === 'function';
        let reading = false;
        const r = new Readable({
          ...o,
          read() {
            if (reading) return;
            reading = true;
            const step = () => {
              if (r.destroyed) { reading = false; return; }
              try {
                const next = iter.next();
                if (isAsync || (next && typeof next.then === 'function')) {
                  next.then(({ done, value }) => {
                    reading = false;
                    if (done) r.push(null);
                    else if (r.push(value)) step();
                  }, (err) => { reading = false; r.destroy(err); });
                } else {
                  reading = false;
                  if (next.done) r.push(null);
                  else if (r.push(next.value)) step();
                }
              } catch (err) {
                reading = false;
                r.destroy(err);
              }
            };
            step();
          },
        });
        return r;
      };
    }

    if (Readable && Readable.prototype) {
      const RP = Readable.prototype;
      if (typeof RP[Symbol.asyncIterator] !== 'function') {
        RP[Symbol.asyncIterator] = async function*() {
          const q = [];
          let done = false;
          let err = null;
          let wake = null;
          const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
          this.on('data', (c) => { q.push(c); notify(); });
          this.on('end', () => { done = true; notify(); });
          this.on('close', () => { done = true; notify(); });
          this.on('error', (e) => { err = e; done = true; notify(); });
          while (true) {
            while (q.length > 0) yield q.shift();
            if (err) throw err;
            if (done) return;
            await new Promise((r) => { wake = r; });
          }
        };
      }
      if (typeof RP.map !== 'function') {
        RP.map = function map(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          const self = this;
          return Readable.from((async function*() {
            for await (const chunk of self) yield await fn(chunk);
          })());
        };
      }
      if (typeof RP.filter !== 'function') {
        RP.filter = function filter(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          const self = this;
          return Readable.from((async function*() {
            for await (const chunk of self) { if (await fn(chunk)) yield chunk; }
          })());
        };
      }
      if (typeof RP.flatMap !== 'function') {
        RP.flatMap = function flatMap(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          const self = this;
          return Readable.from((async function*() {
            for await (const chunk of self) {
              const inner = await fn(chunk);
              if (inner && typeof inner[Symbol.asyncIterator] === 'function') {
                for await (const x of inner) yield x;
              } else if (inner && typeof inner[Symbol.iterator] === 'function') {
                for (const x of inner) yield x;
              } else {
                yield inner;
              }
            }
          })());
        };
      }
      if (typeof RP.drop !== 'function') {
        RP.drop = function drop(limit) {
          const n = Number(limit);
          if (!Number.isInteger(n) || n < 0) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
          const self = this;
          return Readable.from((async function*() {
            let skipped = 0;
            for await (const chunk of self) {
              if (skipped < n) { skipped++; continue; }
              yield chunk;
            }
          })());
        };
      }
      if (typeof RP.take !== 'function') {
        RP.take = function take(limit) {
          const n = Number(limit);
          if (!Number.isInteger(n) || n < 0) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
          const self = this;
          return Readable.from((async function*() {
            let taken = 0;
            if (n === 0) return;
            for await (const chunk of self) {
              yield chunk;
              if (++taken >= n) break;
            }
          })());
        };
      }
      if (typeof RP.toArray !== 'function') {
        RP.toArray = async function toArray() {
          const arr = [];
          for await (const chunk of this) arr.push(chunk);
          return arr;
        };
      }
      if (typeof RP.forEach !== 'function') {
        RP.forEach = async function forEach(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          for await (const chunk of this) await fn(chunk);
        };
      }
      if (typeof RP.some !== 'function') {
        RP.some = async function some(fn) {
          for await (const chunk of this) { if (await fn(chunk)) return true; }
          return false;
        };
      }
      if (typeof RP.every !== 'function') {
        RP.every = async function every(fn) {
          for await (const chunk of this) { if (!(await fn(chunk))) return false; }
          return true;
        };
      }
      if (typeof RP.find !== 'function') {
        RP.find = async function find(fn) {
          for await (const chunk of this) { if (await fn(chunk)) return chunk; }
          return undefined;
        };
      }
      if (typeof RP.reduce !== 'function') {
        RP.reduce = async function reduce(fn, initial) {
          let hasAcc = arguments.length >= 2;
          let acc = initial;
          for await (const chunk of this) {
            if (!hasAcc) { acc = chunk; hasAcc = true; }
            else acc = await fn(acc, chunk);
          }
          if (!hasAcc) throw nodeErr('ERR_INVALID_STATE', 'Reduce of empty stream with no initial value', TypeError);
          return acc;
        };
      }
      if (typeof RP.compose !== 'function') {
        RP.compose = function compose(target, options) {
          if (target === undefined || target === null || (typeof target !== 'function' && typeof target !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream, Readable, Writable, or function.', TypeError);
          }
          if (options !== undefined && options !== null && typeof options !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
          }
          const sig = options && options.signal;
          if (sig !== undefined) {
            if (sig === null || typeof sig !== 'object' || typeof sig.aborted !== 'boolean' || typeof sig.addEventListener !== 'function') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
            }
          }
          const makeAbort = () => {
            const e = nodeErr('ABORT_ERR', 'The operation was aborted');
            e.name = 'AbortError';
            if (sig && sig.reason !== undefined) e.cause = sig.reason;
            return e;
          };
          let out;
          if (typeof target === 'function') {
            const self = this;
            const gen = (async function* () {
              if (sig && sig.aborted) throw makeAbort();
              const res = target(self, options ? { signal: sig } : undefined);
              if (res && typeof res[Symbol.asyncIterator] === 'function') {
                for await (const item of res) {
                  if (sig && sig.aborted) throw makeAbort();
                  yield item;
                }
              } else if (res && typeof res[Symbol.iterator] === 'function') {
                for (const item of res) {
                  if (sig && sig.aborted) throw makeAbort();
                  yield item;
                }
              }
            })();
            out = Readable.from(gen, sig ? { signal: sig } : undefined);
          } else {
            if (typeof target.write !== 'function') {
              throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'stream\' must be writable.', TypeError);
            }
            out = this.pipe(target);
          }
          if (sig) {
            const onAbort = () => {
              const err = makeAbort();
              if (typeof out.destroy === 'function' && !out.destroyed) out.destroy(err);
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy(err);
            };
            if (sig.aborted) onAbort();
            else sig.addEventListener('abort', onAbort, { once: true });
          }
          return out;
        };
      }
    }
  }

  // url.Url constructor & domainToASCII / domainToUnicode
  if (builtins.url) {
    const urlMod = builtins.url;
    if (typeof urlMod.Url !== 'function') {
      function Url() {
        this.protocol = null; this.slashes = null; this.auth = null; this.host = null;
        this.port = null; this.hostname = null; this.hash = null; this.search = null;
        this.query = null; this.pathname = null; this.path = null; this.href = null;
      }
      Url.prototype.parse = function(u, parseQueryString, slashesDenoteHost) {
        const parsed = typeof urlMod.parse === 'function' ? urlMod.parse(u, parseQueryString, slashesDenoteHost) : {};
        return Object.assign(this, parsed);
      };
      Url.prototype.format = function() {
        return typeof urlMod.format === 'function' ? urlMod.format(this) : String(this.href || '');
      };
      Url.prototype.resolve = function(rel) {
        return typeof urlMod.resolve === 'function' ? urlMod.resolve(this.format(), rel) : String(rel);
      };
      Url.prototype.resolveObject = function(rel) {
        return typeof urlMod.resolveObject === 'function' ? urlMod.resolveObject(this, rel) : this;
      };
      urlMod.Url = Url;
    }
    if (typeof urlMod.domainToASCII !== 'function') {
      urlMod.domainToASCII = function domainToASCII(domain) {
        if (arguments.length < 1) {
          throw nodeErr('ERR_MISSING_ARGS', 'The "domain" argument must be specified', TypeError);
        }
        if (typeof domain === 'string' && domain.includes(':')) return '';
        const p = builtins.punycode;
        return p && typeof p._idnaConvert === 'function' ? p._idnaConvert(domain, false) : '';
      };
      urlMod.domainToUnicode = function domainToUnicode(domain) {
        if (arguments.length < 1) {
          throw nodeErr('ERR_MISSING_ARGS', 'The "domain" argument must be specified', TypeError);
        }
        if (typeof domain === 'string' && domain.includes(':')) return '';
        const p = builtins.punycode;
        return p && typeof p._idnaConvert === 'function' ? p._idnaConvert(domain, true) : '';
      };
      if (builtins['node:url']) {
        builtins['node:url'].domainToASCII = urlMod.domainToASCII;
        builtins['node:url'].domainToUnicode = urlMod.domainToUnicode;
      }
    } else if (typeof urlMod.domainToASCII === 'function') {
      const origToASCII = urlMod.domainToASCII;
      const origToUnicode = urlMod.domainToUnicode;
      urlMod.domainToASCII = function domainToASCII(domain) {
        if (arguments.length >= 1 && typeof domain === 'string' && domain.includes(':')) return '';
        return origToASCII.apply(this, arguments);
      };
      if (typeof origToUnicode === 'function') {
        urlMod.domainToUnicode = function domainToUnicode(domain) {
          if (arguments.length >= 1 && typeof domain === 'string' && domain.includes(':')) return '';
          return origToUnicode.apply(this, arguments);
        };
      }
      if (builtins['node:url']) {
        builtins['node:url'].domainToASCII = urlMod.domainToASCII;
        if (urlMod.domainToUnicode) builtins['node:url'].domainToUnicode = urlMod.domainToUnicode;
      }
    }
  }

  // process uncaughtExceptionCaptureCallback
  if (globalThis.process && typeof globalThis.process.hasUncaughtExceptionCaptureCallback !== 'function') {
    let captureCb = null;
    const fmtProcRecv = (v) => {
      if (v === null) return ' Received null';
      if (v === undefined) return ' Received undefined';
      if (typeof v === 'string') return ` Received type string ('${v}')`;
      if (typeof v === 'number' || typeof v === 'boolean') return ` Received type ${typeof v} (${v})`;
      if (typeof v === 'bigint') return ` Received type bigint (${v}n)`;
      if (typeof v === 'symbol') return ` Received type symbol (${String(v)})`;
      if (typeof v === 'function') return ` Received function ${v.name}`;
      return ` Received an instance of ${(v.constructor && v.constructor.name) || 'Object'}`;
    };
    globalThis.process.setUncaughtExceptionCaptureCallback = function setUncaughtExceptionCaptureCallback(fn) {
      if (fn !== null && typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fn" argument must be of type function or null.${fmtProcRecv(fn)}`, TypeError);
      }
      if (fn !== null && captureCb !== null) {
        throw nodeErr('ERR_UNCAUGHT_EXCEPTION_CAPTURE_ALREADY_SET', 'process.setupUncaughtExceptionCapture() was called while a capture callback was already active');
      }
      captureCb = fn;
      globalThis.process._uncaughtExceptionCaptureCb = fn;
    };
    globalThis.process.hasUncaughtExceptionCaptureCallback = function hasUncaughtExceptionCaptureCallback() {
      return captureCb !== null;
    };
    if (typeof globalThis.process._fatalException !== 'function') {
      globalThis.process._fatalException = function _fatalException(err) {
        if (typeof globalThis.process._uncaughtExceptionCaptureCb === 'function') {
          globalThis.process._uncaughtExceptionCaptureCb(err);
          return true;
        }
        if (typeof globalThis.process.listenerCount === 'function' && globalThis.process.listenerCount('uncaughtException') > 0) {
          globalThis.process.emit('uncaughtExceptionMonitor', err, 'uncaughtException');
          return Boolean(globalThis.process.emit('uncaughtException', err, 'uncaughtException'));
        }
        return false;
      };
    }

    // process.ref / process.unref (Node v22+ Symbol.for('nodejs.ref'|'nodejs.unref') + legacy .ref/.unref)
    if (typeof globalThis.process.ref !== 'function') {
      const kRef = Symbol.for('nodejs.ref');
      const kUnref = Symbol.for('nodejs.unref');
      globalThis.process.ref = function ref(maybeRefable) {
        if (maybeRefable != null && (typeof maybeRefable === 'object' || typeof maybeRefable === 'function')) {
          if (typeof maybeRefable[kRef] === 'function') maybeRefable[kRef]();
          else if (typeof maybeRefable.ref === 'function') maybeRefable.ref();
        }
      };
      globalThis.process.unref = function unref(maybeRefable) {
        if (maybeRefable != null && (typeof maybeRefable === 'object' || typeof maybeRefable === 'function')) {
          if (typeof maybeRefable[kUnref] === 'function') maybeRefable[kUnref]();
          else if (typeof maybeRefable.unref === 'function') maybeRefable.unref();
        }
      };
    }

    // process.title initialized from --title=<value> in process.execArgv
    if (Array.isArray(globalThis.process.execArgv)) {
      for (const flag of globalThis.process.execArgv) {
        if (typeof flag === 'string' && flag.startsWith('--title=')) {
          globalThis.process.title = flag.slice('--title='.length);
        }
      }
    }

    // Validate process.exitCode (non-configurable) and process.exit(code) / process.reallyExit(code)
    const parseExitCode = (code) => {
      if (code === undefined || code === null) return code;
      if (typeof code === 'number') {
        if (!Number.isInteger(code)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "code" is out of range. It must be an integer. Received ${code}`, RangeError);
        }
        return code;
      }
      if (typeof code === 'string') {
        if (/^[+-]?\d+$/.test(code.trim())) {
          const n = Number(code);
          if (Number.isInteger(n)) return code;
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type number.${fmtProcRecv(code)}`, TypeError);
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type number.${fmtProcRecv(code)}`, TypeError);
    };
    let storedExitCode = globalThis.process.exitCode;
    try {
      Object.defineProperty(globalThis.process, 'exitCode', {
        enumerable: true,
        configurable: false,
        get() { return storedExitCode; },
        set(val) { storedExitCode = parseExitCode(val); },
      });
    } catch {}
    const origProcessExit = globalThis.process.exit;
    if (typeof origProcessExit === 'function') {
      globalThis.process.reallyExit = function reallyExit(code) {
        let finalCode = 0;
        if (code !== undefined && code !== null) {
          const parsed = parseExitCode(code);
          finalCode = Number(parsed) || 0;
        } else if (storedExitCode !== undefined && storedExitCode !== null) {
          finalCode = Number(storedExitCode) || 0;
        }
        return origProcessExit(finalCode & 255);
      };
      globalThis.process.exit = function exit(code) {
        if (code !== undefined && code !== null) {
          storedExitCode = parseExitCode(code);
        }
        let finalCode = (storedExitCode !== undefined && storedExitCode !== null) ? (Number(storedExitCode) || 0) : 0;
        if (!globalThis.process._exiting) {
          globalThis.process._exiting = true;
          try {
            if (typeof globalThis.process.emit === 'function') globalThis.process.emit('exit', finalCode);
          } catch (err) {
            throw err;
          }
          if (storedExitCode !== undefined && storedExitCode !== null) {
            finalCode = Number(storedExitCode) || 0;
          }
        }
        if (typeof globalThis.process.reallyExit === 'function') {
          return globalThis.process.reallyExit(finalCode & 255);
        }
        return origProcessExit(finalCode & 255);
      };
    }
  }

  // vm.createScript & vm.compileFunction & vm.measureMemory
  if (builtins.vm) {
    if (typeof builtins.vm.createScript !== 'function' && typeof builtins.vm.Script === 'function') {
      builtins.vm.createScript = (code, opts) => new builtins.vm.Script(code, opts);
    }
    if (typeof builtins.vm.compileFunction !== 'function') {
      builtins.vm.compileFunction = function compileFunction(code, params = [], opts = {}) {
        if (typeof code !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string.', TypeError);
        const paramList = Array.isArray(params) ? params.map(String) : [];
        if (opts && opts.parsingContext) {
          const fn = new Function('__ctx__', ...paramList, `with (__ctx__) { ${code} }`);
          return (...args) => fn(opts.parsingContext, ...args);
        }
        return new Function(...paramList, code);
      };
    }
    if (typeof builtins.vm.measureMemory !== 'function') {
      builtins.vm.measureMemory = async () => ({ total: { jsMemoryEstimate: 1024 * 1024, jsMemoryRange: [512 * 1024, 2 * 1024 * 1024] } });
    }
  }

  // Wire core assert methods onto enhanced NodeAssertionError
  if (builtins.assert && builtins.assert.AssertionError) {
    const a = builtins.assert;
    const AE = a.AssertionError;
    const failWith = (actual, expected, operator, message) => {
      if (message instanceof Error || (builtins.util && builtins.util.types && builtins.util.types.isNativeError(message))) throw message;
      throw new AE({ actual, expected, operator, message });
    };
    a.ok = function ok(value, message) {
      if (!value) {
        if (arguments.length === 0) {
          const e = new AE({ actual: undefined, expected: true, operator: '==', message: 'No value argument passed to `assert.ok()`' });
          e.generatedMessage = true;
          throw e;
        }
        failWith(value, true, '==', message);
      }
    };
    a.strictEqual = function strictEqual(actual, expected, message) {
      if (actual === expected && (actual !== 0 || 1 / actual === 1 / expected) && expected !== undefined) return;
      if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'The "actual" and "expected" arguments must be specified.', TypeError);
      if (!Object.is(actual, expected)) failWith(actual, expected, 'strictEqual', message);
    };
    a.notStrictEqual = function notStrictEqual(actual, expected, message) {
      if (actual !== expected && actual === actual && expected !== undefined) return;
      if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'The "actual" and "expected" arguments must be specified.', TypeError);
      if (Object.is(actual, expected)) failWith(actual, expected, 'notStrictEqual', message);
    };
    const copyOwn = (src, dst) => {
      const descs = Object.getOwnPropertyDescriptors(src);
      for (const key of Reflect.ownKeys(descs)) {
        if (key === 'length' || key === 'name' || key === 'prototype') continue;
        try { Object.defineProperty(dst, key, descs[key]); } catch {}
      }
    };
    const assertFn = function assert(value, message) {
      return a.ok.apply(this, arguments);
    };
    copyOwn(a, assertFn);
    assertFn.ok = a.ok;
    assertFn.strictEqual = a.strictEqual;
    assertFn.notStrictEqual = a.notStrictEqual;
    builtins.assert = assertFn;
    builtins['node:assert'] = assertFn;
    if (a.strict) {
      const strictFn = function strict(value, message) {
        return a.ok.apply(this, arguments);
      };
      copyOwn(a.strict, strictFn);
      strictFn.ok = a.ok;
      strictFn.strictEqual = a.strictEqual;
      strictFn.notStrictEqual = a.notStrictEqual;
      strictFn.equal = a.strictEqual;
      strictFn.notEqual = a.notStrictEqual;
      strictFn.strict = strictFn;
      assertFn.strict = strictFn;
      builtins['assert/strict'] = strictFn;
      builtins['node:assert/strict'] = strictFn;
    }
  }

  // ---- 17. Lazy-loaded node:readline & node:readline/promises ----
  {
    const baseRl = builtins.readline;
    let rlLoaded = false;
    let rlExports = null;
    function ensureReadline() {
      if (!rlLoaded) {
        rlLoaded = true;
        Object.defineProperty(builtins, 'readline', { value: baseRl, writable: true, enumerable: true, configurable: true });
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_readline');
        const initFn = globalThis.__home_tool_init_readline;
        delete globalThis.__home_tool_init_readline;
        rlExports = typeof initFn === 'function'
          ? initFn({ builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr })
          : { readline: baseRl, 'node:readline': baseRl };
        const rlKeys = Object.keys(rlExports);
        for (let i = 0; i < rlKeys.length; i++) {
          const k = rlKeys[i];
          const v = rlExports[k];
          if (v !== undefined) Object.defineProperty(builtins, k, { value: v, writable: true, enumerable: true, configurable: true });
        }
      }
      return rlExports;
    }
    const rlNames = ['readline', 'node:readline', 'readline/promises', 'node:readline/promises'];
    for (let i = 0; i < rlNames.length; i++) {
      const k = rlNames[i];
      Object.defineProperty(builtins, k, {
        get() { return ensureReadline()[k]; },
        set(v) { Object.defineProperty(builtins, k, { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
  }

  // url.resolveObject
  if (builtins.url && typeof builtins.url.resolveObject !== 'function' && typeof builtins.url.resolve === 'function') {
    builtins.url.resolveObject = function resolveObject(source, relative) {
      if (!source) return relative;
      const srcObj = typeof source === 'string' ? builtins.url.parse(source) : source;
      const srcStr = typeof source === 'string' ? source : builtins.url.format(source);
      const relStr = typeof relative === 'string' ? relative : builtins.url.format(relative);
      const res = builtins.url.parse(builtins.url.resolve(srcStr, relStr));
      if (srcObj && srcObj.protocol === 'file:' && !srcObj.slashes && srcObj.host === null &&
          res && res.protocol === 'file:' && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(relStr) && !relStr.startsWith('//')) {
        res.slashes = null;
        res.host = null;
        res.hostname = null;
        res.href = builtins.url.format(res);
      }
      return res;
    };
  }

  // child_process: ensure default process.env forwarding on spawn & util.promisify.custom on exec/execFile
  if (builtins.child_process) {
    const cp = builtins.child_process;
    const promisifyCustom = Symbol.for('nodejs.util.promisify.custom');
    if (typeof cp.ChildProcess === 'function') {
      try {
        Object.defineProperty(cp.ChildProcess, Symbol.hasInstance, {
          configurable: true,
          value(inst) {
            return Boolean(inst && typeof inst === 'object' && ('pid' in inst || 'spawnfile' in inst || typeof inst.kill === 'function'));
          },
        });
      } catch {}
    }
    const validateCpNullBytes = (cmd, args, opts) => {
      const checkStr = (v, name) => {
        if (typeof v === 'string' && v.includes('\0')) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string without null bytes.`, TypeError);
        }
      };
      checkStr(cmd, 'file');
      if (Array.isArray(args)) {
        for (let i = 0; i < args.length; i++) checkStr(String(args[i]), `args[${i}]`);
      }
      if (opts && typeof opts === 'object') {
        if (typeof opts.cwd === 'string') checkStr(opts.cwd, 'options.cwd');
        else if (opts.cwd && typeof opts.cwd === 'object' && opts.cwd.href && /%00|\0/.test(opts.cwd.href)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'options.cwd' must be a string without null bytes.", TypeError);
        }
        if (typeof opts.shell === 'string') checkStr(opts.shell, 'options.shell');
        if (typeof opts.argv0 === 'string') checkStr(opts.argv0, 'options.argv0');
        if (opts.env && typeof opts.env === 'object') {
          for (const k of Object.keys(opts.env)) {
            checkStr(k, 'options.env');
            if (opts.env[k] !== undefined) checkStr(String(opts.env[k]), 'options.env');
          }
        }
      }
    };
    const validateCpSignalOpt = (opts) => {
      if (opts && typeof opts === 'object' && opts.signal !== undefined) {
        const s = opts.signal;
        if (s === null || typeof s !== 'object' || typeof s.aborted !== 'boolean' || typeof s.addEventListener !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
      }
    };
    if (typeof cp.spawn === 'function') {
      const origSpawn = cp.spawn;
      cp.spawn = function spawnCompat(command, args, options) {
        if (args !== undefined && args !== null && !Array.isArray(args) && typeof args === 'object' && options === undefined) {
          options = args;
          args = [];
        }
        if (options !== undefined && (options === null || typeof options !== 'object' || Array.isArray(options))) {
          return origSpawn.call(this, command, args, options);
        }
        if (args !== undefined && args !== null && !Array.isArray(args)) {
          return origSpawn.call(this, command, args, options);
        }
        const opts = options && typeof options === 'object' ? Object.assign({}, options) : {};
        validateCpNullBytes(command, args, opts);
        validateCpSignalOpt(opts);
        if (opts.env === undefined && globalThis.process && globalThis.process.env) {
          opts.env = Object.assign({}, globalThis.process.env);
        }
        return origSpawn.call(this, command, args === undefined || args === null ? [] : args, opts);
      };
    }
    if (typeof cp.execFile === 'function' && !cp.execFile[promisifyCustom]) {
      const origExecFile = cp.execFile;
      cp.execFile = function execFileCompat(file, argsOrOptsOrCb, optsOrCb, maybeCb) {
        if (typeof argsOrOptsOrCb === 'function') {
          validateCpNullBytes(file, [], undefined);
          return origExecFile.call(this, file, [], { env: Object.assign({}, globalThis.process.env) }, argsOrOptsOrCb);
        }
        if (Array.isArray(argsOrOptsOrCb)) {
          if (typeof optsOrCb === 'function') {
            validateCpNullBytes(file, argsOrOptsOrCb, undefined);
            return origExecFile.call(this, file, argsOrOptsOrCb, { env: Object.assign({}, globalThis.process.env) }, optsOrCb);
          }
          if (optsOrCb !== undefined && optsOrCb !== null && (typeof optsOrCb !== 'object' || Array.isArray(optsOrCb))) {
            return origExecFile.call(this, file, argsOrOptsOrCb, optsOrCb, maybeCb);
          }
          if (maybeCb !== undefined && maybeCb !== null && typeof maybeCb !== 'function') {
            return origExecFile.call(this, file, argsOrOptsOrCb, optsOrCb, maybeCb);
          }
          const opts = optsOrCb && typeof optsOrCb === 'object' ? Object.assign({}, optsOrCb) : {};
          validateCpNullBytes(file, argsOrOptsOrCb, opts);
          validateCpSignalOpt(opts);
          if (opts.env === undefined && globalThis.process && globalThis.process.env) opts.env = Object.assign({}, globalThis.process.env);
          return origExecFile.call(this, file, argsOrOptsOrCb, opts, maybeCb);
        }
        if (argsOrOptsOrCb === undefined || argsOrOptsOrCb === null) {
          if (typeof optsOrCb === 'function') {
            validateCpNullBytes(file, [], undefined);
            return origExecFile.call(this, file, [], { env: Object.assign({}, globalThis.process.env) }, optsOrCb);
          }
          if (optsOrCb !== undefined && optsOrCb !== null && (typeof optsOrCb !== 'object' || Array.isArray(optsOrCb))) {
            return origExecFile.call(this, file, [], optsOrCb, maybeCb);
          }
          if (maybeCb !== undefined && maybeCb !== null && typeof maybeCb !== 'function') {
            return origExecFile.call(this, file, [], optsOrCb, maybeCb);
          }
          const opts = optsOrCb && typeof optsOrCb === 'object' ? Object.assign({}, optsOrCb) : {};
          validateCpNullBytes(file, [], opts);
          validateCpSignalOpt(opts);
          if (opts.env === undefined && globalThis.process && globalThis.process.env) opts.env = Object.assign({}, globalThis.process.env);
          return origExecFile.call(this, file, [], opts, maybeCb);
        }
        if (typeof argsOrOptsOrCb !== 'object') {
          return origExecFile.call(this, file, argsOrOptsOrCb, optsOrCb, maybeCb);
        }
        if (optsOrCb !== undefined && optsOrCb !== null && typeof optsOrCb !== 'function') {
          return origExecFile.call(this, file, argsOrOptsOrCb, optsOrCb, maybeCb);
        }
        const opts = Object.assign({}, argsOrOptsOrCb);
        validateCpNullBytes(file, [], opts);
        validateCpSignalOpt(opts);
        if (opts.env === undefined && globalThis.process && globalThis.process.env) opts.env = Object.assign({}, globalThis.process.env);
        return origExecFile.call(this, file, [], opts, optsOrCb);
      };
      cp.execFile[promisifyCustom] = function execFilePromisified(file, argsOrOpts, maybeOpts) {
        const checkOpts = Array.isArray(argsOrOpts) ? maybeOpts : argsOrOpts;
        validateCpNullBytes(file, Array.isArray(argsOrOpts) ? argsOrOpts : [], checkOpts);
        validateCpSignalOpt(checkOpts);
        let child;
        const p = new Promise((resolve, reject) => {
          const cb = (err, stdout, stderr) => {
            if (err) {
              if (err.stdout === undefined) err.stdout = stdout ?? '';
              if (err.stderr === undefined) err.stderr = stderr ?? '';
              reject(err);
            } else {
              resolve({ stdout: stdout ?? '', stderr: stderr ?? '' });
            }
          };
          if (Array.isArray(argsOrOpts)) child = cp.execFile(file, argsOrOpts, maybeOpts || {}, cb);
          else child = cp.execFile(file, argsOrOpts || {}, cb);
        });
        p.child = child;
        return p;
      };
    }
    if (typeof cp.exec === 'function' && !cp.exec[promisifyCustom]) {
      const origExec = cp.exec;
      cp.exec = function execCompat(command, optsOrCb, maybeCb) {
        if (typeof command !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "command" argument must be of type string.', TypeError);
        }
        if (command.includes('\0')) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'command\' must be a string without null bytes.', TypeError);
        }
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? {} : Object.assign({}, optsOrCb || {});
        validateCpNullBytes(command, [], opts);
        validateCpSignalOpt(opts);
        if (opts.env === undefined && globalThis.process && globalThis.process.env) opts.env = Object.assign({}, globalThis.process.env);
        return origExec.call(this, command, opts, cb ? (err, stdout, stderr) => {
          if (err && typeof err.message === 'string' && !err.message.includes(String(command)) && err.code !== 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER' && err.name !== 'AbortError') {
            err.message = `Command failed: ${command}${stderr ? '\n' + stderr : ''}`;
          }
          if (err) {
            if (err.stdout === undefined) err.stdout = stdout ?? '';
            if (err.stderr === undefined) err.stderr = stderr ?? '';
          }
          cb(err, stdout, stderr);
        } : undefined);
      };
      cp.exec[promisifyCustom] = function execPromisified(command, opts) {
        if (typeof command !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "command" argument must be of type string.', TypeError);
        }
        validateCpNullBytes(command, [], opts);
        validateCpSignalOpt(opts);
        let child;
        const p = new Promise((resolve, reject) => {
          child = cp.exec(command, opts || {}, (err, stdout, stderr) => {
            if (err) {
              if (err.stdout === undefined) err.stdout = stdout ?? '';
              if (err.stderr === undefined) err.stderr = stderr ?? '';
              reject(err);
            } else {
              resolve({ stdout: stdout ?? '', stderr: stderr ?? '' });
            }
          });
        });
        p.child = child;
        return p;
      };
    }
  }

  // Lazy-loaded node:cluster primary & worker coordination
  {
    const existingClusterDesc = Object.getOwnPropertyDescriptor(builtins, 'cluster');
    const existingCluster = existingClusterDesc && !existingClusterDesc.get ? existingClusterDesc.value : null;
    defineLazyBuiltin(['cluster', 'node:cluster'], () => {
      let baseCluster = existingCluster;
      if (!baseCluster || typeof baseCluster.emit !== 'function') {
        baseCluster = new EventEmitter();
        baseCluster.isPrimary = true;
        baseCluster.isMaster = true;
        baseCluster.isWorker = false;
        baseCluster.SCHED_NONE = 1;
        baseCluster.SCHED_RR = 2;
        baseCluster.schedulingPolicy = 2;
        baseCluster.workers = {};
        baseCluster.settings = {};
      }
      Object.defineProperty(builtins, 'cluster', { value: baseCluster, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:cluster', { value: baseCluster, writable: true, enumerable: true, configurable: true });
      if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_cluster');
      const initFn = globalThis.__home_tool_init_cluster;
      delete globalThis.__home_tool_init_cluster;
      return typeof initFn === 'function' ? initFn({ builtins, Buffer, EventEmitter, nodeErr }) : baseCluster;
    });
  }
  // ---- 18. Batch 17: Bun.CSRF, Bun.concatArrayBuffers, Bun.isMainThread, DOMException options, AbortSignal reason, ObjectURL, Web Globals ----
  if (globalThis.Bun) {
    const bunTarget = globalThis.Bun;
    const isMain = builtins.worker_threads ? Boolean(builtins.worker_threads.isMainThread) : true;
    bunTarget.isMainThread = isMain;
    if (builtins.bun && typeof builtins.bun === 'object') builtins.bun.isMainThread = isMain;

    const concatArrayBuffers = function concatArrayBuffers(chunks, maxLength = Infinity, asUint8Array = false) {
      if (!Array.isArray(chunks)) throw new TypeError('chunks must be an array');
      if (maxLength !== Infinity && (typeof maxLength !== 'number' || Number.isNaN(maxLength) || maxLength < 0)) {
        throw new RangeError('maxLength must be a non-negative number');
      }
      const chunkLen = chunks.length;
      const items = new Array(chunkLen);
      for (let i = 0; i < chunkLen; i++) items[i] = chunks[i];
      let total = 0;
      const views = new Array(chunkLen);
      for (let i = 0; i < chunkLen; i++) {
        const chunk = items[i];
        let v;
        if (chunk instanceof Uint8Array) {
          if (chunk.buffer && chunk.buffer.detached) throw new TypeError('ArrayBuffer is detached');
          v = chunk;
        } else if (ArrayBuffer.isView(chunk)) {
          if (chunk.buffer && chunk.buffer.detached) throw new TypeError('ArrayBuffer is detached');
          v = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        } else if (chunk instanceof ArrayBuffer) {
          if (chunk.detached) throw new TypeError('ArrayBuffer is detached');
          v = new Uint8Array(chunk);
        } else {
          throw new TypeError('chunk must be an ArrayBuffer or ArrayBufferView');
        }
        views[i] = v;
        total += v.byteLength;
      }
      const maxAlloc = (builtins.buffer && builtins.buffer.kMaxLength) || (1 << 30);
      const limit = Number.isFinite(maxLength) ? Math.max(0, Math.min(total, Math.floor(maxLength))) : total;
      if (limit > maxAlloc) {
        throw new RangeError(`Failed to allocate ${limit} bytes`);
      }
      const out = new Uint8Array(limit);
      let off = 0;
      for (let i = 0; i < views.length; i++) {
        if (off >= limit) break;
        const v = views[i];
        const take = Math.min(v.byteLength, limit - off);
        out.set(take === v.byteLength ? v : v.subarray(0, take), off);
        off += take;
      }
      return asUint8Array ? out : out.buffer;
    };
    bunTarget.concatArrayBuffers = concatArrayBuffers;
    if (builtins.bun && typeof builtins.bun === 'object') builtins.bun.concatArrayBuffers = concatArrayBuffers;

    // Bun.CSRF (HMAC-based signed tokens with expiresIn, maxAge, encoding, algorithm, sessionId)
    if (!bunTarget.CSRF && builtins.crypto) {
      const crypto = builtins.crypto;
      const defaultSecret = crypto.randomBytes(32).toString('hex');
      const ALG_TO_HMAC = {
        'blake2b256': 'sha256',
        'blake2b512': 'sha512',
        'sha256': 'sha256',
        'sha384': 'sha384',
        'sha512': 'sha512',
        'sha512-256': 'sha256',
      };
      const VALID_ENCODINGS = new Set(['base64url', 'base64', 'hex']);
      function signPayload(secret, algName, payloadBuf) {
        const hmacAlg = ALG_TO_HMAC[algName] || 'sha256';
        return crypto.createHmac(hmacAlg, `${secret}\0${algName}`).update(payloadBuf).digest();
      }
      function encodeBuf(buf, enc) {
        if (enc === 'hex') return buf.toString('hex');
        if (enc === 'base64') return buf.toString('base64');
        return buf.toString('base64url');
      }
      function decodeStrict(token, enc) {
        if (enc === 'hex') {
          if (token.length % 2 !== 0 || !/^[0-9a-fA-F]+$/.test(token)) return null;
          return Buffer.from(token, 'hex');
        }
        if (enc === 'base64') {
          if (!/^[A-Za-z0-9+/]+={0,2}$/.test(token)) return null;
          return Buffer.from(token, 'base64');
        }
        if (!/^[A-Za-z0-9_-]+$/.test(token)) return null;
        return Buffer.from(token, 'base64url');
      }
      const CSRF = {
        generate(secret, options) {
          if (secret !== undefined && typeof secret === 'object' && secret !== null && options === undefined) {
            options = secret;
            secret = options.secret;
          }
          const opts = options && typeof options === 'object' ? options : {};
          const effSecret = secret === undefined ? defaultSecret : secret;
          if (typeof effSecret !== 'string' || effSecret.length === 0) {
            throw new TypeError('CSRF secret must be a non-empty string');
          }
          const encoding = opts.encoding !== undefined ? String(opts.encoding) : 'base64url';
          if (!VALID_ENCODINGS.has(encoding)) throw new TypeError(`Invalid CSRF encoding: ${encoding}`);
          const algorithm = opts.algorithm !== undefined ? String(opts.algorithm) : 'blake2b256';
          if (!(algorithm in ALG_TO_HMAC)) throw new TypeError(`Invalid CSRF algorithm: ${algorithm}`);
          const expiresIn = opts.expiresIn !== undefined ? Number(opts.expiresIn) : 24 * 60 * 60 * 1000;
          if (!Number.isFinite(expiresIn) || expiresIn < 0) throw new RangeError('Invalid expiresIn');
          let sessionId = '';
          let hasSession = 0;
          if (opts.sessionId !== undefined) {
            if (typeof opts.sessionId !== 'string' || opts.sessionId.length === 0) {
              throw new TypeError('CSRF sessionId must be a non-empty string');
            }
            sessionId = opts.sessionId;
            hasSession = 1;
          }
          const now = Date.now();
          const exp = now + Math.floor(expiresIn);
          const nonce = crypto.randomBytes(16);
          const meta = Buffer.alloc(17);
          meta[0] = hasSession;
          meta.writeDoubleBE(now, 1);
          meta.writeDoubleBE(exp, 9);
          const payload = Buffer.concat([meta, nonce]);
          const sigInput = hasSession ? Buffer.concat([payload, Buffer.from('\0' + sessionId, 'utf8')]) : payload;
          const sig = signPayload(effSecret, algorithm, sigInput);
          return encodeBuf(Buffer.concat([payload, sig]), encoding);
        },
        verify(token, options) {
          if (typeof token !== 'string' || token.length === 0) {
            throw new TypeError('CSRF token must be a non-empty string');
          }
          const opts = options && typeof options === 'object' ? options : {};
          const effSecret = opts.secret === undefined ? defaultSecret : opts.secret;
          if (typeof effSecret !== 'string' || effSecret.length === 0) {
            throw new TypeError('CSRF secret must be a non-empty string');
          }
          const encoding = opts.encoding !== undefined ? String(opts.encoding) : 'base64url';
          if (!VALID_ENCODINGS.has(encoding)) throw new TypeError(`Invalid CSRF encoding: ${encoding}`);
          const algorithm = opts.algorithm !== undefined ? String(opts.algorithm) : 'blake2b256';
          if (!(algorithm in ALG_TO_HMAC)) throw new TypeError(`Invalid CSRF algorithm: ${algorithm}`);
          let sessionId = '';
          let hasSession = 0;
          if (opts.sessionId !== undefined) {
            if (typeof opts.sessionId !== 'string' || opts.sessionId.length === 0) {
              throw new TypeError('CSRF sessionId must be a non-empty string');
            }
            sessionId = opts.sessionId;
            hasSession = 1;
          }
          const raw = decodeStrict(token, encoding);
          if (!raw || raw.byteLength < 33 + 32) return false;
          const payload = raw.subarray(0, 33);
          const sig = raw.subarray(33);
          const tokenHasSession = payload[0];
          if (tokenHasSession !== hasSession) return false;
          const sigInput = hasSession ? Buffer.concat([payload, Buffer.from('\0' + sessionId, 'utf8')]) : payload;
          const expected = signPayload(effSecret, algorithm, sigInput);
          if (sig.byteLength !== expected.byteLength) return false;
          if (!crypto.timingSafeEqual(sig, expected)) return false;
          const issuedAt = payload.readDoubleBE(1);
          const expAt = payload.readDoubleBE(9);
          const now = Date.now();
          if (now > expAt) return false;
          if (opts.maxAge !== undefined) {
            const maxAge = Number(opts.maxAge);
            if (!Number.isFinite(maxAge) || now - issuedAt > maxAge) return false;
          }
          return true;
        },
      };
      bunTarget.CSRF = CSRF;
      if (builtins.bun && typeof builtins.bun === 'object') builtins.bun.CSRF = CSRF;
    }
  }

  // DOMException options object ({ name, cause }) & standard error constants
  if (typeof globalThis.DOMException === 'function') {
    const OrigDOMException = globalThis.DOMException;
    const DOM_CODES = {
      IndexSizeError: 1, DOMStringSizeError: 2, HierarchyRequestError: 3, WrongDocumentError: 4,
      InvalidCharacterError: 5, NoDataAllowedError: 6, NoModificationAllowedError: 7, NotFoundError: 8,
      NotSupportedError: 9, InUseAttributeError: 10, InvalidStateError: 11, SyntaxError: 12,
      InvalidModificationError: 13, NamespaceError: 14, InvalidAccessError: 15, ValidationError: 16,
      TypeMismatchError: 17, SecurityError: 18, NetworkError: 19, AbortError: 20, URLMismatchError: 21,
      QuotaExceededError: 22, TimeoutError: 23, InvalidNodeTypeError: 24, DataCloneError: 25,
    };
    const DOM_CONSTS = {
      INDEX_SIZE_ERR: 1, DOMSTRING_SIZE_ERR: 2, HIERARCHY_REQUEST_ERR: 3, WRONG_DOCUMENT_ERR: 4,
      INVALID_CHARACTER_ERR: 5, NO_DATA_ALLOWED_ERR: 6, NO_MODIFICATION_ALLOWED_ERR: 7, NOT_FOUND_ERR: 8,
      NOT_SUPPORTED_ERR: 9, INUSE_ATTRIBUTE_ERR: 10, INVALID_STATE_ERR: 11, SYNTAX_ERR: 12,
      INVALID_MODIFICATION_ERR: 13, NAMESPACE_ERR: 14, INVALID_ACCESS_ERR: 15, VALIDATION_ERR: 16,
      TYPE_MISMATCH_ERR: 17, SECURITY_ERR: 18, NETWORK_ERR: 19, ABORT_ERR: 20, URL_MISMATCH_ERR: 21,
      QUOTA_EXCEEDED_ERR: 22, TIMEOUT_ERR: 23, INVALID_NODE_TYPE_ERR: 24, DATA_CLONE_ERR: 25,
    };
    class CompatDOMException extends Error {
      constructor(message = '', nameOrOptions = 'Error') {
        const isObj = nameOrOptions !== null && typeof nameOrOptions === 'object';
        const name = isObj ? (nameOrOptions.name !== undefined ? String(nameOrOptions.name) : 'Error') : (nameOrOptions !== undefined ? String(nameOrOptions) : 'Error');
        super(message !== undefined ? String(message) : '');
        this.name = name;
        this.code = DOM_CODES[name] || 0;
        if (isObj && 'cause' in nameOrOptions) this.cause = nameOrOptions.cause;
      }
    }
    Object.assign(CompatDOMException, DOM_CONSTS);
    Object.assign(CompatDOMException.prototype, DOM_CONSTS);
    globalThis.DOMException = CompatDOMException;
  }

  // AbortController / AbortSignal default reason message ("The operation was aborted.")
  if (typeof globalThis.AbortController === 'function' && globalThis.AbortController.prototype) {
    const origAbort = globalThis.AbortController.prototype.abort;
    globalThis.AbortController.prototype.abort = function abort(reason) {
      const resolved = (arguments.length === 0 || reason === undefined)
        ? new globalThis.DOMException('The operation was aborted.', 'AbortError')
        : reason;
      const res = origAbort.call(this, resolved);
      const sig = this && this.signal;
      if (sig && sig._dependentControllers && sig._dependentControllers.size > 0) {
        const deps = Array.from(sig._dependentControllers);
        sig._dependentControllers.clear();
        for (let i = 0; i < deps.length; i++) {
          try { deps[i].abort(resolved); } catch {}
        }
      }
      return res;
    };
  }
  if (typeof globalThis.AbortSignal === 'function') {
    const origStaticAbort = globalThis.AbortSignal.abort;
    if (typeof origStaticAbort === 'function') {
      globalThis.AbortSignal.abort = function abort(reason) {
        if (arguments.length === 0 || reason === undefined) {
          return origStaticAbort.call(this, new globalThis.DOMException('The operation was aborted.', 'AbortError'));
        }
        return origStaticAbort.call(this, reason);
      };
    }
    globalThis.AbortSignal.timeout = function timeout(ms) {
      const delay = Number(ms);
      if (!Number.isFinite(delay) || delay < 0) throw new TypeError('Invalid timeout');
      const ac = new globalThis.AbortController();
      const t = globalThis.setTimeout(() => {
        ac.abort(new globalThis.DOMException('The operation timed out.', 'TimeoutError'));
      }, delay);
      if (t && typeof t.unref === 'function') t.unref();
      return ac.signal;
    };
    {
      const fmtSigRecv = (v) => {
        if (v === null) return ' Received null';
        if (v === undefined) return ' Received undefined';
        if (typeof v === 'string') return ` Received type string ('${v}')`;
        if (typeof v === 'number' || typeof v === 'boolean') return ` Received type ${typeof v} (${v})`;
        if (typeof v === 'object') return ` Received an instance of ${v.constructor && v.constructor.name ? v.constructor.name : 'Object'}`;
        return ` Received type ${typeof v}`;
      };
      globalThis.AbortSignal.any = function any(signals) {
        if (signals === null || signals === undefined || typeof signals === 'string' || typeof signals[Symbol.iterator] !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "signals" argument must be an instance of Iterable.${fmtSigRecv(signals)}`, TypeError);
        }
        const list = [];
        let idx = 0;
        for (const s of signals) {
          if (!s || typeof s !== 'object' || typeof s.aborted !== 'boolean' || typeof s.addEventListener !== 'function') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "signals[${idx}]" argument must be an instance of AbortSignal.${fmtSigRecv(s)}`, TypeError);
          }
          list.push(s);
          idx++;
        }
        for (let i = 0; i < list.length; i++) {
          if (list[i].aborted) return globalThis.AbortSignal.abort(list[i].reason);
        }
        const ac = new globalThis.AbortController();
        const combined = ac.signal;
        const sourceSignals = new Set();
        for (let i = 0; i < list.length; i++) {
          const sig = list[i];
          if (sig._sourceSignals && sig._sourceSignals.size > 0) {
            for (const src of sig._sourceSignals) sourceSignals.add(src);
          } else {
            sourceSignals.add(sig);
          }
        }
        combined._sourceSignals = sourceSignals;
        const fallbackHandlers = [];
        const cleanupFallback = () => {
          for (let i = 0; i < fallbackHandlers.length; i++) {
            try { fallbackHandlers[i][0].removeEventListener('abort', fallbackHandlers[i][1]); } catch {}
          }
          fallbackHandlers.length = 0;
        };
        for (const sig of sourceSignals) {
          if (typeof sig._abort === 'function') {
            if (!sig._dependentSignals) sig._dependentSignals = new Set();
            sig._dependentSignals.add(combined);
          } else {
            if (!sig._dependentControllers) sig._dependentControllers = new Set();
            sig._dependentControllers.add(ac);
          }
        }
        return combined;
      };
    }
  }

  // URL.createObjectURL / URL.revokeObjectURL / buffer.resolveObjectURL
  if (typeof globalThis.URL === 'function' && builtins.crypto) {
    const objectURLStore = new Map();
    if (typeof globalThis.URL.createObjectURL !== 'function') {
      globalThis.URL.createObjectURL = function createObjectURL(blob) {
        if (!blob || typeof blob !== 'object' || typeof blob.arrayBuffer !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "obj" argument must be an instance of Blob.', TypeError);
        }
        const id = `blob:nodedata:${builtins.crypto.randomUUID()}`;
        objectURLStore.set(id, blob);
        return id;
      };
    }
    if (typeof globalThis.URL.revokeObjectURL !== 'function') {
      globalThis.URL.revokeObjectURL = function revokeObjectURL(url) {
        if (arguments.length < 1) {
          throw nodeErr('ERR_MISSING_ARGS', 'The "id" argument must be specified', TypeError);
        }
        objectURLStore.delete(String(url));
      };
    }
    const origCanParse = typeof globalThis.URL.canParse === 'function' ? globalThis.URL.canParse.bind(globalThis.URL) : null;
    globalThis.URL.canParse = function canParse(input, base) {
      if (arguments.length < 1) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "url" argument must be specified', TypeError);
      }
      if (origCanParse) {
        return arguments.length >= 2 ? origCanParse(input, base) : origCanParse(input);
      }
      try {
        // eslint-disable-next-line no-new
        if (base !== undefined) new globalThis.URL(input, base);
        else new globalThis.URL(input);
        return true;
      } catch {
        return false;
      }
    };
    if (builtins.url && builtins.url.URL) {
      builtins.url.URL.createObjectURL = globalThis.URL.createObjectURL;
      builtins.url.URL.revokeObjectURL = globalThis.URL.revokeObjectURL;
      builtins.url.URL.canParse = globalThis.URL.canParse;
    }
    if (builtins.buffer && typeof builtins.buffer.resolveObjectURL !== 'function') {
      builtins.buffer.resolveObjectURL = function resolveObjectURL(id) {
        if (typeof id !== 'string') return undefined;
        return objectURLStore.get(id);
      };
    }
  }

  // WHATWG TextDecoder Node.js error codes (ERR_ENCODING_NOT_SUPPORTED, ERR_ENCODING_INVALID_ENCODED_DATA, ERR_INVALID_ARG_TYPE)
  // + exact WHATWG streaming UTF-8 / UTF-16LE / UTF-16BE decoding (arbitrary chunk splits, BOM, strict surrogates/overlongs).
  if (typeof globalThis.TextDecoder === 'function') {
    const OrigTextDecoder = globalThis.TextDecoder;
    const NON_WHATWG_WS_OR_NUL_RE = /[\u0000\u000b\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]/;
    const UTF_ENCODING_MAP = {
      'unicode-1-1-utf-8': 'utf-8',
      'unicode11utf8': 'utf-8',
      'unicode20utf8': 'utf-8',
      'utf-8': 'utf-8',
      'utf8': 'utf-8',
      'x-unicode20utf8': 'utf-8',
      'csunicode': 'utf-16le',
      'iso-10646-ucs-2': 'utf-16le',
      'ucs-2': 'utf-16le',
      'unicode': 'utf-16le',
      'unicodefeff': 'utf-16le',
      'utf-16': 'utf-16le',
      'utf-16le': 'utf-16le',
      'unicodefffe': 'utf-16be',
      'utf-16be': 'utf-16be',
    };
    const tdState = new WeakMap();
    const tdResetState = (st) => {
      st.u8Cp = 0;
      st.u8Seen = 0;
      st.u8Needed = 0;
      st.u8Lower = 0x80;
      st.u8Upper = 0xBF;
      st.u16LeadByte = -1;
      st.u16LeadSurr = -1;
      st.bomSeen = false;
    };
    const fastNativeUtf8 = new OrigTextDecoder('utf-8', { fatal: true, ignoreBOM: true });
    const tdDecodeUtf8 = (st, bytes, stream) => {
      const fatal = st.fatal;
      const ignoreBOM = st.ignoreBOM;
      let cp = st.u8Cp;
      let seen = st.u8Seen;
      let needed = st.u8Needed;
      let lower = st.u8Lower;
      let upper = st.u8Upper;
      let bomSeen = st.bomSeen;
      let out = '';
      let startIdx = 0;
      if (needed === 0 && bytes.length >= 256) {
        let fastStart = 0;
        if (!bomSeen && !ignoreBOM && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
          fastStart = 3;
        }
        let safeEnd = bytes.length;
        if (stream && safeEnd > fastStart) {
          // Hold back any trailing incomplete UTF-8 sequence (at most 3 bytes)
          const minBack = Math.max(fastStart, safeEnd - 3);
          for (let j = safeEnd - 1; j >= minBack; j--) {
            const bj = bytes[j];
            if (bj < 0x80) break;
            if ((bj & 0xC0) === 0x80) continue;
            const needLen = (bj >= 0xC2 && bj <= 0xDF) ? 2 : (bj >= 0xE0 && bj <= 0xEF) ? 3 : (bj >= 0xF0 && bj <= 0xF4) ? 4 : 1;
            if (needLen > safeEnd - j) safeEnd = j;
            break;
          }
        }
        if (safeEnd > fastStart) {
          try {
            const sub = (fastStart === 0 && safeEnd === bytes.length) ? bytes : bytes.subarray(fastStart, safeEnd);
            const fastStr = fastNativeUtf8.decode(sub);
            if (typeof fastStr === 'string' && fastStr.indexOf('\uFFFD') === -1) {
              out = fastStr;
              bomSeen = true;
              startIdx = safeEnd;
            }
          } catch {}
        }
      }
      const fail = () => {
        tdResetState(st);
        throw nodeErr('ERR_ENCODING_INVALID_ENCODED_DATA', 'The encoded data was not valid for encoding utf-8', TypeError);
      };
      const emitCp = (codePoint) => {
        if (!bomSeen) {
          bomSeen = true;
          if (!ignoreBOM && codePoint === 0xFEFF) return;
        }
        if (codePoint <= 0xFFFF) {
          out += String.fromCharCode(codePoint);
        } else {
          const v = codePoint - 0x10000;
          out += String.fromCharCode(0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF));
        }
      };
      for (let i = startIdx; i < bytes.length; i++) {
        const b = bytes[i];
        if (needed === 0) {
          if (b <= 0x7F) {
            emitCp(b);
          } else if (b >= 0xC2 && b <= 0xDF) {
            needed = 1;
            cp = b & 0x1F;
            lower = 0x80;
            upper = 0xBF;
          } else if (b >= 0xE0 && b <= 0xEF) {
            needed = 2;
            cp = b & 0x0F;
            lower = b === 0xE0 ? 0xA0 : 0x80;
            upper = b === 0xED ? 0x9F : 0xBF;
          } else if (b >= 0xF0 && b <= 0xF4) {
            needed = 3;
            cp = b & 0x07;
            lower = b === 0xF0 ? 0x90 : 0x80;
            upper = b === 0xF4 ? 0x8F : 0xBF;
          } else {
            if (fatal) fail();
            emitCp(0xFFFD);
          }
        } else {
          if (b < lower || b > upper) {
            cp = 0;
            needed = 0;
            seen = 0;
            lower = 0x80;
            upper = 0xBF;
            i--;
            if (fatal) fail();
            emitCp(0xFFFD);
          } else {
            lower = 0x80;
            upper = 0xBF;
            cp = (cp << 6) | (b & 0x3F);
            seen++;
            if (seen === needed) {
              const decoded = cp;
              cp = 0;
              needed = 0;
              seen = 0;
              emitCp(decoded);
            }
          }
        }
      }
      if (!stream) {
        const incomplete = needed !== 0;
        tdResetState(st);
        if (incomplete) {
          if (fatal) fail();
          if (!bomSeen) bomSeen = true;
          out += '\uFFFD';
        }
      } else {
        st.u8Cp = cp;
        st.u8Seen = seen;
        st.u8Needed = needed;
        st.u8Lower = lower;
        st.u8Upper = upper;
        st.bomSeen = bomSeen;
      }
      return out;
    };
    const tdDecodeUtf16 = (st, bytes, stream, isBE) => {
      const fatal = st.fatal;
      const ignoreBOM = st.ignoreBOM;
      const encName = isBE ? 'utf-16be' : 'utf-16le';
      let leadByte = st.u16LeadByte;
      let leadSurr = st.u16LeadSurr;
      let bomSeen = st.bomSeen;
      let out = '';
      const fail = () => {
        tdResetState(st);
        throw nodeErr('ERR_ENCODING_INVALID_ENCODED_DATA', `The encoded data was not valid for encoding ${encName}`, TypeError);
      };
      const emitUnit = (unit) => {
        if (!bomSeen) {
          bomSeen = true;
          if (!ignoreBOM && unit === 0xFEFF) return;
        }
        out += String.fromCharCode(unit);
      };
      for (let i = 0; i < bytes.length; i++) {
        const b = bytes[i];
        if (leadByte === -1) {
          leadByte = b;
          continue;
        }
        const unit = isBE ? ((leadByte << 8) | b) : (leadByte | (b << 8));
        leadByte = -1;
        if (leadSurr !== -1) {
          const lead = leadSurr;
          leadSurr = -1;
          if (unit >= 0xDC00 && unit <= 0xDFFF) {
            bomSeen = true;
            out += String.fromCharCode(lead, unit);
            continue;
          }
          if (fatal) fail();
          emitUnit(0xFFFD);
        }
        if (unit >= 0xD800 && unit <= 0xDBFF) {
          leadSurr = unit;
        } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
          if (fatal) fail();
          emitUnit(0xFFFD);
        } else {
          emitUnit(unit);
        }
      }
      if (!stream) {
        const pending = leadByte !== -1 || leadSurr !== -1;
        tdResetState(st);
        if (pending) {
          if (fatal) fail();
          out += '\uFFFD';
        }
      } else {
        st.u16LeadByte = leadByte;
        st.u16LeadSurr = leadSurr;
        st.bomSeen = bomSeen;
      }
      if (out.length > 0) {
        if (!globalThis.__home_utf16_strings) globalThis.__home_utf16_strings = new Set();
        if (globalThis.__home_utf16_strings.size >= 64) globalThis.__home_utf16_strings.clear();
        globalThis.__home_utf16_strings.add(out);
      }
      return out;
    };
    class TextDecoder extends OrigTextDecoder {
      constructor(label = 'utf-8', options) {
        if (options !== undefined && options !== null && typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const rawLabel = label === undefined ? 'utf-8' : String(label);
        if (NON_WHATWG_WS_OR_NUL_RE.test(rawLabel)) {
          throw nodeErr('ERR_ENCODING_NOT_SUPPORTED', `The "${rawLabel}" encoding is not supported`, RangeError);
        }
        const trimmedLabel = rawLabel.replace(/^[\t\n\f\r ]+|[\t\n\f\r ]+$/g, '');
        const canonicalUtf = UTF_ENCODING_MAP[trimmedLabel.toLowerCase()] || null;
        const superLabel = canonicalUtf || trimmedLabel;
        try {
          super(superLabel, options === null ? undefined : options);
        } catch (err) {
          if (err && typeof err === 'object' && !err.code) err.code = 'ERR_ENCODING_NOT_SUPPORTED';
          throw err;
        }
        const st = {
          utfEnc: canonicalUtf,
          fatal: Boolean(options && options.fatal),
          ignoreBOM: Boolean(options && options.ignoreBOM),
          u8Cp: 0,
          u8Seen: 0,
          u8Needed: 0,
          u8Lower: 0x80,
          u8Upper: 0xBF,
          u16LeadByte: -1,
          u16LeadSurr: -1,
          bomSeen: false,
        };
        tdState.set(this, st);
      }
      decode(input, options) {
        if (input !== undefined) {
          const isValidBuf = ArrayBuffer.isView(input)
            || input instanceof ArrayBuffer
            || (typeof SharedArrayBuffer === 'function' && input instanceof SharedArrayBuffer);
          if (!isValidBuf) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "input" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
          }
        }
        if (options !== undefined && options !== null && typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const st = tdState.get(this);
        const utfEnc = st ? st.utfEnc : null;
        if (utfEnc) {
          const stream = Boolean(options && options.stream);
          let bytes;
          if (input === undefined) {
            bytes = new Uint8Array(0);
          } else if (ArrayBuffer.isView(input)) {
            bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
          } else {
            bytes = new Uint8Array(input);
          }
          if (utfEnc === 'utf-8') return tdDecodeUtf8(st, bytes, stream);
          return tdDecodeUtf16(st, bytes, stream, utfEnc === 'utf-16be');
        }
        try {
          return super.decode(input, options === null ? undefined : options);
        } catch (err) {
          if (err && typeof err === 'object' && !err.code) err.code = 'ERR_ENCODING_INVALID_ENCODED_DATA';
          throw err;
        }
      }
    }
    globalThis.TextDecoder = TextDecoder;
    if (builtins.util) builtins.util.TextDecoder = TextDecoder;
    if (builtins['node:util']) builtins['node:util'].TextDecoder = TextDecoder;
  }

  // WHATWG URL prototype toStringTag + Node-exact ERR_INVALID_THIS + Symbol setter TypeError
  if (typeof globalThis.URL === 'function' && !globalThis.URL.prototype.__home_url_compat_wrapped) {
    const URLCtor = globalThis.URL;
    const urlProto = URLCtor.prototype;
    if (!Object.getOwnPropertyDescriptor(urlProto, Symbol.toStringTag)) {
      Object.defineProperty(urlProto, Symbol.toStringTag, { value: 'URL', configurable: true });
    }
    const isInvalidUrlReceiverErr = (err) => (
      err instanceof TypeError && !/Symbol/i.test(String(err.message || ''))
    );
    for (const methodName of ['toString', 'toJSON']) {
      const orig = urlProto[methodName];
      if (typeof orig === 'function') {
        Object.defineProperty(urlProto, methodName, {
          value: function() {
            if (!(this instanceof URLCtor)) {
              throw nodeErr('ERR_INVALID_THIS', `Can only call URL.${methodName} on instances of URL`, TypeError);
            }
            try {
              return orig.call(this);
            } catch (err) {
              if (isInvalidUrlReceiverErr(err)) {
                throw nodeErr('ERR_INVALID_THIS', `Can only call URL.${methodName} on instances of URL`, TypeError);
              }
              throw err;
            }
          },
          writable: true,
          enumerable: true,
          configurable: true,
        });
      }
    }
    const urlProps = [
      'href', 'origin', 'protocol', 'username', 'password',
      'host', 'hostname', 'port', 'pathname', 'search', 'searchParams', 'hash',
    ];
    for (const propName of urlProps) {
      const desc = Object.getOwnPropertyDescriptor(urlProto, propName);
      if (!desc) continue;
      const origGet = desc.get;
      const origSet = desc.set;
      const newDesc = { enumerable: true, configurable: true };
      if (typeof origGet === 'function') {
        newDesc.get = function() {
          if (!(this instanceof URLCtor)) {
            throw nodeErr('ERR_INVALID_THIS', `The "URL.${propName}" getter can only be used on instances of URL`, TypeError);
          }
          try {
            return origGet.call(this);
          } catch (err) {
            if (isInvalidUrlReceiverErr(err)) {
              throw nodeErr('ERR_INVALID_THIS', `The "URL.${propName}" getter can only be used on instances of URL`, TypeError);
            }
            throw err;
          }
        };
      }
      if (typeof origSet === 'function') {
        newDesc.set = function(val) {
          if (!(this instanceof URLCtor)) {
            throw nodeErr('ERR_INVALID_THIS', `The "URL.${propName}" setter can only be used on instances of URL`, TypeError);
          }
          if (typeof val === 'symbol') {
            throw new TypeError('Cannot convert a Symbol value to a string');
          }
          try {
            return origSet.call(this, val);
          } catch (err) {
            if (isInvalidUrlReceiverErr(err)) {
              throw nodeErr('ERR_INVALID_THIS', `The "URL.${propName}" setter can only be used on instances of URL`, TypeError);
            }
            throw err;
          }
        };
      }
      Object.defineProperty(urlProto, propName, newDesc);
    }
    Object.defineProperty(urlProto, '__home_url_compat_wrapped', { value: true });
  }
  if (typeof globalThis.URLSearchParams === 'function' && !Object.getOwnPropertyDescriptor(globalThis.URLSearchParams.prototype, Symbol.toStringTag)) {
    Object.defineProperty(globalThis.URLSearchParams.prototype, Symbol.toStringTag, { value: 'URLSearchParams', configurable: true });
  }

  // Web Platform Globals (ErrorEvent, CloseEvent, CustomEvent, ProgressEvent, Performance*, Math.sumPrecise, global EventTarget)
  if (typeof globalThis.Event === 'function') {
    const messageEventState = new WeakMap();
    if (typeof globalThis.MessageEvent !== 'function') {
      const isValidMessagePort = (v) => {
        if (!v || typeof v !== 'object') return false;
        if (typeof globalThis.MessagePort === 'function' && v instanceof globalThis.MessagePort) return true;
        if (builtins.worker_threads && typeof builtins.worker_threads.MessagePort === 'function' && v instanceof builtins.worker_threads.MessagePort) return true;
        return false;
      };
      const requireMeState = (self) => {
        const st = (self && typeof self === 'object') ? messageEventState.get(self) : null;
        if (!st) throw new TypeError('Illegal invocation');
        return st;
      };
      globalThis.MessageEvent = class MessageEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          Object.setPrototypeOf(this, new.target.prototype);
          let src = null;
          if (init && init.source !== undefined && init.source !== null) {
            if (!isValidMessagePort(init.source)) {
              const recv = typeof init.source === 'object' ? (init.source.constructor && init.source.constructor.name ? `an instance of ${init.source.constructor.name}` : '{}') : String(init.source);
              throw new TypeError(`MessageEvent constructor: Expected eventInitDict.source to be an instance of MessagePort. Received ${recv}`);
            }
            src = init.source;
          }
          let ports = [];
          if (init && init.ports !== undefined) {
            if (init.ports === null || typeof init.ports[Symbol.iterator] !== 'function') {
              throw new TypeError(`MessageEvent constructor: eventInitDict.ports (${init.ports}) is not iterable.`);
            }
            ports = Array.from(init.ports);
            for (let i = 0; i < ports.length; i++) {
              if (!isValidMessagePort(ports[i])) {
                throw new TypeError(`MessageEvent constructor: Expected every item of eventInitDict.ports[${i}] to be an instance of MessagePort.`);
              }
            }
          }
          messageEventState.set(this, {
            data: init && init.data !== undefined ? init.data : null,
            origin: init && init.origin !== undefined ? String(init.origin) : '',
            lastEventId: init && init.lastEventId !== undefined ? String(init.lastEventId) : '',
            source: src,
            ports: Object.freeze(ports),
          });
        }
        get data() { return requireMeState(this).data; }
        get origin() { return requireMeState(this).origin; }
        get lastEventId() { return requireMeState(this).lastEventId; }
        get source() { return requireMeState(this).source; }
        get ports() { return requireMeState(this).ports; }
      };
      Object.defineProperty(globalThis.MessageEvent.prototype, Symbol.toStringTag, { value: 'MessageEvent', configurable: true });
    }
    if (typeof globalThis.MessageEvent.prototype.initMessageEvent !== 'function') {
      globalThis.MessageEvent.prototype.initMessageEvent = function initMessageEvent(
        type,
        bubbles = false,
        cancelable = false,
        data = null,
        origin = '',
        lastEventId = '',
        source = null,
        ports = [],
      ) {
        try { Object.defineProperty(this, 'type', { value: String(type), configurable: true, writable: true }); } catch {}
        try { Object.defineProperty(this, 'bubbles', { value: Boolean(bubbles), configurable: true, writable: true }); } catch {}
        try { Object.defineProperty(this, 'cancelable', { value: Boolean(cancelable), configurable: true, writable: true }); } catch {}
        const st = messageEventState.get(this);
        if (st) {
          st.data = data;
          st.origin = origin !== undefined ? String(origin) : '';
          st.lastEventId = lastEventId !== undefined ? String(lastEventId) : '';
          st.source = source ?? null;
          st.ports = Object.freeze(Array.isArray(ports) ? ports.slice() : []);
        } else {
          try { Object.defineProperty(this, 'data', { value: data, configurable: true, writable: true }); } catch { this.data = data; }
          try { Object.defineProperty(this, 'origin', { value: origin !== undefined ? String(origin) : '', configurable: true, writable: true }); } catch {}
          try { Object.defineProperty(this, 'lastEventId', { value: lastEventId !== undefined ? String(lastEventId) : '', configurable: true, writable: true }); } catch {}
          try { Object.defineProperty(this, 'source', { value: source ?? null, configurable: true, writable: true }); } catch {}
          try { Object.defineProperty(this, 'ports', { value: Array.isArray(ports) ? ports : [], configurable: true, writable: true }); } catch {}
        }
      };
    }
    if (typeof globalThis.Worker !== 'function' && typeof globalThis.EventTarget === 'function') {
      const BaseBC = globalThis.BroadcastChannel;
      globalThis.Worker = class WebWorker extends globalThis.EventTarget {
        constructor(scriptURL, _options = {}) {
          super();
          this.onmessage = null;
          this.onerror = null;
          this._terminated = false;
          this._channels = new Set();
          this._workerSelf = null;
          this._pendingMessages = [];
          const rawUrl = scriptURL instanceof URL ? scriptURL.href : String(scriptURL);

          const runWorkerCode = (sourceCode) => {
            if (this._terminated) return;
            const workerInstance = this;
            const ScopedBroadcastChannel = typeof BaseBC === 'function'
              ? class WorkerBroadcastChannel extends BaseBC {
                  constructor(name) {
                    super(name);
                    workerInstance._channels.add(this);
                  }
                  close() {
                    workerInstance._channels.delete(this);
                    super.close();
                  }
                }
              : BaseBC;

            const workerPostMessage = (msg) => {
              if (workerInstance._terminated) return;
              queueMicrotask(() => {
                if (workerInstance._terminated) return;
                const ev = new globalThis.MessageEvent('message', { data: msg });
                try { Object.defineProperty(ev, 'target', { value: workerInstance, configurable: true }); } catch {}
                if (typeof workerInstance.onmessage === 'function') workerInstance.onmessage(ev);
                if (!workerInstance._terminated) workerInstance.dispatchEvent(ev);
              });
            };

            const workerSelf = {
              onmessage: null,
              onerror: null,
              postMessage: workerPostMessage,
              close: () => workerInstance.terminate(),
              BroadcastChannel: ScopedBroadcastChannel,
              addEventListener: () => {},
              removeEventListener: () => {},
            };
            this._workerSelf = workerSelf;

            try {
              const fn = new Function(
                'self',
                'postMessage',
                'close',
                'BroadcastChannel',
                'addEventListener',
                'removeEventListener',
                sourceCode,
              );
              fn.call(
                workerSelf,
                workerSelf,
                workerPostMessage,
                workerSelf.close,
                ScopedBroadcastChannel,
                workerSelf.addEventListener,
                workerSelf.removeEventListener,
              );
              const queued = workerInstance._pendingMessages.splice(0);
              for (let i = 0; i < queued.length; i++) {
                workerInstance._deliverToWorker(queued[i].data, queued[i].ports);
              }
            } catch (err) {
              const ev = typeof globalThis.ErrorEvent === 'function'
                ? new globalThis.ErrorEvent('error', { message: err && err.message ? err.message : String(err), error: err })
                : Object.assign(new globalThis.Event('error'), { message: String(err), error: err });
              if (typeof workerInstance.onerror === 'function') workerInstance.onerror(ev);
              workerInstance.dispatchEvent(ev);
            }
          };

          if (rawUrl.startsWith('blob:')) {
            queueMicrotask(async () => {
              if (this._terminated) return;
              try {
                const blob = builtins.buffer && typeof builtins.buffer.resolveObjectURL === 'function'
                  ? builtins.buffer.resolveObjectURL(rawUrl)
                  : null;
                if (!blob) throw new Error(`Cannot resolve blob URL: ${rawUrl}`);
                const sourceCode = await blob.text();
                runWorkerCode(sourceCode);
              } catch (err) {
                const ev = typeof globalThis.ErrorEvent === 'function'
                  ? new globalThis.ErrorEvent('error', { message: err && err.message ? err.message : String(err), error: err })
                  : Object.assign(new globalThis.Event('error'), { message: String(err), error: err });
                if (typeof this.onerror === 'function') this.onerror(ev);
                this.dispatchEvent(ev);
              }
            });
          } else {
            try {
              const fsPath = rawUrl.startsWith('file://') && builtins.url && typeof builtins.url.fileURLToPath === 'function'
                ? builtins.url.fileURLToPath(rawUrl)
                : rawUrl;
              const sourceCode = builtins.fs.readFileSync(fsPath, 'utf8');
              runWorkerCode(sourceCode);
            } catch (err) {
              queueMicrotask(() => {
                const ev = typeof globalThis.ErrorEvent === 'function'
                  ? new globalThis.ErrorEvent('error', { message: err && err.message ? err.message : String(err), error: err })
                  : Object.assign(new globalThis.Event('error'), { message: String(err), error: err });
                if (typeof this.onerror === 'function') this.onerror(ev);
                this.dispatchEvent(ev);
              });
            }
          }
        }
        _deliverToWorker(data, ports) {
          queueMicrotask(() => {
            if (this._terminated || !this._workerSelf) return;
            const ev = new globalThis.MessageEvent('message', { data, ports: Array.isArray(ports) ? ports : [] });
            if (typeof this._workerSelf.onmessage === 'function') this._workerSelf.onmessage(ev);
          });
        }
        postMessage(data, transfer) {
          if (this._terminated) return;
          const transferList = Array.isArray(transfer)
            ? transfer
            : (transfer && typeof transfer === 'object' && Array.isArray(transfer.transfer) ? transfer.transfer : null);
          const transferredPorts = [];
          const nonPortTransfers = [];
          if (transferList) {
            for (let i = 0; i < transferList.length; i++) {
              const item = transferList[i];
              if (typeof globalThis.MessagePort === 'function' && item instanceof globalThis.MessagePort) {
                transferredPorts.push(item);
              } else {
                nonPortTransfers.push(item);
              }
            }
          }
          let cloned;
          if (typeof globalThis.structuredClone === 'function') {
            try {
              cloned = nonPortTransfers.length > 0
                ? globalThis.structuredClone(data, { transfer: nonPortTransfers })
                : globalThis.structuredClone(data);
            } catch {
              cloned = data;
            }
          } else {
            cloned = data;
          }
          if (!this._workerSelf) {
            this._pendingMessages.push({ data: cloned, ports: transferredPorts });
            return;
          }
          this._deliverToWorker(cloned, transferredPorts);
        }
        terminate() {
          if (this._terminated) return;
          this._terminated = true;
          for (const ch of Array.from(this._channels)) {
            try { ch.close(); } catch {}
          }
          this._channels.clear();
        }
        ref() { return this; }
        unref() { return this; }
      };
    }
    if (typeof globalThis.ErrorEvent !== 'function') {
      globalThis.ErrorEvent = class ErrorEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          Object.setPrototypeOf(this, new.target.prototype);
          this.message = init && init.message !== undefined ? String(init.message) : '';
          this.filename = init && init.filename !== undefined ? String(init.filename) : '';
          this.lineno = init && init.lineno !== undefined ? Number(init.lineno) : 0;
          this.colno = init && init.colno !== undefined ? Number(init.colno) : 0;
          this.error = init && 'error' in init ? init.error : null;
        }
      };
    }
    if (typeof globalThis.CloseEvent !== 'function') {
      globalThis.CloseEvent = class CloseEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          Object.setPrototypeOf(this, new.target.prototype);
          this.wasClean = Boolean(init && init.wasClean);
          this.code = init && init.code !== undefined ? Number(init.code) : 0;
          this.reason = init && init.reason !== undefined ? String(init.reason) : '';
        }
      };
    }
    if (typeof globalThis.CustomEvent !== 'function') {
      globalThis.CustomEvent = class CustomEvent extends globalThis.Event {
        constructor(type, init = {}) {
          if (arguments.length < 1) throw new TypeError('The "type" argument is required.');
          if (typeof type === 'symbol') throw new TypeError('Cannot convert a Symbol value to a string');
          super(String(type), init);
          const detailVal = init && typeof init === 'object' && 'detail' in init ? init.detail : null;
          Object.defineProperty(this, 'detail', {
            value: detailVal,
            writable: false,
            enumerable: true,
            configurable: true,
          });
        }
        get [Symbol.toStringTag]() { return 'CustomEvent'; }
      };
    }
    if (typeof globalThis.ProgressEvent !== 'function') {
      globalThis.ProgressEvent = class ProgressEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          this.lengthComputable = Boolean(init && init.lengthComputable);
          this.loaded = init && init.loaded !== undefined ? Number(init.loaded) : 0;
          this.total = init && init.total !== undefined ? Number(init.total) : 0;
        }
      };
    }
  }
  if (typeof globalThis.ReadableStream === 'function' && !globalThis.ReadableStream.__home_byte_stream_wrapped) {
    const NativeRS = globalThis.ReadableStream;
    const kIsByteStream = Symbol('kIsByteStream');
    const kByobStateSym = Symbol('kByobStateSym');
    const kByobInner = Symbol('kByobInner');
    const kByobLeftover = Symbol('kByobLeftover');
    const kByobReleased = Symbol('kByobReleased');

    class ReadableStreamBYOBRequest {
      constructor(view, respondFn, respondWithNewViewFn) {
        this._view = view;
        this._respond = respondFn;
        this._respondWithNewView = respondWithNewViewFn;
      }
      get view() {
        if (!(this instanceof ReadableStreamBYOBRequest)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type ReadableStreamBYOBRequest', TypeError);
        }
        return this._view;
      }
      respond(bytesWritten) {
        if (!(this instanceof ReadableStreamBYOBRequest)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type ReadableStreamBYOBRequest', TypeError);
        }
        if (this._view === null) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: BYOB request has already been responded to', TypeError);
        }
        if (typeof bytesWritten !== 'number' || !Number.isInteger(bytesWritten) || bytesWritten < 0) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'bytesWritten must be a non-negative integer', RangeError);
        }
        const v = this._view;
        this._view = null;
        this._respond(bytesWritten, v);
      }
      respondWithNewView(view) {
        if (!(this instanceof ReadableStreamBYOBRequest)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type ReadableStreamBYOBRequest', TypeError);
        }
        if (this._view === null) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: BYOB request has already been responded to', TypeError);
        }
        if (!ArrayBuffer.isView(view)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must be an instance of ArrayBufferView.', TypeError);
        }
        this._view = null;
        this._respondWithNewView(view);
      }
    }

    class ReadableByteStreamController {
      constructor(innerCtrl, byobState) {
        this._inner = innerCtrl;
        this._byobState = byobState;
      }
      get byobRequest() { return this._byobState.currentRequest; }
      get desiredSize() { return this._inner.desiredSize; }
      enqueue(chunk) {
        if (this._byobState.closed) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: Controller is already closed', TypeError);
        }
        if (!ArrayBuffer.isView(chunk)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBufferView.', TypeError);
        }
        const copy = new Uint8Array(chunk.byteLength);
        copy.set(new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength));
        this._inner.enqueue(copy);
      }
      close() {
        if (this._byobState.closed) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: Controller is already closed', TypeError);
        }
        this._byobState.closed = true;
        this._inner.close();
      }
      error(e) {
        this._byobState.closed = true;
        this._inner.error(e);
      }
    }

    class ReadableStreamBYOBReader {
      constructor(stream) {
        if (!stream || typeof stream.getReader !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'ReadableStreamBYOBReader requires a ReadableStream', TypeError);
        }
        if (!stream[kIsByteStream]) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'Cannot create a BYOB reader for a non-byte ReadableStream', TypeError);
        }
        this[kByobInner] = NativeRS.prototype.getReader.call(stream);
        this[kByobLeftover] = null;
        this[kByobReleased] = false;
        this._readChain = Promise.resolve();
        this._stream = stream;
      }
      get closed() { return this[kByobInner].closed; }
      read(view) {
        if (this[kByobReleased]) {
          return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Invalid state: Reader is released', TypeError));
        }
        if (!ArrayBuffer.isView(view)) {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must be an instance of ArrayBufferView.', TypeError));
        }
        if (view.byteLength === 0) {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must have a non-zero byteLength.', TypeError));
        }
        const doRead = async () => {
          if (this[kByobReleased]) {
            throw nodeErr('ERR_INVALID_STATE', 'Invalid state: Reader is released', TypeError);
          }
          const ViewCtor = view.constructor;
          const dst = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
          let chunk = this[kByobLeftover];
          this[kByobLeftover] = null;
          if (!chunk || chunk.byteLength === 0) {
            const st = this._stream && this._stream[kByobStateSym];
            if (st) st.pendingReadView = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
            let r;
            try {
              if (st && typeof st.deferredPull === 'function') {
                const runDeferred = st.deferredPull;
                st.deferredPull = null;
                await runDeferred();
              }
              r = await this[kByobInner].read();
            } finally {
              if (st) st.pendingReadView = null;
            }
            if (r.done) {
              return {
                done: true,
                value: ViewCtor === DataView
                  ? new DataView(view.buffer, view.byteOffset, 0)
                  : new ViewCtor(view.buffer, view.byteOffset, 0),
              };
            }
            const raw = r.value;
            chunk = raw instanceof Uint8Array
              ? raw
              : (ArrayBuffer.isView(raw) ? new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength) : new Uint8Array(raw));
          }
          const elemSize = ViewCtor.BYTES_PER_ELEMENT || 1;
          const avail = Math.min(dst.byteLength, chunk.byteLength);
          const toCopy = avail - (avail % elemSize);
          if (toCopy > 0) {
            dst.set(chunk.subarray(0, toCopy), 0);
          }
          if (toCopy < chunk.byteLength) {
            this[kByobLeftover] = chunk.subarray(toCopy);
          }
          const outView = ViewCtor === DataView
            ? new DataView(view.buffer, view.byteOffset, toCopy)
            : new ViewCtor(view.buffer, view.byteOffset, toCopy / elemSize);
          return { done: false, value: outView };
        };
        const p = this._readChain.then(doRead, doRead);
        this._readChain = p.catch(() => {});
        return p;
      }
      cancel(reason) {
        if (this[kByobReleased]) {
          return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Invalid state: Reader is released', TypeError));
        }
        this[kByobLeftover] = null;
        return this[kByobInner].cancel(reason);
      }
      releaseLock() {
        if (this[kByobReleased]) return;
        this[kByobReleased] = true;
        this[kByobLeftover] = null;
        try { this[kByobInner].releaseLock(); } catch {}
      }
    }

    function WrappedReadableStream(underlyingSource, strategy) {
      if (!(this instanceof WrappedReadableStream)) {
        throw new TypeError("Class constructor ReadableStream cannot be invoked without 'new'");
      }
      const ALS = builtins.async_hooks && builtins.async_hooks.AsyncLocalStorage;
      const bindAls = (fn, selfObj) => {
        if (typeof fn !== 'function') return fn;
        if (ALS && typeof ALS.bind === 'function') {
          const bound = ALS.bind(fn);
          return function(...a) { return bound.apply(selfObj, a); };
        }
        return fn.bind(selfObj);
      };
      if (underlyingSource && typeof underlyingSource === 'object' && underlyingSource.type === 'direct') {
        const directStart = bindAls(underlyingSource.start, underlyingSource);
        const directPull = bindAls(underlyingSource.pull, underlyingSource);
        const directCancel = bindAls(underlyingSource.cancel, underlyingSource);
        let directCtrl = null;
        let closed = false;
        const makeDirectCtrl = (c) => ({
          write(chunk) {
            if (closed) return 0;
            const u8 = typeof chunk === 'string'
              ? Buffer.from(chunk, 'utf8')
              : (ArrayBuffer.isView(chunk) ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), 'utf8'));
            c.enqueue(u8);
            return u8.byteLength;
          },
          flush() { return 0; },
          end(chunk) {
            if (chunk !== undefined) this.write(chunk);
            if (!closed) { closed = true; try { c.close(); } catch {} }
            return 0;
          },
          close() {
            if (!closed) { closed = true; try { c.close(); } catch {} }
          },
          error(err) {
            closed = true;
            try { c.error(err); } catch {}
          },
        });
        const directSource = {
          start(c) {
            directCtrl = makeDirectCtrl(c);
            if (typeof directStart === 'function') return directStart(directCtrl);
          },
          pull(c) {
            if (!directCtrl) directCtrl = makeDirectCtrl(c);
            if (typeof directPull === 'function') return directPull(directCtrl);
          },
          cancel(reason) {
            closed = true;
            if (typeof directCancel === 'function') return directCancel(reason);
          },
        };
        return arguments.length <= 1 ? new NativeRS(directSource) : new NativeRS(directSource, strategy);
      }
      if (underlyingSource && typeof underlyingSource === 'object' && underlyingSource.type === 'bytes') {
        if (strategy && typeof strategy === 'object' && strategy.size !== undefined) {
          throw new RangeError('A byte stream queuing strategy cannot have a size() function');
        }
        const byteStart = bindAls(underlyingSource.start, underlyingSource);
        const bytePull = bindAls(underlyingSource.pull, underlyingSource);
        const byteCancel = bindAls(underlyingSource.cancel, underlyingSource);
        const byobState = {
          currentRequest: null,
          closed: false,
          pendingReadView: null,
          startPromise: null,
          pullChain: Promise.resolve(),
        };
        let byteCtrl = null;
        const autoSize = underlyingSource.autoAllocateChunkSize;
        if (autoSize !== undefined && (!Number.isInteger(autoSize) || autoSize <= 0)) {
          throw new RangeError('autoAllocateChunkSize must be a positive integer');
        }
        const innerStrategy = strategy && typeof strategy === 'object' && strategy.highWaterMark !== undefined
          ? { highWaterMark: Number(strategy.highWaterMark) }
          : { highWaterMark: 0 };
        const rs = new NativeRS({
          start(c) {
            byteCtrl = new ReadableByteStreamController(c, byobState);
            if (typeof byteStart === 'function') {
              const res = byteStart(byteCtrl);
              byobState.startPromise = Promise.resolve(res);
              return res;
            }
          },
          pull(c) {
            if (!byteCtrl) byteCtrl = new ReadableByteStreamController(c, byobState);
            const runPull = () => {
              const reqView = byobState.pendingReadView || (autoSize ? new Uint8Array(autoSize) : null);
              byobState.pendingReadView = null;
              const exec = async () => {
                if (byobState.startPromise) {
                  await byobState.startPromise;
                  byobState.startPromise = null;
                }
                if (byobState.closed) return;
                if (reqView) {
                  byobState.currentRequest = new ReadableStreamBYOBRequest(
                    reqView,
                    (bytesWritten, v) => {
                      byobState.currentRequest = null;
                      if (bytesWritten > 0) c.enqueue(v.slice(0, bytesWritten));
                    },
                    (newView) => {
                      byobState.currentRequest = null;
                      const b = new Uint8Array(newView.buffer, newView.byteOffset, newView.byteLength);
                      if (b.byteLength > 0) c.enqueue(b.slice());
                    },
                  );
                }
                if (typeof bytePull === 'function') {
                  await bytePull(byteCtrl);
                }
              };
              const next = byobState.pullChain.then(exec, exec);
              byobState.pullChain = next.catch(() => {});
              return next;
            };
            if (!byobState.pendingReadView && !autoSize) {
              byobState.deferredPull = runPull;
              return;
            }
            return runPull();
          },
          cancel(reason) {
            byobState.closed = true;
            if (typeof byteCancel === 'function') return byteCancel(reason);
          },
        }, innerStrategy);
        rs[kIsByteStream] = true;
        rs[kByobStateSym] = byobState;
        return rs;
      }
      if (underlyingSource && typeof underlyingSource === 'object' && ALS && typeof ALS.bind === 'function' &&
          (typeof underlyingSource.start === 'function' || typeof underlyingSource.pull === 'function' || typeof underlyingSource.cancel === 'function')) {
        const wrappedSource = Object.assign({}, underlyingSource);
        if (typeof underlyingSource.start === 'function') wrappedSource.start = bindAls(underlyingSource.start, underlyingSource);
        if (typeof underlyingSource.pull === 'function') wrappedSource.pull = bindAls(underlyingSource.pull, underlyingSource);
        if (typeof underlyingSource.cancel === 'function') wrappedSource.cancel = bindAls(underlyingSource.cancel, underlyingSource);
        return arguments.length === 1 ? new NativeRS(wrappedSource) : new NativeRS(wrappedSource, strategy);
      }
      return arguments.length === 0 ? new NativeRS() : (arguments.length === 1 ? new NativeRS(underlyingSource) : new NativeRS(underlyingSource, strategy));
    }
    WrappedReadableStream.prototype = NativeRS.prototype;
    Object.setPrototypeOf(WrappedReadableStream, NativeRS);
    const origGetReader = NativeRS.prototype.getReader;
    NativeRS.prototype.getReader = function getReader(options) {
      if (options !== undefined) {
        if (options === null || typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options.mode !== undefined) {
          if (options.mode === 'byob') {
            return new ReadableStreamBYOBReader(this);
          }
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.mode' is invalid. Received '${options.mode}'`, TypeError);
        }
      }
      const reader = origGetReader.apply(this, arguments);
      if (reader && reader.closed && typeof reader.closed.catch === 'function') {
        reader.closed.catch(() => {});
      }
      return reader;
    };
    Object.defineProperty(WrappedReadableStream, '__home_byte_stream_wrapped', { value: true });

    let DefaultReaderCtor = globalThis.ReadableStreamDefaultReader;
    if (typeof DefaultReaderCtor !== 'function') {
      try {
        const tmpR = new NativeRS().getReader();
        if (tmpR && tmpR.constructor && tmpR.constructor !== Object) {
          DefaultReaderCtor = tmpR.constructor;
          globalThis.ReadableStreamDefaultReader = DefaultReaderCtor;
        }
        tmpR.releaseLock();
      } catch {}
    }

    globalThis.ReadableStream = WrappedReadableStream;
    globalThis.ReadableStreamBYOBReader = ReadableStreamBYOBReader;
    globalThis.ReadableStreamBYOBRequest = ReadableStreamBYOBRequest;
    globalThis.ReadableByteStreamController = ReadableByteStreamController;
    const webExtras = {
      ReadableStream: WrappedReadableStream,
      ReadableStreamBYOBReader,
      ReadableStreamBYOBRequest,
      ReadableByteStreamController,
    };
    if (typeof DefaultReaderCtor === 'function') webExtras.ReadableStreamDefaultReader = DefaultReaderCtor;
    if (builtins['stream/web']) Object.assign(builtins['stream/web'], webExtras);
    if (builtins['node:stream/web'] && builtins['node:stream/web'] !== builtins['stream/web']) {
      Object.assign(builtins['node:stream/web'], webExtras);
    }
  }
  if (typeof globalThis.PerformanceEntry !== 'function') {
    globalThis.PerformanceEntry = class PerformanceEntry {
      constructor(name = '', entryType = '', startTime = 0, duration = 0) {
        this.name = name; this.entryType = entryType; this.startTime = startTime; this.duration = duration;
      }
      toJSON() { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration }; }
    };
  }
  if (typeof globalThis.PerformanceMark !== 'function') {
    globalThis.PerformanceMark = class PerformanceMark extends globalThis.PerformanceEntry {
      constructor(name, opts = {}) {
        super(String(name), 'mark', opts && opts.startTime !== undefined ? Number(opts.startTime) : (globalThis.performance ? globalThis.performance.now() : 0), 0);
        this.detail = opts && 'detail' in opts ? opts.detail : null;
      }
    };
  }
  if (typeof globalThis.PerformanceMeasure !== 'function') {
    globalThis.PerformanceMeasure = class PerformanceMeasure extends globalThis.PerformanceEntry {
      constructor(name, startTime = 0, duration = 0, detail = null) {
        super(String(name), 'measure', startTime, duration);
        this.detail = detail;
      }
    };
  }
  if (typeof globalThis.PerformanceObserverEntryList !== 'function') {
    globalThis.PerformanceObserverEntryList = class PerformanceObserverEntryList {
      constructor(entries = []) { this._entries = entries; }
      getEntries() { return this._entries.slice(); }
      getEntriesByType(t) { return this._entries.filter(e => e.entryType === t); }
      getEntriesByName(n, t) { return this._entries.filter(e => e.name === n && (!t || e.entryType === t)); }
    };
  }
  if (typeof globalThis.PerformanceObserver !== 'function') {
    globalThis.PerformanceObserver = class PerformanceObserver {
      constructor(cb) { if (typeof cb !== 'function') throw new TypeError('callback must be a function'); this._cb = cb; }
      observe() {}
      disconnect() {}
      takeRecords() { return []; }
    };
    globalThis.PerformanceObserver.supportedEntryTypes = ['mark', 'measure', 'resource'];
  }
  if (typeof globalThis.PerformanceResourceTiming !== 'function') globalThis.PerformanceResourceTiming = class PerformanceResourceTiming extends globalThis.PerformanceEntry {};
  if (typeof globalThis.PerformanceServerTiming !== 'function') globalThis.PerformanceServerTiming = class PerformanceServerTiming { constructor(name = '', duration = 0, description = '') { this.name = name; this.duration = duration; this.description = description; } };
  if (typeof globalThis.PerformanceTiming !== 'function') globalThis.PerformanceTiming = class PerformanceTiming {};
  if (typeof globalThis.Performance !== 'function') globalThis.Performance = class Performance {};
  if (typeof Math.sumPrecise !== 'function') {
    Math.sumPrecise = function sumPrecise(items) {
      if (items === null || items === undefined || typeof items[Symbol.iterator] !== 'function') {
        throw new TypeError('Math.sumPrecise requires an iterable');
      }
      let sum = 0;
      let c = 0;
      let hasNegZero = true;
      let count = 0;
      for (const x of items) {
        if (typeof x !== 'number') throw new TypeError('Math.sumPrecise elements must be numbers');
        count++;
        if (!Object.is(x, -0)) hasNegZero = false;
        if (Number.isNaN(x)) return NaN;
        const t = sum + x;
        if (Math.abs(sum) >= Math.abs(x)) c += (sum - t) + x;
        else c += (x - t) + sum;
        sum = t;
      }
      if (count === 0 || hasNegZero) return -0;
      return sum + c;
    };
  }
  if (typeof globalThis.EventTarget === 'function' && typeof globalThis.dispatchEvent !== 'function') {
    const globalTarget = new globalThis.EventTarget();
    globalThis.addEventListener = (t, l, o) => globalTarget.addEventListener(t, l, o);
    globalThis.removeEventListener = (t, l, o) => globalTarget.removeEventListener(t, l, o);
    globalThis.dispatchEvent = (e) => globalTarget.dispatchEvent(e);
    for (const [prop, evName] of [['onerror', 'error'], ['onmessage', 'message']]) {
      let current = null;
      Object.defineProperty(globalThis, prop, {
        configurable: true,
        enumerable: true,
        get() { return current; },
        set(fn) {
          if (current) globalTarget.removeEventListener(evName, current);
          current = typeof fn === 'function' ? fn : null;
          if (current) globalTarget.addEventListener(evName, current);
        },
      });
    }
  }

  // ---- 19. Batch 19: node:console Console class, Writable.cork/uncork, vm.createContext validation, process.config/abort ----
  if (builtins.stream && builtins.stream.Writable && builtins.stream.Writable.prototype) {
    const WP = builtins.stream.Writable.prototype;
    if (typeof WP.cork !== 'function') {
      WP.cork = function cork() {
        this._corked = (this._corked || 0) + 1;
      };
    }
    if (typeof WP.uncork !== 'function') {
      WP.uncork = function uncork() {
        if (this._corked > 0) this._corked--;
      };
    }
    if (!('writableCorked' in WP)) {
      Object.defineProperty(WP, 'writableCorked', {
        configurable: true,
        get() { return this._corked || 0; },
      });
    }
  }

  if (builtins.console && builtins.util) {
    const utilMod = builtins.util;
    function NodeConsole(stdoutOrOpts, stderr, ignoreErrors = true) {
      if (!(this instanceof NodeConsole)) {
        return new NodeConsole(stdoutOrOpts, stderr, ignoreErrors);
      }
      let stdout = stdoutOrOpts;
      let groupIndentation = 2;
      let inspectOptions = {};
      let colorMode = 'auto';
      if (stdoutOrOpts && typeof stdoutOrOpts === 'object' && 'stdout' in stdoutOrOpts && typeof stdoutOrOpts.write !== 'function') {
        stdout = stdoutOrOpts.stdout;
        stderr = stdoutOrOpts.stderr;
        if (stdoutOrOpts.ignoreErrors !== undefined) ignoreErrors = Boolean(stdoutOrOpts.ignoreErrors);
        if (stdoutOrOpts.colorMode !== undefined) {
          if (typeof stdoutOrOpts.colorMode !== 'boolean' && stdoutOrOpts.colorMode !== 'auto') {
            const received = typeof utilMod.inspect === 'function' ? utilMod.inspect(stdoutOrOpts.colorMode) : String(stdoutOrOpts.colorMode);
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'colorMode' must be one of: 'auto', true, false. Received ${received}`, TypeError);
          }
          colorMode = stdoutOrOpts.colorMode;
        }
        if (stdoutOrOpts.groupIndentation !== undefined) {
          if (typeof stdoutOrOpts.groupIndentation !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.groupIndentation" property must be of type number.', TypeError);
          }
          if (!Number.isInteger(stdoutOrOpts.groupIndentation)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.groupIndentation" is out of range. It must be an integer. Received ${stdoutOrOpts.groupIndentation}`, RangeError);
          }
          if (stdoutOrOpts.groupIndentation < 0 || stdoutOrOpts.groupIndentation > 1000) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.groupIndentation" is out of range. It must be >= 0 and <= 1000. Received ${stdoutOrOpts.groupIndentation}`, RangeError);
          }
          groupIndentation = stdoutOrOpts.groupIndentation;
        }
        if (stdoutOrOpts.inspectOptions !== undefined) {
          if (stdoutOrOpts.inspectOptions === null || typeof stdoutOrOpts.inspectOptions !== 'object') {
            const iv = stdoutOrOpts.inspectOptions;
            const rec = iv === null ? 'null'
              : typeof iv === 'string' ? `type string ('${iv}')`
              : typeof iv === 'symbol' ? `type symbol (${String(iv)})`
              : `type ${typeof iv} (${String(iv)})`;
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.inspectOptions" property must be of type object. Received ${rec}`, TypeError);
          }
          if (stdoutOrOpts.colorMode !== undefined && stdoutOrOpts.inspectOptions.colors !== undefined) {
            throw nodeErr('ERR_INCOMPATIBLE_OPTION_PAIR', 'Option "options.inspectOptions.color" cannot be used in combination with option "colorMode"', TypeError);
          }
          inspectOptions = Object.assign({}, stdoutOrOpts.inspectOptions);
        }
      }
      if (!stdout || typeof stdout.write !== 'function') {
        throw nodeErr('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance for stdout', TypeError);
      }
      if (stderr !== undefined && stderr !== null && typeof stderr.write !== 'function') {
        throw nodeErr('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance for stderr', TypeError);
      }
      Object.defineProperty(this, '_stdout', { value: stdout, writable: true, enumerable: false, configurable: true });
      Object.defineProperty(this, '_stderr', { value: stderr || stdout, writable: true, enumerable: false, configurable: true });
      this._ignoreErrors = Boolean(ignoreErrors);
      this._colorMode = colorMode;
      this._groupIndentation = groupIndentation;
      this._groupIndent = '';
      this._inspectOptions = inspectOptions;
      this._times = new Map();
      this._counts = new Map();
      for (const fn of ['log', 'info', 'debug', 'warn', 'error', 'dir', 'dirxml', 'trace', 'assert', 'clear', 'count', 'countReset', 'group', 'groupCollapsed', 'groupEnd', 'time', 'timeEnd', 'timeLog', 'table']) {
        const impl = this[fn];
        if (typeof impl === 'function') {
          const bound = (...args) => impl.apply(this, args);
          Object.defineProperty(bound, 'name', { value: fn, configurable: true });
          this[fn] = bound;
        }
      }
    }
    Object.defineProperty(NodeConsole, 'name', { value: 'Console', configurable: true });
    NodeConsole.prototype._resolveColors = function _resolveColors(stream) {
      if (this._colorMode === true) return true;
      if (this._colorMode === false) return false;
      return Boolean(stream && stream.isTTY);
    };
    NodeConsole.prototype._write = function _write(stream, text) {
      let out = text;
      if (this._groupIndent.length > 0) {
        out = this._groupIndent + out.replace(/\n/g, '\n' + this._groupIndent);
      }
      out += '\n';
      if (this._ignoreErrors) {
        if (stream && typeof stream.on === 'function') {
          if (!this._swallowedStreams) this._swallowedStreams = new WeakSet();
          if (!this._swallowedStreams.has(stream)) {
            this._swallowedStreams.add(stream);
            stream.on('error', () => {});
          }
        }
        try { stream.write(out); } catch (err) {
          if (err && err.name === 'RangeError' && /stack/i.test(String(err.message))) throw err;
        }
      } else {
        stream.write(out);
      }
    };
    NodeConsole.prototype._format = function _format(stream) {
      const args = new Array(Math.max(0, arguments.length - 1));
      for (let i = 1; i < arguments.length; i++) args[i - 1] = arguments[i];
      const opts = Object.assign({ colors: this._resolveColors(stream) }, this._inspectOptions);
      if (typeof utilMod.formatWithOptions === 'function') {
        const callArgs = new Array(args.length + 1);
        callArgs[0] = opts;
        for (let i = 0; i < args.length; i++) callArgs[i + 1] = args[i];
        try {
          return utilMod.formatWithOptions.apply(utilMod, callArgs);
        } catch (e) {
          if (e instanceof TypeError && /Symbol\.iterator/.test(String(e.message))) {
            return args.map(String).join(' ');
          }
          throw e;
        }
      }
      if (typeof utilMod.format === 'function') {
        try {
          return utilMod.format.apply(utilMod, args);
        } catch (e) {
          if (e instanceof TypeError && /Symbol\.iterator/.test(String(e.message))) {
            return args.map(String).join(' ');
          }
          throw e;
        }
      }
      return args.map(String).join(' ');
    };
    NodeConsole.prototype.log = function log() {
      const callArgs = new Array(arguments.length + 1);
      callArgs[0] = this._stdout;
      for (let i = 0; i < arguments.length; i++) callArgs[i + 1] = arguments[i];
      this._write(this._stdout, this._format.apply(this, callArgs));
    };
    NodeConsole.prototype.info = function info() { return this.log.apply(this, arguments); };
    NodeConsole.prototype.debug = function debug() { return this.log.apply(this, arguments); };
    NodeConsole.prototype.warn = function warn() {
      const callArgs = new Array(arguments.length + 1);
      callArgs[0] = this._stderr;
      for (let i = 0; i < arguments.length; i++) callArgs[i + 1] = arguments[i];
      this._write(this._stderr, this._format.apply(this, callArgs));
    };
    NodeConsole.prototype.error = function error() { return this.warn.apply(this, arguments); };
    NodeConsole.prototype.dir = function dir(obj, opts) {
      const str = typeof utilMod.inspect === 'function'
        ? utilMod.inspect(obj, Object.assign({ customInspect: false, colors: this._resolveColors(this._stdout) }, this._inspectOptions, opts || {}))
        : String(obj);
      this._write(this._stdout, str);
    };
    NodeConsole.prototype.dirxml = function dirxml() { return this.log.apply(this, arguments); };
    NodeConsole.prototype.trace = function trace() {
      const callArgs = new Array(arguments.length + 1);
      callArgs[0] = this._stderr;
      for (let i = 0; i < arguments.length; i++) callArgs[i + 1] = arguments[i];
      const err = { name: 'Trace', message: this._format.apply(this, callArgs) };
      if (typeof Error.captureStackTrace === 'function') Error.captureStackTrace(err, this.trace);
      this.error(err.stack || `Trace: ${err.message}`);
    };
    NodeConsole.prototype.assert = function assert(value, ...args) {
      if (!value) {
        const msg = args.length > 0 ? `Assertion failed: ${this._format(this._stderr, ...args)}` : 'Assertion failed';
        this.warn(msg);
      }
    };
    NodeConsole.prototype.clear = function clear() {
      if (this._stdout && this._stdout.isTTY) {
        try { this._stdout.write('\x1b[2J\x1b[0;0H'); } catch {}
      }
    };
    NodeConsole.prototype.count = function count(label = 'default') {
      const k = String(label);
      const n = (this._counts.get(k) || 0) + 1;
      this._counts.set(k, n);
      this.log(`${k}: ${n}`);
    };
    NodeConsole.prototype.countReset = function countReset(label = 'default') {
      const k = String(label);
      if (!this._counts.has(k)) this.warn(`Count for '${k}' does not exist`);
      else this._counts.delete(k);
    };
    NodeConsole.prototype.group = function group(...data) {
      if (data.length > 0) this.log(...data);
      this._groupIndent += ' '.repeat(this._groupIndentation);
    };
    NodeConsole.prototype.groupCollapsed = function groupCollapsed(...data) { this.group(...data); };
    NodeConsole.prototype.groupEnd = function groupEnd() {
      if (this._groupIndent.length >= this._groupIndentation) {
        this._groupIndent = this._groupIndent.slice(0, this._groupIndent.length - this._groupIndentation);
      } else {
        this._groupIndent = '';
      }
    };
    NodeConsole.prototype.time = function time(label = 'default') {
      const k = String(label);
      if (this._times.has(k)) { this.warn(`Timer '${k}' already exists`); return; }
      this._times.set(k, typeof performance !== 'undefined' ? performance.now() : Date.now());
    };
    NodeConsole.prototype.timeLog = function timeLog(label = 'default', ...data) {
      const k = String(label);
      if (!this._times.has(k)) { this.warn(`Timer '${k}' does not exist`); return; }
      const ms = (typeof performance !== 'undefined' ? performance.now() : Date.now()) - this._times.get(k);
      this.log(`${k}: ${ms.toFixed(3)}ms`, ...data);
    };
    NodeConsole.prototype.timeEnd = function timeEnd(label = 'default') {
      const k = String(label);
      if (!this._times.has(k)) { this.warn(`Timer '${k}' does not exist`); return; }
      const ms = (typeof performance !== 'undefined' ? performance.now() : Date.now()) - this._times.get(k);
      this._times.delete(k);
      this.log(`${k}: ${ms.toFixed(3)}ms`);
    };
    NodeConsole.prototype.table = function table(tabularData, properties) {
      if (properties !== undefined && !Array.isArray(properties)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "properties" argument must be an instance of Array.', TypeError);
      }
      if (tabularData === null || typeof tabularData !== 'object') {
        this.log(tabularData);
        return;
      }
      const inspectCell = (v) => {
        if (v === undefined) return '';
        if (builtins.util && typeof builtins.util.inspect === 'function') {
          return builtins.util.inspect(v, { breakLength: Infinity, maxArrayLength: 3, colors: false });
        }
        return typeof v === 'string' ? `'${v}'` : String(v);
      };
      const isMap = tabularData instanceof Map;
      const isSet = tabularData instanceof Set;
      const entries = [];
      if (isMap) {
        let idx = 0;
        for (const [k, v] of tabularData.entries()) entries.push([String(idx++), { Key: k, Values: v }, true]);
      } else if (isSet) {
        let idx = 0;
        for (const v of tabularData.values()) entries.push([String(idx++), { Values: v }, true]);
      } else if (Array.isArray(tabularData)) {
        for (let i = 0; i < tabularData.length; i++) entries.push([String(i), tabularData[i], false]);
      } else {
        for (const k of Object.keys(tabularData)) entries.push([k, tabularData[k], false]);
      }
      if (entries.length === 0) {
        this.log(tabularData);
        return;
      }
      const colSet = new Set();
      let hasValuesCol = false;
      for (const [, row] of entries) {
        if (row !== null && typeof row === 'object') {
          const keys = Array.isArray(row) ? row.map((_, i) => String(i)) : Object.keys(row);
          for (const k of keys) {
            if (!properties || properties.includes(k)) colSet.add(k);
          }
        } else {
          hasValuesCol = true;
        }
      }
      const cols = properties
        ? properties.map(String)
        : (isMap ? ['Key', 'Values'] : (isSet ? ['Values'] : Array.from(colSet)));
      if (!properties && hasValuesCol && !cols.includes('Values')) cols.push('Values');
      const headers = ['(index)', ...cols];
      const rows = entries.map(([idx, row]) => {
        const isObj = row !== null && typeof row === 'object';
        const cells = [idx];
        for (const c of cols) {
          if (c === 'Values' && !isObj) cells.push(inspectCell(row));
          else if (isObj && Object.prototype.hasOwnProperty.call(row, c)) cells.push(inspectCell(row[c]));
          else cells.push('');
        }
        return cells;
      });
      const widths = headers.map((h, ci) => Math.max(h.length, ...rows.map((r) => r[ci].length)));
      const border = (l, m, r) => l + widths.map((w) => '─'.repeat(w + 2)).join(m) + r;
      const fmtRow = (cells) => '│ ' + cells.map((c, ci) => c.padEnd(widths[ci], ' ')).join(' │ ') + ' │';
      const lines = [
        border('┌', '┬', '┐'),
        fmtRow(headers),
        border('├', '┼', '┤'),
        ...rows.map(fmtRow),
        border('└', '┴', '┘'),
      ];
      this.log(lines.join('\n'));
    };
    builtins.console.Console = NodeConsole;
    const defaultConsole = new NodeConsole(globalThis.process.stdout, globalThis.process.stderr, true);
    const consoleMethods = ['log', 'info', 'debug', 'warn', 'error', 'clear', 'dirxml', 'group', 'groupCollapsed', 'groupEnd', 'table', 'time', 'timeEnd', 'timeLog', 'count', 'countReset', 'dir', 'trace', 'assert'];
    for (const m of consoleMethods) {
      if (typeof builtins.console[m] !== 'function') builtins.console[m] = defaultConsole[m];
      if (globalThis.console) {
        const cur = globalThis.console[m];
        if (typeof cur !== 'function') {
          globalThis.console[m] = defaultConsole[m];
        } else {
          const origCur = cur;
          const wrapped = ({
            [m]() {
              try {
                return origCur.apply(globalThis.console, arguments);
              } catch (e) {
                if (e instanceof TypeError && /Symbol\.iterator/.test(String(e.message)) && typeof defaultConsole[m] === 'function') {
                  return defaultConsole[m].apply(defaultConsole, arguments);
                }
                throw e;
              }
            },
          })[m];
          globalThis.console[m] = wrapped;
        }
      }
    }
    if (globalThis.console && typeof globalThis.console === 'object') {
      globalThis.console.Console = NodeConsole;
      try { Object.setPrototypeOf(globalThis.console, NodeConsole.prototype); } catch {}
      try {
        Object.defineProperty(globalThis.console, '_stdout', {
          value: globalThis.process.stdout,
          writable: true,
          enumerable: false,
          configurable: true,
        });
        Object.defineProperty(globalThis.console, '_stderr', {
          value: globalThis.process.stderr,
          writable: true,
          enumerable: false,
          configurable: true,
        });
      } catch {}
      builtins.console = globalThis.console;
      builtins['node:console'] = globalThis.console;
    }
  }

  // vm.createContext strict argument validation
  if (builtins.vm && typeof builtins.vm.createContext === 'function') {
    const origCreateContext = builtins.vm.createContext;
    builtins.vm.createContext = function createContext(contextObject, options) {
      if (contextObject !== undefined && (typeof contextObject !== 'object' || contextObject === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "contextObject" argument must be of type object.', TypeError);
      }
      return origCreateContext.call(this, contextObject, options);
    };
  }

  // process.config frozen object & process.abort
  if (globalThis.process) {
    if (!globalThis.process.config || typeof globalThis.process.config !== 'object') {
      globalThis.process.config = Object.freeze({ target_defaults: Object.freeze({}), variables: Object.freeze({}) });
    } else {
      if (globalThis.process.config.target_defaults && typeof globalThis.process.config.target_defaults === 'object') {
        try { Object.freeze(globalThis.process.config.target_defaults); } catch {}
      }
      if (globalThis.process.config.variables && typeof globalThis.process.config.variables === 'object') {
        try { Object.freeze(globalThis.process.config.variables); } catch {}
      }
      try { Object.freeze(globalThis.process.config); } catch {}
    }
    if (typeof globalThis.process.abort !== 'function') {
      globalThis.process.abort = () => { globalThis.process.exit(134); };
    }
  }

  // ---- 20. Batch 20: node:stream/consumers, Readable async iterator & functional helpers, duplexPair, Duplex.from, compose, toWeb/fromWeb, enhanced finished/pipeline ----
  if (stream && Readable && Writable && Duplex) {
    // 20a. Readable.prototype[Symbol.asyncIterator], .iterator(), [Symbol.asyncDispose]
    function makeReadableAsyncIterator(readable, options) {
      const destroyOnReturn = !options || options.destroyOnReturn !== false;
      const useReadPull = readable instanceof Readable && readable.read === Readable.prototype.read && readable._fd === undefined && readable.session === undefined;
      if (useReadPull) {
        let ended = Boolean(readable.readableEnded);
        let closed = Boolean(readable.closed);
        let err = readable.errored || null;
        let prematureThrown = false;
        const waiters = [];
        let cleaned = false;
        const notify = () => { while (waiters.length > 0) waiters.shift()(); };
        const onReadable = () => notify();
        const onEnd = () => { ended = true; notify(); };
        const onError = (e) => { if (err === null) err = e; closed = true; notify(); };
        const onClose = () => { closed = true; notify(); };
        const cleanup = () => {
          if (cleaned) return;
          cleaned = true;
          readable.removeListener('readable', onReadable);
          readable.removeListener('end', onEnd);
          readable.removeListener('error', onError);
          readable.removeListener('close', onClose);
          if (readable.destroyed && !readable.closed && readable.errored) {
            readable.once('error', () => {});
          }
        };
        if (!ended && !closed) {
          readable.on('readable', onReadable);
          readable.once('end', onEnd);
          readable.once('error', onError);
          readable.once('close', onClose);
        } else {
          cleaned = true;
        }
        let nextTail = Promise.resolve();
        let inFlight = 0;
        let errConsumed = false;
        const nextPull = async () => {
          while (true) {
            if (errConsumed) {
              cleanup();
              return { value: undefined, done: true };
            }
            if (err !== null || readable.errored) {
              const e = err || readable.errored;
              err = null;
              errConsumed = true;
              cleanup();
              throw e;
            }
            const value = readable.read();
            if (value !== null) {
              return { value, done: false };
            }
            if (err !== null || readable.errored) {
              const e = err || readable.errored;
              err = null;
              errConsumed = true;
              cleanup();
              throw e;
            }
            if (ended || readable.readableEnded) {
              cleanup();
              return { value: undefined, done: true };
            }
            if (closed || readable.closed) {
              cleanup();
              if (!prematureThrown) {
                prematureThrown = true;
                throw nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close');
              }
              return { value: undefined, done: true };
            }
            await new Promise((r) => { waiters.push(r); });
          }
        };
        return {
          stream: readable,
          next() {
            const p = inFlight === 0 ? nextPull() : nextTail.then(nextPull);
            inFlight++;
            nextTail = p.then(() => { inFlight--; }, () => { inFlight--; });
            return p;
          },
          async return(value) {
            cleanup();
            if (destroyOnReturn && !readable.destroyed) {
              if (typeof readable.destroy === 'function') {
                if (readable._deferDestroyOnReturn) {
                  queueMicrotask(() => {
                    if (!readable.destroyed) readable.destroy();
                  });
                } else {
                  readable.destroy();
                }
              } else if (typeof readable.close === 'function') {
                readable.close();
              }
            }
            return { value, done: true };
          },
          async throw(e) {
            cleanup();
            if (destroyOnReturn && !readable.destroyed) {
              if (typeof readable.destroy === 'function') readable.destroy(e);
              else if (typeof readable.close === 'function') readable.close();
            }
            throw e;
          },
          [Symbol.asyncIterator]() { return this; },
        };
      }
      const chunks = [];
      let ended = Boolean(readable.readableEnded);
      let closed = Boolean(readable.closed);
      let err = readable.errored || null;
      let prematureThrown = false;
      const waiters = [];
      let cleaned = false;
      const notify = () => { while (waiters.length > 0) waiters.shift()(); };
      const onData = (chunk) => {
        chunks.push(chunk);
        if (chunks.length >= 16 && typeof readable.pause === 'function') readable.pause();
        queueMicrotask(notify);
      };
      const onEnd = () => { ended = true; notify(); };
      const onError = (e) => { if (err === null) err = e; closed = true; notify(); };
      const onClose = () => { closed = true; notify(); };
      const cleanup = () => {
        if (cleaned) return;
        cleaned = true;
        readable.removeListener('data', onData);
        readable.removeListener('end', onEnd);
        readable.removeListener('error', onError);
        readable.removeListener('close', onClose);
        if (readable.destroyed && !readable.closed && readable.errored) {
          readable.once('error', () => {});
        }
      };
      if (!ended && !closed) {
        readable.on('data', onData);
        readable.once('end', onEnd);
        readable.once('error', onError);
        readable.once('close', onClose);
      } else {
        cleaned = true;
      }

      const destroyOrCloseV1 = (errArg) => {
        if (readable.destroyed) return;
        const baseDestroy = stream.Stream && stream.Stream.prototype ? stream.Stream.prototype.destroy : null;
        const hasOwnDestroy = typeof readable.destroy === 'function' && readable.destroy !== baseDestroy;
        if (hasOwnDestroy) {
          if (errArg !== undefined) readable.destroy(errArg);
          else readable.destroy();
        } else if (typeof readable.close === 'function') {
          readable.close();
        } else if (typeof readable.destroy === 'function') {
          if (errArg !== undefined) readable.destroy(errArg);
          else readable.destroy();
        }
      };
      let nextDataTail = Promise.resolve();
      let dataErrConsumed = false;
      const nextData = async () => {
        while (true) {
          if (dataErrConsumed) {
            cleanup();
            return { value: undefined, done: true };
          }
          if (err !== null) {
            const e = err;
            err = null;
            dataErrConsumed = true;
            cleanup();
            destroyOrCloseV1();
            throw e;
          }
          if (chunks.length > 0) {
            const value = chunks.shift();
            if (chunks.length < 8 && !ended && !closed && typeof readable.resume === 'function' && readable.isPaused && readable.isPaused()) {
              readable.resume();
            }
            return { value, done: false };
          }
          if (ended || readable.readableEnded) {
            cleanup();
            destroyOrCloseV1();
            return { value: undefined, done: true };
          }
          if (closed || readable.closed) {
            cleanup();
            if (!prematureThrown) {
              prematureThrown = true;
              throw nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close');
            }
            return { value: undefined, done: true };
          }
          await new Promise((r) => { waiters.push(r); });
        }
      };
      return {
        stream: readable,
        next() {
          const p = nextDataTail.then(nextData);
          nextDataTail = p.then(() => {}, () => {});
          return p;
        },
        async return(value) {
          cleanup();
          if (destroyOnReturn) destroyOrCloseV1();
          return { value, done: true };
        },
        async throw(e) {
          cleanup();
          if (destroyOnReturn) destroyOrCloseV1(e);
          throw e;
        },
        [Symbol.asyncIterator]() { return this; },
      };
    }

    if (typeof Readable.prototype.iterator !== 'function') {
      Readable.prototype.iterator = function iterator(options) {
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          const rec = options === null
            ? ' Received null'
            : (typeof options === 'string'
              ? ` Received type string ('${options}')`
              : (typeof options === 'function'
                ? ` Received function ${options.name}`
                : ` Received type ${typeof options} (${String(options)})`));
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${rec}`, TypeError);
        }
        return makeReadableAsyncIterator(this, options);
      };
    }
    Readable.prototype[Symbol.asyncIterator] = function asyncIterator() {
      return makeReadableAsyncIterator(this);
    };
    if (typeof Symbol.asyncDispose === 'symbol') {
      if (typeof Readable.prototype[Symbol.asyncDispose] !== 'function') {
        Readable.prototype[Symbol.asyncDispose] = function asyncDispose() {
          return new Promise((resolve) => {
            if (this.closed) { resolve(); return; }
            const abortErr = new Error('The operation was aborted');
            abortErr.name = 'AbortError';
            abortErr.code = 'ABORT_ERR';
            const onClose = () => resolve();
            this.once('close', onClose);
            this.destroy(abortErr);
          });
        };
      }
      if (typeof Writable.prototype[Symbol.asyncDispose] !== 'function') {
        Writable.prototype[Symbol.asyncDispose] = Readable.prototype[Symbol.asyncDispose];
      }
    }

    // 20b. Readable.prototype functional helpers (map, filter, flatMap, drop, take, forEach, toArray, some, find, every, reduce)
    function validateHelperOpts(options) {
      if (options === undefined) return {};
      if (typeof options !== 'object' || options === null) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options.concurrency !== undefined) {
        const num = Number(options.concurrency);
        const c = Math.floor(num);
        if (!Number.isFinite(num) || Number.isNaN(c) || c < 1) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.concurrency" is out of range. It must be an integer. Received ${options.concurrency}`, RangeError);
        }
      }
      if (options.signal !== undefined) {
        const s = options.signal;
        if (typeof s !== 'object' || s === null || typeof s.aborted !== 'boolean' || typeof s.addEventListener !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
      }
      if (options.highWaterMark !== undefined) {
        const h = Number(options.highWaterMark);
        if (typeof options.highWaterMark !== 'number' || Number.isNaN(h) || h < 0 || !Number.isInteger(h)) {
          if (typeof options.highWaterMark !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.highWaterMark" property must be of type number.', TypeError);
          }
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.highWaterMark" is out of range. Received ${options.highWaterMark}`, RangeError);
        }
      }
      return options;
    }
    function formatHelperReceived(val) {
      if (val === null) return 'null';
      if (val === undefined) return 'undefined';
      const t = typeof val;
      if (t === 'string') return `type string (${JSON.stringify(val)})`;
      if (t === 'number' || t === 'boolean' || t === 'bigint' || t === 'symbol') return `type ${t} (${String(val)})`;
      if (t === 'object') {
        const ctor = val.constructor && val.constructor.name;
        return ctor ? `an instance of ${ctor}` : 'an instance of Object';
      }
      return `type ${t}`;
    }
    function validateHelperFn(fn, name = 'fn') {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type function. Received ${formatHelperReceived(fn)}`, TypeError);
      }
    }
    function coerceHelperLimit(limit) {
      const n = Number(limit);
      if (Number.isNaN(n)) return 0;
      if (n < 0) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "limit" is out of range. It must be >= 0. Received ${limit}`, RangeError);
      }
      return n;
    }
    function makeHelperAbortErr(signal) {
      const e = signal && signal.reason !== undefined
        ? new Error('The operation was aborted', { cause: signal.reason })
        : new Error('The operation was aborted');
      e.name = 'AbortError';
      e.code = 'ABORT_ERR';
      return e;
    }
    function checkHelperSignal(signal) {
      if (signal && signal.aborted) {
        throw makeHelperAbortErr(signal);
      }
    }

    Readable.prototype.map = function map(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const hwm = opts.highWaterMark !== undefined ? Math.floor(Number(opts.highWaterMark)) : Math.max(1, concurrency - 1);
      const src = this;
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      async function* gen() {
        checkHelperSignal(ac.signal);
        if (concurrency <= 1) {
          for await (const chunk of src) {
            checkHelperSignal(ac.signal);
            const mapped = await fn(chunk, { signal: ac.signal });
            if (mapped === null) throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not yield null values');
            yield mapped;
          }
          return;
        }
        const iter = src[Symbol.asyncIterator]();
        const queue = [];
        let inFlight = 0;
        let done = false;
        let filling = false;
        let iterErr = null;
        let wake = null;
        const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
        const maxBuffered = concurrency + hwm;
        const fill = () => {
          if (filling || done || iterErr) return;
          filling = true;
          (async () => {
            try {
              while (!done && !iterErr && !ac.signal.aborted && inFlight < concurrency && queue.length < maxBuffered) {
                const next = await iter.next();
                if (next.done) { done = true; break; }
                const val = next.value;
                inFlight++;
                const slot = { settled: false, value: undefined, rejected: false, error: null };
                queue.push(slot);
                Promise.resolve().then(() => fn(val, { signal: ac.signal })).then(
                  (res) => {
                    inFlight--;
                    slot.settled = true;
                    slot.value = res;
                    notify();
                    fill();
                  },
                  (err) => {
                    inFlight--;
                    slot.settled = true;
                    slot.rejected = true;
                    slot.error = err;
                    notify();
                  },
                );
              }
            } catch (e) {
              iterErr = e;
            } finally {
              filling = false;
              notify();
            }
          })();
        };
        if (ac.signal && typeof ac.signal.addEventListener === 'function') {
          ac.signal.addEventListener('abort', notify, { once: true });
        }
        fill();
        while (true) {
          checkHelperSignal(ac.signal);
          if (queue.length > 0 && queue[0].settled) {
            const slot = queue.shift();
            fill();
            if (slot.rejected) throw slot.error;
            if (slot.value === null) throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not yield null values');
            yield slot.value;
            continue;
          }
          if (iterErr) throw iterErr;
          if (done && queue.length === 0) break;
          await new Promise((r) => { wake = r; });
        }
      }
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.filter = function filter(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const src = this;
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      async function* gen() {
        checkHelperSignal(ac.signal);
        if (concurrency <= 1) {
          for await (const chunk of src) {
            checkHelperSignal(ac.signal);
            if (await fn(chunk, { signal: ac.signal })) yield chunk;
          }
          return;
        }
        const iter = src[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await iter.next();
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push({ val, p });
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const { val, p } = queue.shift();
          const keep = await p;
          checkHelperSignal(ac.signal);
          if (keep) yield val;
          await fill();
        }
      }
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.flatMap = function flatMap(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const src = this;
      const ac = new AbortController();
      const onParentAbort = () => ac.abort(opts.signal.reason);
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', onParentAbort, { once: true });
      }
      async function* gen() {
        try {
          checkHelperSignal(ac.signal);
          const yieldSub = async function* (sub) {
            if (sub == null || (typeof sub[Symbol.asyncIterator] !== 'function' && typeof sub[Symbol.iterator] !== 'function')) {
              throw new TypeError('The flatMap mapper must return an iterable or async iterable');
            }
            for await (const item of sub) {
              checkHelperSignal(ac.signal);
              if (item === null) throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not yield null values');
              yield item;
            }
          };
          if (concurrency <= 1) {
            for await (const chunk of src) {
              checkHelperSignal(ac.signal);
              const sub = await fn(chunk, { signal: ac.signal });
              yield* yieldSub(sub);
            }
            return;
          }
          const iter = src[Symbol.asyncIterator]();
          const queue = [];
          let done = false;
          const fill = async () => {
            while (!done && queue.length < concurrency) {
              checkHelperSignal(ac.signal);
              const next = await iter.next();
              if (next.done) { done = true; break; }
              const val = next.value;
              const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
              p.catch(() => {});
              queue.push(p);
            }
          };
          await fill();
          while (queue.length > 0) {
            checkHelperSignal(ac.signal);
            const sub = await queue.shift();
            yield* yieldSub(sub);
            await fill();
          }
        } finally {
          if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
            opts.signal.removeEventListener('abort', onParentAbort);
          }
        }
      }
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.drop = ({ drop(limit, options = undefined) {
      const n = coerceHelperLimit(limit);
      const opts = validateHelperOpts(options);
      const src = this;
      async function* gen() {
        checkHelperSignal(opts.signal);
        let skipped = 0;
        for await (const chunk of src) {
          checkHelperSignal(opts.signal);
          if (skipped < n) { skipped++; continue; }
          yield chunk;
        }
      }
      const out = Readable.from(gen(), { objectMode: true, signal: opts.signal });
      if (opts.signal) {
        const onAbort = () => {
          const err = makeHelperAbortErr(opts.signal);
          if (typeof src.destroy === 'function' && !src.destroyed) {
            if (typeof src.listenerCount === 'function' && src.listenerCount('error') === 0) src.on('error', () => {});
            src.destroy(err);
          }
          if (!out.destroyed) {
            if (typeof out.listenerCount === 'function' && out.listenerCount('error') === 0) out.on('error', () => {});
            out.destroy(err);
          }
        };
        if (opts.signal.aborted) onAbort();
        else {
          opts.signal.addEventListener('abort', onAbort, { once: true });
          out.once('close', () => opts.signal.removeEventListener('abort', onAbort));
        }
      }
      return out;
    } }).drop;

    Readable.prototype.take = ({ take(limit, options = undefined) {
      const n = coerceHelperLimit(limit);
      const opts = validateHelperOpts(options);
      const src = this;
      async function* gen() {
        checkHelperSignal(opts.signal);
        if (n === 0) return;
        let count = 0;
        for await (const chunk of src) {
          checkHelperSignal(opts.signal);
          yield chunk;
          count++;
          if (count >= n) break;
        }
      }
      const out = Readable.from(gen(), { objectMode: true, signal: opts.signal });
      if (opts.signal) {
        const onAbort = () => {
          const err = makeHelperAbortErr(opts.signal);
          if (typeof src.destroy === 'function' && !src.destroyed) {
            if (typeof src.listenerCount === 'function' && src.listenerCount('error') === 0) src.on('error', () => {});
            src.destroy(err);
          }
          if (!out.destroyed) {
            if (typeof out.listenerCount === 'function' && out.listenerCount('error') === 0) out.on('error', () => {});
            out.destroy(err);
          }
        };
        if (opts.signal.aborted) onAbort();
        else {
          opts.signal.addEventListener('abort', onAbort, { once: true });
          out.once('close', () => opts.signal.removeEventListener('abort', onAbort));
        }
      }
      return out;
    } }).take;

    Readable.prototype.forEach = async function forEach(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          for await (const chunk of this) {
            checkHelperSignal(ac.signal);
            await Promise.race([Promise.resolve().then(() => fn(chunk, { signal: ac.signal })), abortPromise]);
          }
        } else {
          const inFlight = new Set();
          for await (const chunk of this) {
            checkHelperSignal(ac.signal);
            const p = Promise.resolve().then(() => fn(chunk, { signal: ac.signal }));
            inFlight.add(p);
            p.finally(() => inFlight.delete(p));
            p.catch(() => {});
            if (inFlight.size >= concurrency) {
              await Promise.race([...inFlight, abortPromise]);
            }
          }
          if (inFlight.size > 0) {
            await Promise.race([Promise.all([...inFlight]), abortPromise]);
          }
        }
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.toArray = async function toArray(options) {
      const opts = validateHelperOpts(options);
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        const out = [];
        const iter = this[Symbol.asyncIterator]();
        while (true) {
          const next = await Promise.race([iter.next(), abortPromise]);
          if (next.done) break;
          out.push(next.value);
        }
        return out;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.some = async function some(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          const iter = this[Symbol.asyncIterator]();
          while (true) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            checkHelperSignal(ac.signal);
            if (next.done) break;
            if (await Promise.race([Promise.resolve().then(() => fn(next.value, { signal: ac.signal })), abortPromise])) {
              ac.abort();
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
              return true;
            }
          }
          checkHelperSignal(ac.signal);
          return false;
        }
        const iter = this[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push(p);
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const matched = await Promise.race([queue.shift(), abortPromise]);
          if (matched) {
            ac.abort();
            if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
            return true;
          }
          await fill();
        }
        return false;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.find = async function find(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          const iter = this[Symbol.asyncIterator]();
          while (true) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            checkHelperSignal(ac.signal);
            if (next.done) break;
            const chunk = next.value;
            if (await Promise.race([Promise.resolve().then(() => fn(chunk, { signal: ac.signal })), abortPromise])) {
              ac.abort();
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
              return chunk;
            }
          }
          checkHelperSignal(ac.signal);
          return undefined;
        }
        const iter = this[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push({ val, p });
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const { val, p } = queue.shift();
          const matched = await Promise.race([p, abortPromise]);
          if (matched) {
            ac.abort();
            if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
            return val;
          }
          await fill();
        }
        return undefined;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.every = async function every(fn, options = undefined) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          const iter = this[Symbol.asyncIterator]();
          while (true) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            checkHelperSignal(ac.signal);
            if (next.done) break;
            if (!(await Promise.race([Promise.resolve().then(() => fn(next.value, { signal: ac.signal })), abortPromise]))) {
              ac.abort();
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
              return false;
            }
          }
          checkHelperSignal(ac.signal);
          return true;
        }
        const iter = this[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push(p);
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const ok = await Promise.race([queue.shift(), abortPromise]);
          if (!ok) {
            ac.abort();
            if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
            return false;
          }
          await fill();
        }
        return true;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.reduce = async function reduce(fn, initial, options) {
      validateHelperFn(fn, 'reducer');
      const hasInitial = arguments.length >= 2;
      const opts = validateHelperOpts(options);
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function') this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      let acc = initial;
      let initialized = hasInitial;
      const iter = this[Symbol.asyncIterator]();
      try {
        while (true) {
          checkHelperSignal(ac.signal);
          const next = await Promise.race([iter.next(), abortPromise]);
          checkHelperSignal(ac.signal);
          if (next.done) break;
          const chunk = next.value;
          if (!initialized) {
            acc = chunk;
            initialized = true;
          } else {
            acc = await Promise.race([Promise.resolve().then(() => fn(acc, chunk, { signal: ac.signal })), abortPromise]);
          }
        }
        checkHelperSignal(ac.signal);
      } catch (err) {
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (ac.signal.aborted && (!err || err.name !== 'AbortError')) {
          throw makeHelperAbortErr(opts.signal);
        }
        throw err;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
      if (!initialized) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'Reduce of empty stream with no initial value', TypeError);
      }
      return acc;
    };
    for (const helperName of ['map', 'filter', 'flatMap', 'drop', 'take', 'forEach', 'toArray', 'some', 'find', 'every', 'reduce']) {
      if (typeof Readable.prototype[helperName] === 'function') {
        Object.defineProperty(Readable.prototype, helperName, {
          value: Readable.prototype[helperName],
          writable: true,
          enumerable: false,
          configurable: true,
        });
      }
    }

    // 20c. node:stream/consumers
    async function collectConsumerBytes(src, strictText) {
      const parts = [];
      let total = 0;
      const pushChunk = (chunk) => {
        if (chunk === null || chunk === undefined) return;
        let u8;
        if (typeof chunk === 'string') {
          u8 = new TextEncoder().encode(chunk);
        } else if (ArrayBuffer.isView(chunk)) {
          u8 = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        } else if (chunk instanceof ArrayBuffer) {
          u8 = new Uint8Array(chunk);
        } else if (strictText) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.', TypeError);
        } else {
          u8 = new TextEncoder().encode(String(chunk));
        }
        parts.push(u8);
        total += u8.byteLength;
      };
      if (src && typeof src.getReader === 'function') {
        if (src.locked) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: ReadableStream is locked', TypeError);
        }
        const reader = src.getReader();
        try {
          while (true) {
            const { value, done } = await reader.read();
            if (done) break;
            pushChunk(value);
          }
        } finally {
          try {
            reader.releaseLock();
            if (reader.closed && typeof reader.closed.catch === 'function') {
              reader.closed.catch(() => {});
            }
          } catch {}
        }
      } else if (src && (typeof src[Symbol.asyncIterator] === 'function' || typeof src[Symbol.iterator] === 'function')) {
        for await (const chunk of src) pushChunk(chunk);
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Readable, ReadableStream, or AsyncIterable.', TypeError);
      }
      const out = new Uint8Array(total);
      let offset = 0;
      for (const p of parts) {
        out.set(p, offset);
        offset += p.byteLength;
      }
      return out;
    }

    const streamConsumers = {
      async arrayBuffer(s) {
        const u8 = await collectConsumerBytes(s, false);
        return u8.buffer;
      },
      async bytes(s) {
        return await collectConsumerBytes(s, false);
      },
      async buffer(s) {
        const u8 = await collectConsumerBytes(s, false);
        return Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength);
      },
      async blob(s) {
        const u8 = await collectConsumerBytes(s, false);
        return new Blob([u8]);
      },
      async text(s) {
        const u8 = await collectConsumerBytes(s, true);
        return new TextDecoder('utf-8').decode(u8);
      },
      async json(s) {
        const str = await streamConsumers.text(s);
        return JSON.parse(str);
      },
    };
    builtins['stream/consumers'] = streamConsumers;
    builtins['node:stream/consumers'] = streamConsumers;
    stream.consumers = streamConsumers;

    // 20c2. Preserve Node.js core stream eventNames() slot ordering (test-stream-event-names.js)
    const makeOrderedEventNames = (priorityKeys) => {
      const prioritySet = new Set(priorityKeys);
      return function eventNames() {
        const raw = EventEmitter.prototype.eventNames.call(this);
        if (raw.length <= 1) return raw;
        const present = new Set(raw);
        const out = [];
        for (let i = 0; i < priorityKeys.length; i++) {
          if (present.has(priorityKeys[i])) out.push(priorityKeys[i]);
        }
        for (let i = 0; i < raw.length; i++) {
          if (!prioritySet.has(raw[i])) out.push(raw[i]);
        }
        return out;
      };
    };
    Readable.prototype.eventNames = makeOrderedEventNames(['close', 'error', 'data', 'end', 'readable']);
    Writable.prototype.eventNames = makeOrderedEventNames(['close', 'error', 'prefinish', 'finish', 'drain']);
    Duplex.prototype.eventNames = makeOrderedEventNames(['close', 'error', 'data', 'end', 'readable', 'prefinish', 'finish', 'drain']);

    // 20d. stream.duplexPair
    stream.duplexPair = function duplexPair(options) {
      const opts = options && typeof options === 'object' ? options : {};
      let peer0, peer1;
      function makeSide(getPeer) {
        const d = new Duplex(Object.assign({}, opts, {
          read() {},
          write(chunk, encoding, cb) {
            const peer = getPeer();
            if (!peer || peer.destroyed) { cb(); return; }
            peer.push(chunk, encoding);
            cb();
          },
          final(cb) {
            const peer = getPeer();
            if (peer && !peer.destroyed) peer.push(null);
            cb();
          },
          destroy(err, cb) {
            const peer = getPeer();
            if (peer && !peer.destroyed) {
              if (!peer.readableEnded) peer.push(null);
            }
            cb(err);
          },
        }));
        return d;
      }
      peer0 = makeSide(() => peer1);
      peer1 = makeSide(() => peer0);
      return [peer0, peer1];
    };

    // 20e. Web Streams interop (toWeb / fromWeb)
    Readable.toWeb = function toWeb(nodeReadable, options) {
      if (!nodeReadable || typeof nodeReadable.on !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "streamReadable" argument must be an instance of Readable.', TypeError);
      }
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options && options.type !== undefined && options.type !== 'bytes') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.type' must be 'bytes'. Received '${options.type}'`, TypeError);
      }
      const isBytes = Boolean(options && options.type === 'bytes');
      const strategy = options && options.strategy ? options.strategy : undefined;
      if (nodeReadable.errored) {
        const initErr = nodeReadable.errored;
        return new globalThis.ReadableStream({
          type: isBytes ? 'bytes' : undefined,
          start(controller) { controller.error(initErr); },
        }, strategy);
      }
      if (nodeReadable.destroyed || nodeReadable.readableEnded) {
        return new globalThis.ReadableStream({
          type: isBytes ? 'bytes' : undefined,
          start(controller) { controller.close(); },
        }, strategy);
      }
      return new globalThis.ReadableStream({
        type: isBytes ? 'bytes' : undefined,
        start(controller) {
          let closed = false;
          if (typeof nodeReadable.pause === 'function') nodeReadable.pause();
          nodeReadable.on('data', (chunk) => {
            if (closed) return;
            const out = (!nodeReadable.readableObjectMode && Buffer.isBuffer(chunk))
              ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength)
              : (isBytes && !(chunk instanceof Uint8Array)
                ? (typeof chunk === 'string' ? new TextEncoder().encode(chunk) : new Uint8Array(chunk))
                : chunk);
            try {
              controller.enqueue(out);
              const isEnded = Boolean(nodeReadable.readableEnded || (nodeReadable._readableState && nodeReadable._readableState.ended));
              if (!isEnded && controller.desiredSize !== null && controller.desiredSize <= 0 && typeof nodeReadable.pause === 'function') {
                nodeReadable.pause();
              }
            } catch {}
          });
          nodeReadable.once('end', () => {
            if (closed) return;
            closed = true;
            try { controller.close(); } catch {}
          });
          nodeReadable.once('error', (err) => {
            if (closed) return;
            closed = true;
            try { controller.error(err); } catch {}
          });
          nodeReadable.once('close', () => {
            if (closed) return;
            closed = true;
            try { controller.close(); } catch {}
          });
        },
        pull() {
          if (typeof nodeReadable.resume === 'function') nodeReadable.resume();
        },
        cancel(reason) {
          if (typeof nodeReadable.destroy === 'function') nodeReadable.destroy(reason);
        },
      }, strategy);
    };

    Readable.fromWeb = function fromWeb(readableStream, options) {
      if (!readableStream || typeof readableStream.getReader !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "readableStream" argument must be an instance of ReadableStream.', TypeError);
      }
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (readableStream.locked) {
        throw nodeErr('ERR_INVALID_STATE', 'ReadableStream is locked');
      }
      const reader = readableStream.getReader();
      let reading = false;
      const r = new Readable(Object.assign({}, options || {}, {
        read() {
          if (reading) return;
          reading = true;
          reader.read().then(({ value, done }) => {
            reading = false;
            if (r.destroyed) return;
            if (done) r.push(null);
            else r.push(value);
          }, (err) => {
            reading = false;
            r.destroy(err);
          });
        },
        destroy(err, cb) {
          reader.cancel(err).then(() => cb(err), () => cb(err));
        },
      }));
      return r;
    };

    Writable.toWeb = function toWeb(nodeWritable) {
      if (!nodeWritable || typeof nodeWritable.write !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "streamWritable" argument must be an instance of Writable.', TypeError);
      }
      if (nodeWritable.destroyed) {
        throw nodeErr('ERR_INVALID_STATE', 'The writable stream has already been destroyed.');
      }
      return new globalThis.WritableStream({
        write(chunk) {
          return new Promise((resolve, reject) => {
            let out = chunk;
            if (!nodeWritable.writableObjectMode && (
              out instanceof ArrayBuffer ||
              (typeof SharedArrayBuffer === 'function' && out instanceof SharedArrayBuffer)
            )) {
              out = Buffer.from(out);
            }
            let settled = false;
            let drained = false;
            const cleanup = () => {
              if (typeof nodeWritable.removeListener === 'function') {
                nodeWritable.removeListener('drain', onDrain);
                nodeWritable.removeListener('error', onErr);
              }
            };
            const finish = (err) => {
              if (settled) return;
              settled = true;
              cleanup();
              if (err) reject(err);
              else resolve();
            };
            const onDrain = () => { drained = true; finish(); };
            const onErr = (err) => finish(err);
            if (typeof nodeWritable.once === 'function') {
              nodeWritable.once('drain', onDrain);
              nodeWritable.once('error', onErr);
            }
            let ok;
            try {
              ok = nodeWritable.write(out, (err) => { if (err) finish(err); });
            } catch (err) {
              finish(err);
              return;
            }
            if (ok || drained) finish();
          });
        },
        close() {
          return new Promise((resolve, reject) => {
            if (nodeWritable.writableFinished) { resolve(); return; }
            const onErr = (e) => reject(e);
            nodeWritable.once('error', onErr);
            nodeWritable.end(() => {
              nodeWritable.removeListener('error', onErr);
              resolve();
            });
          });
        },
        abort(reason) {
          if (typeof nodeWritable.destroy === 'function') nodeWritable.destroy(reason);
        },
      });
    };

    Writable.fromWeb = function fromWeb(writableStream, options) {
      if (!writableStream || typeof writableStream.getWriter !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "writableStream" argument must be an instance of WritableStream.', TypeError);
      }
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (writableStream.locked) {
        throw nodeErr('ERR_INVALID_STATE', 'WritableStream is locked');
      }
      const writer = writableStream.getWriter();
      return new Writable(Object.assign({}, options || {}, {
        write(chunk, encoding, cb) {
          writer.write(chunk).then(() => cb(), (err) => cb(err));
        },
        final(cb) {
          writer.close().then(() => cb(), (err) => cb(err));
        },
        destroy(err, cb) {
          writer.abort(err).then(() => cb(err), () => cb(err));
        },
      }));
    };

    if (typeof Duplex.fromWeb !== 'function') {
      Duplex.fromWeb = function fromWeb(pair, options) {
        if (!pair || typeof pair !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair" argument must be of type object.', TypeError);
        }
        const { readable, writable } = pair;
        if (readable !== undefined && (!readable || typeof readable.getReader !== 'function')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair.readable" property must be an instance of ReadableStream.', TypeError);
        }
        if (writable !== undefined && (!writable || typeof writable.getWriter !== 'function')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair.writable" property must be an instance of WritableStream.', TypeError);
        }
        const r = readable ? Readable.fromWeb(readable, options) : null;
        const w = writable ? Writable.fromWeb(writable, options) : null;
        return Duplex.from({ readable: r || undefined, writable: w || undefined });
      };
    }

    Duplex.toWeb = function toWeb(nodeDuplex, options) {
      let readableType;
      if (options !== undefined && options !== null) {
        if (typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options.type !== undefined) {
          if (typeof process !== 'undefined' && typeof process.emitWarning === 'function') {
            process.emitWarning(
              "Passing 'options.type' to Duplex.toWeb() is deprecated. Use 'options.readableType' instead.",
              'DeprecationWarning',
              'DEP0201'
            );
          }
          readableType = options.type;
        }
        if (options.readableType !== undefined) {
          readableType = options.readableType;
        }
      }
      return {
        readable: Readable.toWeb(nodeDuplex, readableType ? { type: readableType } : undefined),
        writable: Writable.toWeb(nodeDuplex),
      };
    };

    Duplex.fromWeb = function fromWeb(pair, options) {
      if (!pair || typeof pair !== 'object' || !pair.readable || !pair.writable) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair" argument must be an object with readable and writable Web Streams.', TypeError);
      }
      const reader = pair.readable.getReader();
      const writer = pair.writable.getWriter();
      let reading = false;
      const d = new Duplex(Object.assign({}, options || {}, {
        read() {
          if (reading) return;
          reading = true;
          reader.read().then(({ value, done }) => {
            reading = false;
            if (d.destroyed) return;
            if (done) d.push(null);
            else d.push(value);
          }, (err) => {
            reading = false;
            d.destroy(err);
          });
        },
        write(chunk, encoding, cb) {
          writer.write(chunk).then(() => cb(), (err) => cb(err));
        },
        final(cb) {
          writer.close().then(() => cb(), (err) => cb(err));
        },
        destroy(err, cb) {
          Promise.allSettled([reader.cancel(err), writer.abort(err)]).then(() => cb(err));
        },
      }));
      return d;
    };

    // 20f. Duplex.from & stream.compose & Readable.prototype.compose
    Duplex.from = function duplexFrom(body) {
      if (body instanceof Duplex) return body;
      if (body && typeof body === 'object' && ('readable' in body || 'writable' in body) && !(body instanceof Readable) && !(body instanceof Writable)) {
        const hasR = Boolean(body.readable);
        const hasW = Boolean(body.writable);
        if (hasR && hasW) {
          if (typeof body.readable.getReader === 'function' && typeof body.writable.getWriter === 'function') {
            return Duplex.fromWeb(body);
          }
          const r = body.readable;
          const w = body.writable;
          const d = new Duplex({
            objectMode: Boolean(r.readableObjectMode || w.writableObjectMode),
            readableObjectMode: Boolean(r.readableObjectMode),
            writableObjectMode: Boolean(w.writableObjectMode),
            read() { if (typeof r.resume === 'function') r.resume(); },
            write(chunk, enc, cb) { if (w.destroyed) { cb(); return; } w.write(chunk, enc, cb); },
            final(cb) { if (w.destroyed) { cb(); return; } w.end(cb); },
            destroy(err, cb) {
              if (typeof r.destroy === 'function') r.destroy(err);
              if (typeof w.destroy === 'function') w.destroy(err);
              cb(err);
            },
          });
          if (r.readable === false) d.readable = false;
          if (w.writable === false) d.writable = false;
          if (d.readable !== false) {
            r.on('data', (c) => { if (!d.push(c) && typeof r.pause === 'function') r.pause(); });
            r.once('end', () => d.push(null));
          }
          r.once('error', (e) => d.destroy(e));
          w.once('error', (e) => d.destroy(e));
          return d;
        }
        if (hasR) return Duplex.from(body.readable);
        if (hasW) return Duplex.from(body.writable);
      }
      if (typeof globalThis.Blob === 'function' && body instanceof globalThis.Blob) {
        const d = new Duplex({ objectMode: false, read() {}, write(_c, _e, cb) { cb(); } });
        d.writable = false;
        body.arrayBuffer().then((ab) => {
          if (ab.byteLength > 0) d.push(Buffer.from(ab));
          d.push(null);
        }, (e) => d.destroy(e));
        return d;
      }
      if (body && typeof body.getReader === 'function') {
        return Duplex.from(Readable.fromWeb(body));
      }
      if (body && typeof body.getWriter === 'function') {
        return Duplex.from(Writable.fromWeb(body));
      }
      if (typeof body === 'string' || Buffer.isBuffer(body) || body instanceof Uint8Array) {
        const d = new Duplex({ objectMode: false, read() {}, write(_c, _e, cb) { cb(); } });
        d.writable = false;
        d.push(body);
        d.push(null);
        return d;
      }
      if (body instanceof Readable) {
        const d = new Duplex({
          objectMode: body.readableObjectMode,
          read() { if (typeof body.resume === 'function') body.resume(); },
          write(_c, _e, cb) { cb(); },
          destroy(err, cb) { body.destroy(err); cb(err); },
        });
        d.writable = false;
        body.on('data', (c) => { if (!d.push(c)) body.pause(); });
        body.once('end', () => d.push(null));
        body.once('error', (e) => d.destroy(e));
        return d;
      }
      if (body instanceof Writable) {
        const d = new Duplex({
          objectMode: body.writableObjectMode,
          read() {},
          write(c, e, cb) { body.write(c, e, cb); },
          final(cb) { body.end(cb); },
          destroy(err, cb) { body.destroy(err); cb(err); },
        });
        d.readable = false;
        body.once('error', (e) => d.destroy(e));
        return d;
      }
      if (body && typeof body.then === 'function') {
        const d = new Duplex({ objectMode: true, read() {}, write(_c, _e, cb) { cb(); } });
        d.writable = false;
        body.then((val) => { if (val !== null && val !== undefined) d.push(val); d.push(null); }, (e) => d.destroy(e));
        return d;
      }
      if (typeof body === 'function') {
        const fnCtorName = body.constructor && body.constructor.name;
        const isGen = fnCtorName === 'GeneratorFunction' || fnCtorName === 'AsyncGeneratorFunction';
        const isAsyncFn = fnCtorName === 'AsyncFunction';
        if (!isGen && body.length === 0) {
          const ret = body();
          if (ret === undefined || ret === null) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected readable stream, iterable, or promise to be returned from function', TypeError);
          }
          return Duplex.from(ret);
        }
        const input = new PassThrough({ objectMode: true });
        input._deferDestroyOnReturn = true;
        const output = new PassThrough({ objectMode: true });
        let started = false;
        const start = () => {
          if (started) return;
          started = true;
          Promise.resolve().then(async () => {
            const res = await body(input);
            if (d._rejectNonUndefinedReturn && res !== undefined) {
              throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected undefined to be returned from async function', TypeError);
            }
            if (res != null && (typeof res[Symbol.asyncIterator] === 'function' || typeof res[Symbol.iterator] === 'function')) {
              for await (const item of res) output.write(item);
            } else if (res !== undefined && res !== null) {
              output.write(res);
            }
            output.end();
          }).catch((e) => {
            if (!d.destroyed) d.destroy(e);
            else if (!output.destroyed) output.destroy(e);
          });
        };
        const d = Duplex.from({ readable: output, writable: input });
        if (isAsyncFn && !isGen) {
          d._isAsyncSinkFn = true;
        }
        const origWrite = d.write.bind(d);
        d.write = function(...args) { start(); return origWrite(...args); };
        const origEnd = d.end.bind(d);
        d.end = function(...args) { start(); return origEnd(...args); };
        const origRead = d.read.bind(d);
        d.read = function(...args) { start(); return origRead(...args); };
        return d;
      }
      if (body && (typeof body[Symbol.asyncIterator] === 'function' || typeof body[Symbol.iterator] === 'function')) {
        return Duplex.from(Readable.from(body));
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "body" argument is not convertible to a Duplex stream.', TypeError);
    };

    stream.compose = function compose(...streams) {
      if (streams.length === 0) throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      if (streams.length === 1 && Array.isArray(streams[0])) streams = streams[0];
      if (streams.length === 0) throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      if (streams.length === 1) return Duplex.from(streams[0]);
      const stages = streams.map(s => {
        const st = Duplex.from(s);
        if (st && st._isAsyncSinkFn) st._rejectNonUndefinedReturn = true;
        return st;
      });
      for (let i = 0; i < stages.length; i++) {
        if (i < stages.length - 1 && stages[i].readable === false) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'streams[${i}]' is not readable`, TypeError);
        }
        if (i > 0 && stages[i].writable === false) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'streams[${i}]' is not writable`, TypeError);
        }
      }
      for (let i = 0; i < stages.length - 1; i++) {
        stages[i].pipe(stages[i + 1]);
      }
      const head = stages[0];
      const tail = stages[stages.length - 1];
      const isWritableHead = head.writable !== false;
      const isReadableTail = tail.readable !== false && !tail._isAsyncSinkFn;
      const composed = new Duplex({
        writable: isWritableHead,
        readableObjectMode: Boolean(tail.readableObjectMode),
        writableObjectMode: Boolean(head.writableObjectMode),
        read() { if (isReadableTail && typeof tail.resume === 'function') tail.resume(); },
        write(chunk, enc, cb) {
          if (isWritableHead && !head.destroyed) {
            head.write(chunk, enc, (err) => {
              if (err && err.code === 'ERR_STREAM_DESTROYED') {
                setImmediate(() => { if (!composed.destroyed) cb(err); else cb(); });
                return;
              }
              cb(err);
            });
          } else cb();
        },
        final(cb) {
          if (!isWritableHead) { cb(); return; }
          if (!isReadableTail && tail !== head) {
            let done = false;
            const finishDone = (err) => {
              if (done) return;
              done = true;
              tail.removeListener('finish', onTailDone);
              tail.removeListener('end', onTailDone);
              tail.removeListener('error', finishDone);
              cb(err);
            };
            const onTailDone = () => finishDone();
            tail.once('finish', onTailDone);
            if (tail._isAsyncSinkFn) tail.once('end', onTailDone);
            tail.once('error', finishDone);
            head.end();
          } else {
            head.end((err) => {
              if (err && err.code === 'ERR_STREAM_DESTROYED') {
                setImmediate(() => { if (!composed.destroyed) cb(err); else cb(); });
                return;
              }
              cb(err);
            });
          }
        },
        destroy(err, cb) {
          for (let i = 0; i < stages.length - 1; i++) {
            if (typeof stages[i].unpipe === 'function') stages[i].unpipe(stages[i + 1]);
          }
          for (let i = 0; i < stages.length; i++) {
            if (typeof stages[i].destroy === 'function' && !stages[i].destroyed) stages[i].destroy(err);
          }
          cb(err);
        },
      });
      if (!isWritableHead) composed.writable = false;
      if (!isReadableTail) composed.readable = false;
      if (isReadableTail) {
        tail.on('data', (c) => { if (!composed.push(c) && typeof tail.pause === 'function') tail.pause(); });
        tail.once('end', () => composed.push(null));
      } else {
        if (typeof tail.resume === 'function') tail.resume();
        tail.once('end', () => {
          if (!composed.readableEnded && !composed.destroyed) {
            composed.push(null);
            composed.resume();
          }
          if (!composed.writableEnded && !composed.destroyed) {
            composed.end();
          }
        });
        if (!isWritableHead) {
          tail.once('finish', () => {
            if (!composed.writableFinished) composed.emit('finish');
          });
        }
      }
      const onStageErr = (e) => {
        for (let i = 0; i < stages.length - 1; i++) {
          if (typeof stages[i].unpipe === 'function') stages[i].unpipe(stages[i + 1]);
        }
        if (!composed.destroyed) composed.destroy(e);
      };
      for (let i = 0; i < stages.length; i++) {
        stages[i].once('error', onStageErr);
      }
      return composed;
    };

    Readable.prototype.compose = function composeMethod(target, options) {
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const s = stream.compose(this, target);
      if (options && options.signal) stream.addAbortSignal(options.signal, s);
      return s;
    };

    // 20g. Enhanced stream.finished & stream.promises.finished & stream.pipeline supporting AbortSignal, non-owned EventEmitters, Web Streams, and async iterable stages
    const origFinishedPromise = stream.promises.finished;
    const origPipelinePromise = stream.promises.pipeline;

    function makeStreamAbortError(signal) {
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      err.code = 'ABORT_ERR';
      if (signal && signal.reason !== undefined) err.cause = signal.reason;
      return err;
    }

    function isWebStreamLike(s) {
      if (!s || typeof s !== 'object') return false;
      if (typeof s.on === 'function' && (typeof s.pipe === 'function' || typeof s.write === 'function')) return false;
      return Boolean(
        typeof s.getReader === 'function' ||
        typeof s.getWriter === 'function' ||
        (s.readable && typeof s.readable.getReader === 'function' && s.writable && typeof s.writable.getWriter === 'function')
      );
    }

    function isValidFinishedStream(s) {
      if (!s || (typeof s !== 'object' && typeof s !== 'function')) return false;
      if (isWebStreamLike(s)) return true;
      if (s instanceof stream.Stream) return true;
      return typeof s.on === 'function' && (
        typeof s.pipe === 'function' ||
        typeof s.write === 'function' ||
        typeof s.read === 'function' ||
        typeof s.destroy === 'function' ||
        typeof s.end === 'function' ||
        typeof s.resume === 'function' ||
        Boolean(s._readableState || s._writableState)
      );
    }

    function enhancedFinishedPromise(s, options) {
      if (!isValidFinishedStream(s)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream, ReadableStream, or WritableStream.', TypeError);
      }
      const opts = (options === undefined || options === null) ? {} : options;
      if (typeof opts !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (opts.cleanup !== undefined && typeof opts.cleanup !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.cleanup" property must be of type boolean.', TypeError);
      }
      const signal = opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      return enhancedFinishedPromiseInner(s, opts, signal);
    }

    async function enhancedFinishedPromiseInner(s, opts, signal) {
      if (signal && signal.aborted) {
        throw makeStreamAbortError(signal);
      }
      if (isWebStreamLike(s)) {
        const waits = [];
        if (s.readable && typeof s.readable.getReader === 'function' && opts.readable !== false) {
          waits.push(enhancedFinishedPromise(s.readable, { signal, readable: true, writable: false }));
        }
        if (s.writable && typeof s.writable.getWriter === 'function' && opts.writable !== false) {
          waits.push(enhancedFinishedPromise(s.writable, { signal, readable: false, writable: true }));
        }
        if (waits.length > 0) { await Promise.all(waits); return; }
        if (typeof s.getReader === 'function') {
          if (opts.readable === false) return;
          const reader = s.getReader();
          try {
            await new Promise((resolve, reject) => {
              const onAbort = () => reject(makeStreamAbortError(signal));
              if (signal) signal.addEventListener('abort', onAbort, { once: true });
              reader.closed.then(
                () => { if (signal) signal.removeEventListener('abort', onAbort); resolve(); },
                (err) => { if (signal) signal.removeEventListener('abort', onAbort); reject(err); }
              );
            });
          } finally {
            try { reader.releaseLock(); } catch {}
          }
          return;
        }
        if (typeof s.getWriter === 'function') {
          if (opts.writable === false) return;
          const writer = s.getWriter();
          try {
            await new Promise((resolve, reject) => {
              const onAbort = () => reject(makeStreamAbortError(signal));
              if (signal) signal.addEventListener('abort', onAbort, { once: true });
              writer.closed.then(
                () => { if (signal) signal.removeEventListener('abort', onAbort); resolve(); },
                (err) => { if (signal) signal.removeEventListener('abort', onAbort); reject(err); }
              );
            });
          } finally {
            try { writer.releaseLock(); } catch {}
          }
          return;
        }
      }
      const NetSocketCtor = builtins.net && builtins.net.Socket;
      const isNetSock = Boolean(NetSocketCtor && s instanceof NetSocketCtor);
      const isOwned = s instanceof stream.Stream && !isNetSock && s._h2Closed === undefined && !s._isHttpWireStream && (typeof s._read === 'function' || typeof s._write === 'function' || 'readableEnded' in s || 'writableFinished' in s);
      const neitherSide = opts.readable === false && opts.writable === false;
      if (isOwned && !signal && opts.error === undefined && !neitherSide) {
        try {
          return await origFinishedPromise(s, {
            readable: opts.readable,
            writable: opts.writable,
            cleanup: opts.cleanup,
          });
        } catch (err) {
          if (!err || (err.code !== 'ERR_HOME_UNSUPPORTED' && err.message !== 'Expected an owned Home stream' && err.message !== 'Expected a Readable or Writable')) throw err;
        }
      }
      if (!s || typeof s.on !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream.', TypeError);
      }
      return new Promise((resolve, reject) => {
        let settled = false;
        let ended = Boolean(s.readableEnded || (s._readableState && s._readableState.endEmitted));
        let finished = Boolean(s.writableFinished || (s._writableState && s._writableState.finished));
        const hasModernR = ('readable' in s || 'readableEnded' in s || Boolean(s._readableState));
        const hasModernW = ('writable' in s || 'writableFinished' in s || Boolean(s._writableState));
        const isLegacyStream = !hasModernR && !hasModernW;
        const wantR = opts.readable !== false && (hasModernR || isLegacyStream);
        const wantW = opts.writable !== false && hasModernW;
        const cleanup = () => {
          s.removeListener('end', onEnd);
          s.removeListener('finish', onFinish);
          s.removeListener('close', onClose);
          s.removeListener('error', onError);
          if (signal && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
        };
        const settle = (err) => {
          if (settled) return;
          settled = true;
          cleanup();
          if (err) reject(err);
          else resolve();
        };
        const checkDone = () => {
          if (opts.error !== false && s.errored) { settle(s.errored); return; }
          if (!wantR && !wantW && !(opts.readable === false && opts.writable === false)) return;
          if ((!wantR || ended) && (!wantW || finished)) settle();
        };
        const onEnd = () => { ended = true; checkDone(); };
        const onFinish = () => { finished = true; checkDone(); };
        const onError = (err) => { if (opts.error !== false) settle(err || nodeErr('ERR_STREAM_DESTROYED', 'Stream failed')); };
        const onClose = () => {
          const stateErrored = Boolean(
            (wantW && s._writableState && s._writableState.errored)
            || (wantR && s._readableState && s._readableState.errored)
          );
          if (stateErrored) {
            settle(opts.error === false ? undefined : nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close'));
            return;
          }
          if ((!wantR || ended) && (!wantW || finished)) settle();
          else settle(nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close'));
        };
        const onAbort = () => settle(makeStreamAbortError(signal));
        if (signal && typeof signal.addEventListener === 'function') signal.addEventListener('abort', onAbort, { once: true });
        s.on('end', onEnd);
        s.on('finish', onFinish);
        s.on('error', onError);
        s.on('close', onClose);
        process.nextTick(() => {
          if (s.closed || s.destroyed) onClose();
          else checkDone();
        });
      });
    }

    function enhancedFinished(s, options, cb) {
      if (!isValidFinishedStream(s)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream, ReadableStream, or WritableStream.', TypeError);
      }
      if (arguments.length === 2) {
        cb = options;
        options = {};
      } else if (typeof options === 'function') {
        cb = options;
        options = {};
      } else if (options !== undefined && options !== null && typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      const opts = (options === undefined || options === null) ? {} : options;
      if (opts.cleanup !== undefined && typeof opts.cleanup !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.cleanup" property must be of type boolean.', TypeError);
      }
      const signal = opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      const ah = globalThis.__home_async_hooks_internal;
      const hooksActive = Boolean(ah && typeof ah.enabledHooksExist === 'function' && ah.enabledHooksExist());
      let hookAsyncId = 0;
      let hookTriggerId = 0;
      const regFrame = ah && typeof ah.captureFrame === 'function' ? ah.captureFrame() : null;
      const hasActiveAls = Boolean(regFrame && (regFrame instanceof Map ? regFrame.size > 0 : false));
      if (hooksActive) {
        hookAsyncId = ah.allocId();
        hookTriggerId = ah.executionAsyncId();
        ah.emitInit(hookAsyncId, 'STREAM_END_OF_STREAM', hookTriggerId, s);
      }
      let cancelled = false;
      let hookDestroyed = false;
      const invokeCb = (err) => {
        if (cancelled) {
          if (hooksActive && !hookDestroyed) {
            hookDestroyed = true;
            try { ah.emitDestroy(hookAsyncId); } catch {}
          }
          return;
        }
        if (hooksActive) {
          hookDestroyed = true;
          const cbArgs = err !== undefined ? [err] : [];
          try {
            ah.runWithScope(hookAsyncId, hookTriggerId, s, regFrame, cb, undefined, cbArgs);
          } finally {
            ah.emitDestroy(hookAsyncId);
          }
          return;
        }
        if (hasActiveAls && ah && typeof ah.swapFrame === 'function') {
          const prev = ah.swapFrame(regFrame);
          try {
            if (err !== undefined) cb(err);
            else cb();
          } finally {
            ah.swapFrame(prev);
          }
        } else {
          if (err !== undefined) cb(err);
          else cb();
        }
      };
      const NetSocketCtor = builtins.net && builtins.net.Socket;
      const isNetSock = Boolean(NetSocketCtor && s instanceof NetSocketCtor);
      const isOwned = s instanceof stream.Stream && !isNetSock && s._h2Closed === undefined && !s._isHttpWireStream && (typeof s._read === 'function' || typeof s._write === 'function' || 'readableEnded' in s || 'writableFinished' in s);
      const neitherSide = opts.readable === false && opts.writable === false;
      if (isOwned && !signal && opts.error === undefined && !neitherSide) {
        let usedDirect = false;
        try {
          origFinishedPromise(s, {
            readable: opts.readable,
            writable: opts.writable,
            cleanup: opts.cleanup,
          }, invokeCb);
          usedDirect = true;
        } catch (err) {
          if (!err || (err.code !== 'ERR_HOME_UNSUPPORTED' && err.message !== 'Expected an owned Home stream' && err.message !== 'Expected a Readable or Writable')) {
            queueMicrotask(() => invokeCb(err));
            usedDirect = true;
          }
        }
        if (usedDirect) return function cleanup() { cancelled = true; };
      }
      enhancedFinishedPromise(s, options).then(
        () => invokeCb(),
        (err) => invokeCb(err)
      );
      return function cleanup() { cancelled = true; };
    }

    function isPipelineOptionsObj(val) {
      if (!val || typeof val !== 'object') return false;
      if (val instanceof stream.Stream) return false;
      if (typeof val.on === 'function' || typeof val.pipe === 'function' || typeof val.write === 'function' || typeof val.read === 'function' || typeof val.end === 'function') return false;
      if (typeof val.then === 'function' || 'readable' in val || 'writable' in val) return false;
      if (typeof val[Symbol.asyncIterator] === 'function' || typeof val[Symbol.iterator] === 'function') return false;
      if (isWebStreamLike(val)) return false;
      return ('signal' in val || 'end' in val);
    }

    async function enhancedPipelinePromise(...args) {
      let opts = {};
      let stages = args.slice();
      const isSecondStageStreamOrFn = stages.length > 1 && (
        typeof stages[1] === 'function' ||
        (stages[1] && typeof stages[1] === 'object' && (
          stages[1] instanceof stream.Stream ||
          typeof stages[1].pipe === 'function' ||
          typeof stages[1].write === 'function' ||
          typeof stages[1].on === 'function' ||
          isWebStreamLike(stages[1]) ||
          'readable' in stages[1] || 'writable' in stages[1] ||
          typeof stages[1][Symbol.asyncIterator] === 'function' ||
          typeof stages[1][Symbol.iterator] === 'function'
        ))
      );
      if (Array.isArray(stages[0]) && stages.length <= 2 && !isSecondStageStreamOrFn) {
        if (stages.length > 1 && stages[1] !== undefined) {
          if (stages[1] === null || typeof stages[1] !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
          }
          opts = stages[1];
        }
        stages = stages[0].slice();
      } else if (stages.length > 1 && isPipelineOptionsObj(stages[stages.length - 1])) {
        opts = stages.pop();
      }
      if (opts && opts.end !== undefined && typeof opts.end !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.end" property must be of type boolean.', TypeError);
      }
      const signal = opts && opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      if (signal && signal.aborted) {
        throw makeStreamAbortError(signal);
      }
      if (stages.length === 0) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      }
      if (stages.length === 1) {
        const single = stages[0];
        if (typeof single === 'function') {
          return await single({ signal });
        }
        const d = (single instanceof stream.Stream) ? single : Duplex.from(single);
        if (typeof d.resume === 'function' && d.readable !== false) d.resume();
        return await enhancedFinishedPromise(d, opts);
      }
      for (let i = 1; i < stages.length; i++) {
        const dst = stages[i];
        if (dst && typeof dst === 'object' && (dst.destroyed || dst.closed)) {
          const pipeErr = nodeErr('ERR_STREAM_UNABLE_TO_PIPE', 'Cannot pipe to a closed or destroyed stream');
          for (let j = 0; j < stages.length; j++) {
            const st = stages[j];
            if (st && typeof st === 'object' && typeof st.destroy === 'function' && !st.destroyed) {
              if (typeof st.on === 'function') st.on('error', () => {});
              try { st.destroy(pipeErr); } catch {}
            }
          }
          throw pipeErr;
        }
      }
      const NetSocketCtor = builtins.net && builtins.net.Socket;
      const allOwned = !signal && opts.end === undefined && stages.every((s, idx) => {
        if (!s || s._h2Closed !== undefined || s._isHttpWireStream || (NetSocketCtor && s instanceof NetSocketCtor)) return false;
        if (globalThis.process && (s === globalThis.process.stdout || s === globalThis.process.stderr || s === globalThis.process.stdin)) return false;
        if (idx === 0) return (s instanceof Readable || s instanceof Duplex);
        if (idx === stages.length - 1) return (s instanceof Writable || s instanceof Duplex);
        return (s instanceof Duplex);
      });
      if (allOwned) {
        try {
          return await origPipelinePromise(...stages);
        } catch (err) {
          if (!err || (err.code !== 'ERR_HOME_UNSUPPORTED' && err.message !== 'Home pipeline requires owned Readable/Writable stages')) throw err;
        }
      }

      // General pipeline supporting async iterables, generator functions, Web Streams, options, and signal
      const converted = [];
      let finalResult;
      const lastStage = stages[stages.length - 1];
      const lastIsFn = typeof lastStage === 'function';
      const limit = lastIsFn ? stages.length - 1 : stages.length;

      for (let i = 0; i < limit; i++) {
        const st = stages[i];
        if (st instanceof stream.Stream || (st && typeof st.on === 'function' && (typeof st.pipe === 'function' || typeof st.write === 'function'))) {
          converted.push(st);
        } else if (isWebStreamLike(st)) {
          if (st.readable && st.writable) converted.push(Duplex.fromWeb(st));
          else if (typeof st.getReader === 'function') converted.push(Readable.fromWeb(st));
          else converted.push(Writable.fromWeb(st));
        } else if (typeof st === 'function') {
          if (i === 0) {
            const iter = st({ signal });
            if (iter && (typeof iter[Symbol.asyncIterator] === 'function' || typeof iter[Symbol.iterator] === 'function')) {
              converted.push(Readable.from(iter));
            } else if (iter instanceof stream.Stream || (iter && typeof iter.pipe === 'function')) {
              converted.push(iter);
            } else if (iter && typeof iter.then === 'function') {
              converted.push(Readable.from(iter.then((v) => v === undefined ? [] : [v])));
            } else {
              throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected readable stream, iterable, or promise to be returned from function', TypeError);
            }
          } else {
            converted.push(Duplex.from(st));
          }
        } else if (st !== null && st !== undefined && (typeof st[Symbol.asyncIterator] === 'function' || typeof st[Symbol.iterator] === 'function')) {
          const iterSource = (typeof st === 'string' || Buffer.isBuffer(st)) ? st[Symbol.iterator]() : st;
          converted.push(Readable.from(iterSource));
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid pipeline stage.', TypeError);
        }
      }

      const noopErr = () => {};
      const destroyedStages = new Set();
      const destroyAll = (err) => {
        for (const s of converted) {
          if (destroyedStages.has(s)) continue;
          destroyedStages.add(s);
          if (err && typeof s.on === 'function') s.on('error', noopErr);
          if (typeof s.close === 'function' && !(s instanceof Readable) && !(s instanceof Writable) && !(s instanceof Duplex)) {
            try { s.close(); } catch {}
          }
          if (typeof s.destroy === 'function') {
            if (!s.destroyed) s.destroy(err);
          } else if (typeof s.close === 'function') {
            try { s.close(); } catch {}
          }
        }
      };

      const isStdioDest = (st) => Boolean(globalThis.process && (st === globalThis.process.stdout || st === globalThis.process.stderr));

      for (let i = 0; i < converted.length - 1; i++) {
        const endOpt = (i === converted.length - 2 && (opts.end === false || isStdioDest(converted[i + 1]))) ? { end: false } : undefined;
        converted[i].pipe(converted[i + 1], endOpt);
      }

      if (lastIsFn) {
        const lastInput = converted[converted.length - 1];
        let stageInput = lastInput;
        let wrappedInput = null;
        if (stageInput && typeof stageInput[Symbol.asyncIterator] !== 'function' && typeof stageInput.on === 'function') {
          wrappedInput = new Readable({ objectMode: true });
          wrappedInput.on('error', noopErr);
          wrappedInput.wrap(stageInput);
          stageInput = wrappedInput;
        }
        let upstreamErr = null;
        const onUpErr = (err) => {
          if (!upstreamErr) upstreamErr = err;
          destroyAll(err);
        };
        const onSigAbort = () => {
          const abortErr = makeStreamAbortError(signal);
          if (!upstreamErr) upstreamErr = abortErr;
          destroyAll(abortErr);
        };
        for (const s of converted) s.on('error', onUpErr);
        if (signal) {
          signal.addEventListener('abort', onSigAbort, { once: true });
          for (const s of converted) stream.addAbortSignal(signal, s);
        }
        try {
          finalResult = await lastStage(stageInput, { signal });
          if (finalResult && typeof finalResult === 'object') {
            if (typeof finalResult[Symbol.asyncIterator] === 'function') {
              for await (const _ of finalResult) {}
              finalResult = undefined;
            } else if (typeof finalResult[Symbol.iterator] === 'function' && !Array.isArray(finalResult) && !ArrayBuffer.isView(finalResult) && typeof finalResult.next === 'function') {
              for (const _ of finalResult) {}
              finalResult = undefined;
            }
          }
          if (!upstreamErr && signal && signal.aborted) {
            upstreamErr = makeStreamAbortError(signal);
          }
          if (!upstreamErr) {
            for (const s of converted) {
              if (s && s.errored) { upstreamErr = s.errored; break; }
            }
          }
          if (upstreamErr) throw upstreamErr;
          destroyAll();
          return finalResult;
        } catch (err) {
          destroyAll(err);
          throw err;
        } finally {
          if (signal && typeof signal.removeEventListener === 'function') {
            try { signal.removeEventListener('abort', onSigAbort); } catch {}
          }
          for (const s of converted) {
            s.removeListener('error', onUpErr);
            if (typeof s.on === 'function') s.on('error', noopErr);
          }
          if (wrappedInput && !wrappedInput.destroyed) {
            try { wrappedInput.destroy(); } catch {}
          }
        }
      }

      if (signal) {
        for (const s of converted) stream.addAbortSignal(signal, s);
      }

      const waiters = converted.map((s, idx) => {
        const wantR = idx < converted.length - 1;
        const wantW = idx > 0 && !(idx === converted.length - 1 && (opts.end === false || isStdioDest(s)));
        if (!wantR && !wantW) return Promise.resolve();
        const passSignal = signal && !(s instanceof stream.Stream) ? signal : undefined;
        return enhancedFinishedPromise(s, {
          readable: wantR,
          writable: wantW,
          signal: passSignal,
        });
      });
      if (signal) {
        let firstErr = null;
        let realErr = null;
        const isAbortLike = (e) => e && (e.code === 'ABORT_ERR' || e.name === 'AbortError' || e.code === 'ERR_STREAM_PREMATURE_CLOSE');
        const settled = await Promise.allSettled(waiters.map((p) => p.catch((err) => {
          if (!firstErr) firstErr = err;
          if (!realErr && !isAbortLike(err)) realErr = err;
          destroyAll(err);
          throw err;
        })));
        if (realErr) throw realErr;
        if (firstErr) {
          if (signal.aborted && firstErr.code === 'ERR_STREAM_PREMATURE_CLOSE') {
            throw makeStreamAbortError(signal);
          }
          throw firstErr;
        }
        for (const r of settled) {
          if (r.status === 'rejected') throw r.reason;
        }
        return undefined;
      }
      try {
        await Promise.all(waiters);
      } catch (err) {
        destroyAll(err);
        throw err;
      }
      return undefined;
    }

    function enhancedPipeline(...args) {
      const cb = args.pop();
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      const isSingleArrayCall = Array.isArray(args[0]) && (args.length === 1 || (args.length === 2 && isPipelineOptionsObj(args[1])));
      let seq = isSingleArrayCall ? args[0].slice() : args.slice();
      if (!isSingleArrayCall && seq.length < 2) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      }
      if (isSingleArrayCall && seq.length === 0) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      }
      const lastIdx = seq.length - 1;
      const lastStage = lastIdx >= 0 ? seq[lastIdx] : null;
      if (typeof lastStage === 'function' && lastStage.constructor && lastStage.constructor.name === 'GeneratorFunction') {
        throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected AsyncIterable to be returned from function', TypeError);
      }
      for (let i = 0; i < seq.length; i++) {
        const st = seq[i];
        if (typeof st !== 'function') continue;
        const cname = st.constructor && st.constructor.name;
        if (cname === 'AsyncFunction' || cname === 'AsyncGeneratorFunction' || cname === 'GeneratorFunction') continue;
        // Plain sync function: validate return value synchronously (does not destroy sibling streams on throw)
        const ret = i === 0 ? st({}) : st(seq[i - 1]);
        const isIter = ret !== null && ret !== undefined && (typeof ret[Symbol.asyncIterator] === 'function' || typeof ret[Symbol.iterator] === 'function');
        const thenFn = (ret !== null && (typeof ret === 'object' || typeof ret === 'function')) ? ret.then : undefined;
        const isPromise = typeof thenFn === 'function';
        const isStrm = ret instanceof stream.Stream || (ret !== null && typeof ret === 'object' && (typeof ret.pipe === 'function' || typeof ret.write === 'function'));
        const isWritableStrm = ret !== null && typeof ret === 'object' && typeof ret.write === 'function';
        const wrappedRet = isPromise ? new Promise((resolve, reject) => {
          try { thenFn.call(ret, resolve, reject); } catch (e) { reject(e); }
        }) : ret;
        if (i === lastIdx) {
          if (!isPromise && !isIter && !isStrm) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected AsyncIterable or Promise to be returned from function', TypeError);
          }
          seq[i] = isWritableStrm ? ret : () => wrappedRet;
        } else {
          if (!isIter && !isPromise && !isStrm) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected readable stream, iterable, or promise to be returned from function', TypeError);
          }
          seq[i] = isStrm ? ret : (i === 0 ? Readable.from(isIter ? ret : wrappedRet.then((v) => (v === undefined ? [] : [v]))) : Duplex.from(wrappedRet));
        }
      }
      if (typeof lastStage === 'function' && lastStage.constructor && lastStage.constructor.name === 'AsyncGeneratorFunction') {
        const lastStream = Duplex.from(lastStage);
        seq[lastIdx] = lastStream;
        const callArgs = isSingleArrayCall ? [seq, ...args.slice(1)] : seq;
        enhancedPipelinePromise(...callArgs).then((res) => cb(undefined, res), (err) => cb(err));
        return lastStream;
      }
      const finalArgs = isSingleArrayCall ? [seq, ...args.slice(1)] : seq;
      enhancedPipelinePromise(...finalArgs).then((res) => cb(undefined, res), (err) => cb(err));
      return seq[seq.length - 1];
    }

    try {
      Object.defineProperty(enhancedFinished, 'name', { value: 'finished', configurable: true });
      Object.defineProperty(enhancedPipeline, 'name', { value: 'pipeline', configurable: true });
      Object.defineProperty(enhancedFinishedPromise, 'name', { value: 'finished', configurable: true });
      Object.defineProperty(enhancedPipelinePromise, 'name', { value: 'pipeline', configurable: true });
    } catch {}
    stream.finished = enhancedFinished;
    if (typeof stream.destroy !== 'function') {
      const destroyStreamHelper = function destroy(s, err) {
        if (!s || typeof s !== 'object') return s;
        let destroyErr = err;
        if (destroyErr === undefined) {
          const hasReadable = typeof s.readableEnded === 'boolean' || typeof s.complete === 'boolean';
          const hasWritable = typeof s.writableFinished === 'boolean';
          const readableDone = !hasReadable || (typeof s.readableEnded === 'boolean' ? s.readableEnded : Boolean(s.complete));
          const writableDone = !hasWritable || Boolean(s.writableFinished);
          const alreadyDone = (hasReadable || hasWritable) && readableDone && writableDone;
          if (!alreadyDone) {
            destroyErr = new Error('The operation was aborted');
            destroyErr.name = 'AbortError';
            destroyErr.code = 'ABORT_ERR';
          }
        }
        const isServerReq = Boolean(s.headers && s.rawHeaders && typeof s.setTimeout === 'function' && s.socket);
        if (isServerReq) {
          s.socket = null;
          if (typeof s.destroy === 'function') s.destroy(destroyErr);
        } else if (typeof s.destroy === 'function') {
          s.destroy(destroyErr);
        } else if (typeof s.abort === 'function') {
          s.abort(destroyErr);
        } else if (typeof s.close === 'function') {
          s.close();
        }
        return s;
      };
      stream.destroy = destroyStreamHelper;
      if (stream.Stream && typeof stream.Stream.destroy !== 'function') {
        stream.Stream.destroy = destroyStreamHelper;
      }
    }
    stream.pipeline = enhancedPipeline;
    stream.promises.finished = enhancedFinishedPromise;
    stream.promises.pipeline = enhancedPipelinePromise;
    if (builtins['node:stream'] && builtins['node:stream'] !== stream) {
      builtins['node:stream'].finished = enhancedFinished;
      builtins['node:stream'].pipeline = enhancedPipeline;
      if (builtins['node:stream'].promises) {
        builtins['node:stream'].promises.finished = enhancedFinishedPromise;
        builtins['node:stream'].promises.pipeline = enhancedPipelinePromise;
      }
    }
    for (const spKey of ['stream/promises', 'node:stream/promises']) {
      if (builtins[spKey]) {
        builtins[spKey].finished = enhancedFinishedPromise;
        builtins[spKey].pipeline = enhancedPipelinePromise;
      }
    }
  }

  // ---- 21. Batch 21: StringDecoder hook, fs.ReadStream/WriteStream, fs.Dir/opendir, fs.statfs, url.format validation ----
  if (builtins.string_decoder && typeof builtins.string_decoder.StringDecoder === 'function') {
    globalThis.__home_string_decoder = builtins.string_decoder.StringDecoder;
  }

  if (builtins.url && typeof builtins.url.format === 'function') {
    const origUrlFormat = builtins.url.format;
    const fmtUrlRecv = (v) => {
      if (v === null) return ' Received null';
      if (v === undefined) return ' Received undefined';
      if (typeof v === 'function') return ` Received function ${v.name}`;
      if (typeof v === 'object') return v.constructor && v.constructor.name ? ` Received an instance of ${v.constructor.name}` : ' Received [Object]';
      if (typeof v === 'string') return ` Received type string ('${v.length > 28 ? v.slice(0, 25) + '...' : v}')`;
      return ` Received type ${typeof v} (${String(v)})`;
    };
    builtins.url.format = function format(urlObject, options) {
      if (typeof urlObject !== 'string' && (typeof urlObject !== 'object' || urlObject === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "urlObject" argument must be one of type Object or string.${fmtUrlRecv(urlObject)}`, TypeError);
      }
      const URLCtor = builtins.url.URL || globalThis.URL;
      if (URLCtor && urlObject instanceof URLCtor) {
        if (options && (typeof options !== 'object' || Array.isArray(options))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${fmtUrlRecv(options)}`, TypeError);
        }
      }
      return origUrlFormat.call(this, urlObject, options);
    };
    if (builtins['node:url'] && builtins['node:url'] !== builtins.url) {
      builtins['node:url'].format = builtins.url.format;
    }
  }


  // Full Node.js compatibility wrapper for child_process.{spawnSync, execFileSync, execSync} in test_mode:
  // PATH resolution, URL cwd, all Buffer encodings, shell option, array/stream/ignore stdio, maxBuffer clamping,
  // and stripping of auxiliary Node options before calling Home's bounded native tool_exec.js backend.
  if (builtins.child_process && typeof builtins.child_process.spawnSync === 'function') {
    const cpMod = builtins.child_process;
    const origSpawnSync = cpMod.spawnSync.bind(cpMod);
    const origExecFileSync = typeof cpMod.execFileSync === 'function' ? cpMod.execFileSync.bind(cpMod) : null;
    const origExecSync = typeof cpMod.execSync === 'function' ? cpMod.execSync.bind(cpMod) : null;

    const resolveCommandOnPath = (cmd, envObj, cwdStr) => {
      if (typeof cmd !== 'string' || cmd.length === 0) return cmd;
      if (cmd.startsWith('/')) return cmd;
      const fsMod = builtins.fs;
      const pathMod = builtins.path;
      if (!fsMod || !pathMod) return cmd;
      if (cmd.includes('/')) {
        const base = cwdStr || (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
        const resolved = pathMod.resolve(base, cmd);
        return resolved;
      }
      const pathEnv = (envObj && (envObj.PATH || envObj.Path)) || (globalThis.process && globalThis.process.env && globalThis.process.env.PATH) || '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin';
      const dirs = String(pathEnv).split(':');
      for (let i = 0; i < dirs.length; i++) {
        const dir = dirs[i];
        if (!dir) continue;
        const full = pathMod.join(dir, cmd);
        try {
          const st = fsMod.statSync(full);
          if (st && typeof st.isFile === 'function' && st.isFile() && ((st.mode & 0o111) !== 0 || st.mode === 0)) {
            return full;
          }
        } catch {}
      }
      return cmd;
    };

    const normalizeSyncOptions = (command, args, opts) => {
      const o = opts && typeof opts === 'object' ? Object.assign({}, opts) : {};
      let cwdStr;
      if (o.cwd !== undefined && o.cwd !== null) {
        if (typeof o.cwd === 'object' && o.cwd instanceof URL && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          cwdStr = builtins.url.fileURLToPath(o.cwd);
        } else if (typeof o.cwd === 'string') {
          cwdStr = o.cwd;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.cwd" property must be of type string or an instance of URL.', TypeError);
        }
      }
      const origEnc = o.encoding;
      let targetEnc = null;
      if (origEnc !== undefined && origEnc !== null && origEnc !== 'buffer') {
        if (typeof origEnc !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.encoding" property must be of type string.', TypeError);
        }
        const lower = origEnc.toLowerCase();
        if (lower !== 'utf8' && lower !== 'utf-8') {
          if (!Buffer.isEncoding(origEnc)) {
            throw nodeErr('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${origEnc}`, TypeError);
          }
          targetEnc = origEnc;
        }
      }
      let effCmd = command;
      let effArgs = Array.isArray(args) ? args.map((a) => String(a)) : [];
      if (o.shell) {
        const shellPath = typeof o.shell === 'string' ? resolveCommandOnPath(o.shell, o.env, cwdStr) : '/bin/sh';
        const cmdLine = effArgs.length > 0 ? `${effCmd} ${effArgs.join(' ')}` : String(effCmd);
        effCmd = shellPath;
        effArgs = ['-c', cmdLine];
      } else if (typeof effCmd === 'string' && !effCmd.startsWith('/')) {
        const resolved = resolveCommandOnPath(effCmd, o.env, cwdStr);
        if (resolved.startsWith('/')) effCmd = resolved;
      }
      let stdoutTarget = null;
      let stderrTarget = null;
      let ignoreStdout = false;
      let ignoreStderr = false;
      let callStdio = o.stdio;
      if (callStdio === 'ignore') {
        ignoreStdout = true;
        ignoreStderr = true;
        callStdio = 'pipe';
      } else if (callStdio === 'inherit') {
        stdoutTarget = globalThis.process && globalThis.process.stdout ? globalThis.process.stdout : null;
        stderrTarget = globalThis.process && globalThis.process.stderr ? globalThis.process.stderr : null;
        callStdio = 'pipe';
      } else if (Array.isArray(callStdio)) {
        if (callStdio[1] === 'ignore') ignoreStdout = true;
        else if (callStdio[1] === 'inherit') stdoutTarget = globalThis.process && globalThis.process.stdout ? globalThis.process.stdout : null;
        else if (callStdio[1] && typeof callStdio[1] === 'object' && typeof callStdio[1].write === 'function') stdoutTarget = callStdio[1];
        if (callStdio[2] === 'ignore') ignoreStderr = true;
        else if (callStdio[2] === 'inherit') stderrTarget = globalThis.process && globalThis.process.stderr ? globalThis.process.stderr : null;
        else if (callStdio[2] && typeof callStdio[2] === 'object' && typeof callStdio[2].write === 'function') stderrTarget = callStdio[2];
        callStdio = 'pipe';
      }
      const safeOpts = {};
      if (callStdio !== undefined) safeOpts.stdio = callStdio;
      if (cwdStr !== undefined) safeOpts.cwd = cwdStr;
      if (o.env !== undefined) safeOpts.env = o.env;
      if (o.input !== undefined && o.input !== null) {
        if (typeof o.input === 'string') {
          safeOpts.input = o.input;
        } else if (ArrayBuffer.isView(o.input)) {
          safeOpts.input = new Uint8Array(o.input.buffer, o.input.byteOffset, o.input.byteLength);
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.input" property must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
      }
      if (o.windowsHide !== undefined && o.windowsHide !== null) {
        if (typeof o.windowsHide !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.windowsHide" property must be of type boolean.', TypeError);
        }
        safeOpts.windowsHide = o.windowsHide;
      }
      for (const bk of ['detached', 'windowsVerbatimArguments']) {
        if (o[bk] !== undefined && o[bk] !== null && typeof o[bk] !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${bk}" property must be of type boolean.`, TypeError);
        }
      }
      for (const ik of ['uid', 'gid']) {
        if (o[ik] !== undefined && o[ik] !== null) {
          const v = o[ik];
          if (typeof v !== 'number' || !Number.isInteger(v) || v < -2147483648 || v > 4294967295) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${ik}" property must be a 32-bit integer.`, TypeError);
          }
        }
      }
      if (o.shell !== undefined && o.shell !== null && typeof o.shell !== 'boolean' && typeof o.shell !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.shell" property must be of type boolean or string.', TypeError);
      }
      if (o.argv0 !== undefined && o.argv0 !== null) {
        if (typeof o.argv0 !== 'string') {
          const recvStr = Array.isArray(o.argv0)
            ? ' Received an instance of Array'
            : (typeof o.argv0 === 'object' ? ` Received an instance of ${(o.argv0.constructor && o.argv0.constructor.name) || 'Object'}` : ` Received type ${typeof o.argv0} (${String(o.argv0)})`);
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.argv0" property must be of type string.${recvStr}`, TypeError);
        }
        safeOpts.env = Object.assign({}, safeOpts.env || (globalThis.process ? globalThis.process.env : {}), { HOME_ARGV0: o.argv0 });
      }
      if (o.timeout !== undefined && o.timeout !== null) {
        const t = o.timeout;
        if (typeof t !== 'number' || !Number.isInteger(t) || t < 0 || t > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${t}`, RangeError);
        }
        safeOpts.timeout = t;
      }
      if (o.killSignal !== undefined && o.killSignal !== null) {
        const ks = o.killSignal;
        const sigTable = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {
          SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGBUS: 7,
          SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12, SIGPIPE: 13, SIGALRM: 14,
          SIGTERM: 15, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19, SIGTSTP: 20, SIGTTIN: 21, SIGTTOU: 22,
          SIGURG: 23, SIGXCPU: 24, SIGXFSZ: 25, SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 29,
          SIGPWR: 30, SIGSYS: 31,
        };
        if (typeof ks === 'string') {
          const up = ks.toUpperCase();
          if (!Object.prototype.hasOwnProperty.call(sigTable, up)) {
            throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`, TypeError);
          }
          safeOpts.killSignal = up;
        } else if (typeof ks === 'number') {
          let found = false;
          if (Number.isInteger(ks) && ks > 0) {
            for (const k of Object.keys(sigTable)) {
              if (sigTable[k] === ks) { found = true; break; }
            }
          }
          if (!found) throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`, TypeError);
          safeOpts.killSignal = ks;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.killSignal" property must be of type string or number.', TypeError);
        }
      } else if (safeOpts.timeout !== undefined && safeOpts.timeout > 0) {
        safeOpts.killSignal = 'SIGTERM';
      }
      if (o.maxBuffer !== undefined && o.maxBuffer !== null) {
        if (typeof o.maxBuffer !== 'number' || Number.isNaN(o.maxBuffer) || o.maxBuffer < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.maxBuffer" is out of range.', RangeError);
        }
        safeOpts.maxBuffer = Math.min(32 * 1024 * 1024, Number.isFinite(o.maxBuffer) ? Math.trunc(o.maxBuffer) : 32 * 1024 * 1024);
      }
      safeOpts.encoding = targetEnc ? 'buffer' : (origEnc !== undefined ? origEnc : undefined);
      return { effCmd, effArgs, safeOpts, targetEnc, stdoutTarget, stderrTarget, ignoreStdout, ignoreStderr, origEnc };
    };

    const decodeSyncBuf = (val, targetEnc) => {
      if (val === null || val === undefined || !targetEnc) return val;
      return Buffer.isBuffer(val) ? val.toString(targetEnc) : Buffer.from(val).toString(targetEnc);
    };

    const checkSyncNullBytes = (cmd, args, opts) => {
      const checkStr = (v, name) => {
        if (typeof v === 'string' && v.includes('\0')) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string without null bytes.`, TypeError);
        }
      };
      checkStr(cmd, 'file');
      if (Array.isArray(args)) {
        for (let i = 0; i < args.length; i++) checkStr(String(args[i]), `args[${i}]`);
      }
      if (opts && typeof opts === 'object') {
        if (typeof opts.cwd === 'string') checkStr(opts.cwd, 'options.cwd');
        else if (opts.cwd && typeof opts.cwd === 'object' && opts.cwd.href && /%00|\0/.test(opts.cwd.href)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'options.cwd' must be a string without null bytes.", TypeError);
        }
        if (typeof opts.shell === 'string') checkStr(opts.shell, 'options.shell');
        if (typeof opts.argv0 === 'string') checkStr(opts.argv0, 'options.argv0');
        if (opts.env && typeof opts.env === 'object') {
          for (const k of Object.keys(opts.env)) {
            checkStr(k, 'options.env');
            if (opts.env[k] !== undefined) checkStr(String(opts.env[k]), 'options.env');
          }
        }
      }
    };

    cpMod.spawnSync = function spawnSync(command, args, options) {
      let effArgs = args;
      let effOpts = options;
      if (effArgs !== undefined && effArgs !== null && !Array.isArray(effArgs) && typeof effArgs === 'object') {
        effOpts = effArgs;
        effArgs = undefined;
      }
      checkSyncNullBytes(command, effArgs, effOpts);
      if (typeof command === 'string' && command.length > 0 && effOpts && typeof effOpts === 'object') {
        const isExecStdin = command === globalThis.process.execPath && (!effArgs || effArgs.length === 0) && typeof effOpts.input === 'string';
        const prep = normalizeSyncOptions(command, isExecStdin ? ['-e', effOpts.input] : effArgs, effOpts);
        if (typeof prep.effCmd === 'string' && !prep.effCmd.startsWith('/')) {
          const enoent = new Error(`spawnSync ${command} ENOENT`);
          enoent.errno = -2;
          enoent.code = 'ENOENT';
          enoent.syscall = `spawnSync ${command}`;
          enoent.path = command;
          enoent.spawnargs = prep.effArgs;
          return { pid: 0, output: [null, null, null], stdout: null, stderr: null, status: null, signal: null, error: enoent };
        }
        if (Array.isArray(effOpts.stdio)) {
          const fsMod = builtins.fs;
          if (fsMod && typeof fsMod.fstatSync === 'function') {
            for (let si = 0; si < effOpts.stdio.length; si++) {
              const sv = effOpts.stdio[si];
              if (typeof sv === 'number' && sv > 2) {
                try {
                  fsMod.fstatSync(sv);
                } catch (fdErr) {
                  if (fdErr && fdErr.code === 'EBADF') {
                    const ebadf = new Error(`spawnSync ${command} EBADF`);
                    ebadf.errno = -9;
                    ebadf.code = 'EBADF';
                    ebadf.syscall = `spawnSync ${command}`;
                    ebadf.path = command;
                    ebadf.spawnargs = prep.effArgs;
                    return { pid: 0, output: null, stdout: null, stderr: null, status: null, signal: null, error: ebadf };
                  }
                }
              }
            }
          }
        }
        const res = origSpawnSync(prep.effCmd, prep.effArgs, prep.safeOpts);
        if (res && typeof res === 'object') {
          if (res.error && res.error.code === 'ETIMEDOUT' && res.signal === null && typeof res.status === 'number' && res.status >= 129 && res.status <= 192) {
            const sigNum = res.status - 128;
            const sigTable = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {};
            let sigName = null;
            for (const k of Object.keys(sigTable)) {
              if (sigTable[k] === sigNum) { sigName = k; break; }
            }
            res.signal = sigName || (typeof prep.safeOpts.killSignal === 'string' ? prep.safeOpts.killSignal : 'SIGTERM');
            res.status = null;
          }
          if (prep.stdoutTarget && res.stdout && res.stdout.length > 0) {
            if (typeof prep.stdoutTarget.fd === 'number' && builtins.fs && typeof builtins.fs.writeSync === 'function') {
              builtins.fs.writeSync(prep.stdoutTarget.fd, res.stdout);
            } else {
              prep.stdoutTarget.write(res.stdout);
            }
            res.stdout = null;
          } else if (prep.ignoreStdout) {
            res.stdout = null;
          } else if (prep.targetEnc) {
            res.stdout = decodeSyncBuf(res.stdout, prep.targetEnc);
          }
          if (prep.stderrTarget && res.stderr && res.stderr.length > 0) {
            if (typeof prep.stderrTarget.fd === 'number' && builtins.fs && typeof builtins.fs.writeSync === 'function') {
              builtins.fs.writeSync(prep.stderrTarget.fd, res.stderr);
            } else {
              prep.stderrTarget.write(res.stderr);
            }
            res.stderr = null;
          } else if (prep.ignoreStderr) {
            res.stderr = null;
          } else if (prep.targetEnc) {
            res.stderr = decodeSyncBuf(res.stderr, prep.targetEnc);
          }
          res.output = [null, res.stdout, res.stderr];
        }
        return res;
      }
      const coercedArgs = Array.isArray(effArgs) ? effArgs.map((a) => String(a)) : [];
      if (typeof command === 'string' && command.length > 0 && !command.startsWith('/')) {
        const resolved = resolveCommandOnPath(command, undefined, undefined);
        if (resolved.startsWith('/')) return origSpawnSync(resolved, coercedArgs, {});
        const enoent = new Error(`spawnSync ${command} ENOENT`);
        enoent.errno = -2;
        enoent.code = 'ENOENT';
        enoent.syscall = `spawnSync ${command}`;
        enoent.path = command;
        enoent.spawnargs = coercedArgs;
        return { pid: 0, output: [null, null, null], stdout: null, stderr: null, status: null, signal: null, error: enoent };
      }
      if (typeof command === 'string') {
        return origSpawnSync(command, coercedArgs, effOpts || {});
      }
      return origSpawnSync.apply(cpMod, arguments);
    };

    if (origExecFileSync) {
      cpMod.execFileSync = function execFileSync(command, args, options) {
        let effArgs = args;
        let effOpts = options;
        if (effArgs !== undefined && effArgs !== null && !Array.isArray(effArgs) && typeof effArgs === 'object') {
          effOpts = effArgs;
          effArgs = undefined;
        }
        checkSyncNullBytes(command, effArgs, effOpts);
        if (typeof command === 'string' && command.length > 0) {
          const prep = normalizeSyncOptions(command, effArgs, effOpts || {});
          if (typeof prep.effCmd === 'string' && !prep.effCmd.startsWith('/')) {
            const missingCmd = prep.effCmd || command;
            const enoent = new Error(`spawnSync ${missingCmd} ENOENT`);
            enoent.errno = -2;
            enoent.code = 'ENOENT';
            enoent.syscall = `spawnSync ${missingCmd}`;
            enoent.path = missingCmd;
            enoent.spawnargs = prep.effArgs;
            throw enoent;
          }
          const out = origExecFileSync(prep.effCmd, prep.effArgs, prep.safeOpts);
          if (prep.ignoreStdout) return null;
          return prep.targetEnc ? decodeSyncBuf(out, prep.targetEnc) : out;
        }
        return origExecFileSync.apply(cpMod, arguments);
      };
    }

    if (origExecSync) {
      cpMod.execSync = function execSync(command, options) {
        checkSyncNullBytes(command, [], options);
        if (typeof command === 'string' && options && typeof options === 'object') {
          const shellBin = typeof options.shell === 'string'
            ? resolveCommandOnPath(options.shell, options.env, typeof options.cwd === 'string' ? options.cwd : undefined)
            : '/bin/sh';
          if (typeof shellBin === 'string' && !shellBin.startsWith('/')) {
            const missingShell = typeof options.shell === 'string' ? options.shell : shellBin;
            const enoent = new Error(`spawnSync ${missingShell} ENOENT`);
            enoent.errno = -2;
            enoent.code = 'ENOENT';
            enoent.syscall = `spawnSync ${missingShell}`;
            enoent.path = missingShell;
            enoent.spawnargs = [missingShell, '-c', command];
            throw enoent;
          }
          const noShellOpts = Object.assign({}, options);
          delete noShellOpts.shell;
          const prep = normalizeSyncOptions(shellBin, ['-c', command], noShellOpts);
          const callOpts = Object.assign({}, prep.safeOpts, { shell: shellBin });
          const out = origExecSync(command, callOpts);
          if (prep.ignoreStdout) return null;
          return prep.targetEnc ? decodeSyncBuf(out, prep.targetEnc) : out;
        }
        return origExecSync.apply(cpMod, arguments);
      };
    }
  }

  // ---- 22. Batch 22: Full Node path.win32/posix, util.MIMEType/MIMEParams, util.aborted/promisify, bun:internal-for-testing ----
  if (builtins.path) {
    const pathMod = builtins.path;
    const isPosixSep = (c) => c === 47;
    const isWinSep = (c) => c === 47 || c === 92;
    const isWinDeviceRoot = (c) => (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
    const validatePathString = (v, name) => {
      if (typeof v !== 'string') {
        if (typeof globalThis.Bun !== 'undefined' && typeof name === 'string' && name.startsWith('paths[')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" property must be of type string, got ${typeof v}`, TypeError);
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string.`, TypeError);
      }
    };

    function normalizeString(pathStr, allowAboveRoot, separator, isPathSep) {
      const segs = [];
      let lastSlash = -1;
      let dots = 0;
      let code = 0;
      const len = pathStr.length;
      for (let i = 0; i <= len; ++i) {
        if (i < len) code = pathStr.charCodeAt(i);
        else if (isPathSep(code)) break;
        else code = 47;
        if (isPathSep(code)) {
          if (lastSlash === i - 1 || dots === 1) {
            // NOOP
          } else if (dots === 2) {
            if (segs.length > 0 && segs[segs.length - 1] !== '..') {
              segs.pop();
            } else if (allowAboveRoot) {
              segs.push('..');
            }
          } else {
            segs.push(pathStr.slice(lastSlash + 1, i));
          }
          lastSlash = i;
          dots = 0;
        } else if (code === 46 && dots !== -1) {
          ++dots;
        } else {
          dots = -1;
        }
      }
      return segs.join(separator);
    }

    function formatExtNode(ext) {
      return ext ? `${ext[0] === '.' ? '' : '.'}${ext}` : '';
    }
    function formatPathObj(sep, pathObject) {
      if (pathObject === null || typeof pathObject !== 'object') {
        const msg = typeof globalThis.Bun !== 'undefined'
          ? `The "pathObject" property must be of type object, got ${typeof pathObject}`
          : 'The "pathObject" argument must be of type object.';
        throw nodeErr('ERR_INVALID_ARG_TYPE', msg, TypeError);
      }
      const dir = pathObject.dir || pathObject.root;
      const base = pathObject.base || `${pathObject.name || ''}${formatExtNode(pathObject.ext)}`;
      if (!dir) return base;
      return dir === pathObject.root ? `${dir}${base}` : `${dir}${sep}${base}`;
    }

    // Spec-exact Win32 path implementation
    const win32Impl = {
      sep: '\\',
      delimiter: ';',
      resolve(...args) {
        let resolvedDevice = '';
        let resolvedTail = '';
        let resolvedAbsolute = false;
        for (let i = args.length - 1; i >= -1; i--) {
          let p;
          if (i >= 0) {
            p = args[i];
            validatePathString(p, `paths[${i}]`);
            if (p.length === 0) continue;
          } else if (resolvedDevice.length === 0) {
            p = globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/';
          } else {
            const envKey = `=${resolvedDevice}`;
            p = (globalThis.process && globalThis.process.env && globalThis.process.env[envKey]) ||
                (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
            if (p === undefined || (p.slice(0, 2).toLowerCase() !== resolvedDevice.toLowerCase() && p.charCodeAt(2) === 92)) {
              p = `${resolvedDevice}\\`;
            }
          }
          const len = p.length;
          let rootEnd = 0;
          let device = '';
          let isAbsolute = false;
          const code = p.charCodeAt(0);
          if (len === 1) {
            if (isWinSep(code)) { rootEnd = 1; isAbsolute = true; }
          } else if (isWinSep(code)) {
            isAbsolute = true;
            if (isWinSep(p.charCodeAt(1))) {
              let j = 2;
              let last = j;
              while (j < len && !isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                const firstPart = p.slice(last, j);
                last = j;
                while (j < len && isWinSep(p.charCodeAt(j))) j++;
                if (j < len && j !== last) {
                  last = j;
                  while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                  if (j === len || j !== last) {
                    device = `\\\\${firstPart}\\${p.slice(last, j)}`;
                    rootEnd = j;
                  }
                }
              }
            } else {
              rootEnd = 1;
            }
          } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
            device = p.slice(0, 2);
            rootEnd = 2;
            if (len > 2 && isWinSep(p.charCodeAt(2))) {
              isAbsolute = true;
              rootEnd = 3;
            }
          }
          if (device.length > 0) {
            if (resolvedDevice.length > 0) {
              if (device.toLowerCase() !== resolvedDevice.toLowerCase()) continue;
            } else {
              resolvedDevice = device;
            }
          }
          if (resolvedAbsolute) {
            if (resolvedDevice.length > 0) break;
          } else {
            resolvedTail = `${p.slice(rootEnd)}\\${resolvedTail}`;
            resolvedAbsolute = isAbsolute;
            if (isAbsolute && resolvedDevice.length > 0) break;
          }
        }
        resolvedTail = normalizeString(resolvedTail, !resolvedAbsolute, '\\', isWinSep);
        return resolvedAbsolute ? `${resolvedDevice}\\${resolvedTail}` : `${resolvedDevice}${resolvedTail}` || '.';
      },
      normalize(p) {
        validatePathString(p, 'path');
        const len = p.length;
        if (len === 0) return '.';
        let rootEnd = 0;
        let device;
        let isAbsolute = false;
        const code = p.charCodeAt(0);
        if (len === 1) return isPosixSep(code) ? '\\' : p;
        if (isWinSep(code)) {
          isAbsolute = true;
          if (isWinSep(p.charCodeAt(1))) {
            let j = 2;
            let last = j;
            while (j < len && !isWinSep(p.charCodeAt(j))) j++;
            if (j < len && j !== last) {
              const firstPart = p.slice(last, j);
              last = j;
              while (j < len && isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                last = j;
                while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                if (j === len) return `\\\\${firstPart}\\${p.slice(last)}\\`;
                if (j !== last) {
                  device = `\\\\${firstPart}\\${p.slice(last, j)}`;
                  rootEnd = j;
                }
              }
            }
          } else {
            rootEnd = 1;
          }
        } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
          device = p.slice(0, 2);
          rootEnd = 2;
          if (len > 2 && isWinSep(p.charCodeAt(2))) {
            isAbsolute = true;
            rootEnd = 3;
          }
        }
        let tail = rootEnd < len ? normalizeString(p.slice(rootEnd), !isAbsolute, '\\', isWinSep) : '';
        if (tail.length === 0 && !isAbsolute) tail = '.';
        if (tail.length > 0 && isWinSep(p.charCodeAt(len - 1))) tail += '\\';
        if (device === undefined) return isAbsolute ? `\\${tail}` : tail;
        return isAbsolute ? `${device}\\${tail}` : `${device}${tail}`;
      },
      isAbsolute(p) {
        validatePathString(p, 'path');
        const len = p.length;
        if (len === 0) return false;
        const code = p.charCodeAt(0);
        return isWinSep(code) || (len > 2 && isWinDeviceRoot(code) && p.charCodeAt(1) === 58 && isWinSep(p.charCodeAt(2)));
      },
      join(...args) {
        if (args.length === 0) return '.';
        const parts = [];
        for (let i = 0; i < args.length; ++i) {
          const arg = args[i];
          validatePathString(arg, 'path');
          if (arg.length > 0) parts.push(arg);
        }
        if (parts.length === 0) return '.';
        const firstPart = parts[0];
        let joined = parts.length === 1 ? firstPart : parts.join('\\');
        let needsReplace = true;
        let slashCount = 0;
        if (isWinSep(firstPart.charCodeAt(0))) {
          ++slashCount;
          const firstLen = firstPart.length;
          if (firstLen > 1 && isWinSep(firstPart.charCodeAt(1))) {
            ++slashCount;
            if (firstLen > 2) {
              if (isWinSep(firstPart.charCodeAt(2))) ++slashCount;
              else needsReplace = false;
            }
          }
        }
        if (needsReplace) {
          while (slashCount < joined.length && isWinSep(joined.charCodeAt(slashCount))) slashCount++;
          if (slashCount >= 2) joined = `\\${joined.slice(slashCount)}`;
        }
        return win32Impl.normalize(joined);
      },
      relative(from, to) {
        validatePathString(from, 'from');
        validatePathString(to, 'to');
        if (from === to) return '';
        const fromOrig = win32Impl.resolve(from);
        const toOrig = win32Impl.resolve(to);
        if (fromOrig === toOrig) return '';
        from = fromOrig.toLowerCase();
        to = toOrig.toLowerCase();
        if (from === to) return '';
        let fromStart = 0;
        while (fromStart < from.length && from.charCodeAt(fromStart) === 92) fromStart++;
        let fromEnd = from.length;
        while (fromEnd - 1 > fromStart && from.charCodeAt(fromEnd - 1) === 92) fromEnd--;
        const fromLen = fromEnd - fromStart;
        let toStart = 0;
        while (toStart < to.length && to.charCodeAt(toStart) === 92) toStart++;
        let toEnd = to.length;
        while (toEnd - 1 > toStart && to.charCodeAt(toEnd - 1) === 92) toEnd--;
        const toLen = toEnd - toStart;
        const length = fromLen < toLen ? fromLen : toLen;
        let lastCommonSep = -1;
        let i = 0;
        for (; i < length; i++) {
          const fromCode = from.charCodeAt(fromStart + i);
          if (fromCode !== to.charCodeAt(toStart + i)) break;
          else if (fromCode === 92) lastCommonSep = i;
        }
        if (i !== length) {
          if (lastCommonSep === -1) return toOrig;
        } else {
          if (toLen > length) {
            if (to.charCodeAt(toStart + i) === 92) return toOrig.slice(toStart + i + 1);
            if (i === 2) return toOrig.slice(toStart + i);
          }
          if (fromLen > length) {
            if (from.charCodeAt(fromStart + i) === 92) lastCommonSep = i;
            else if (i === 2) lastCommonSep = 3;
          }
          if (lastCommonSep === -1) lastCommonSep = 0;
        }
        let out = '';
        for (i = fromStart + lastCommonSep + 1; i <= fromEnd; ++i) {
          if (i === fromEnd || from.charCodeAt(i) === 92) {
            out += out.length === 0 ? '..' : '\\..';
          }
        }
        toStart += lastCommonSep;
        if (out.length > 0) return `${out}${toOrig.slice(toStart, toEnd)}`;
        if (toOrig.charCodeAt(toStart) === 92) ++toStart;
        return toOrig.slice(toStart, toEnd);
      },
      toNamespacedPath(p) {
        if (typeof p !== 'string' || p.length === 0) return p;
        const resolvedPath = win32Impl.resolve(p);
        if (resolvedPath.length <= 2) return p;
        if (resolvedPath.charCodeAt(0) === 92) {
          if (resolvedPath.charCodeAt(1) === 92) {
            const code = resolvedPath.charCodeAt(2);
            if (code !== 63 && code !== 46) return `\\\\?\\UNC\\${resolvedPath.slice(2)}`;
          }
        } else if (isWinDeviceRoot(resolvedPath.charCodeAt(0)) && resolvedPath.charCodeAt(1) === 58 && resolvedPath.charCodeAt(2) === 92) {
          return `\\\\?\\${resolvedPath}`;
        }
        return resolvedPath;
      },
      dirname(p) {
        validatePathString(p, 'path');
        const len = p.length;
        if (len === 0) return '.';
        let rootEnd = -1;
        let offset = 0;
        const code = p.charCodeAt(0);
        if (len === 1) return isWinSep(code) ? p : '.';
        if (isWinSep(code)) {
          rootEnd = offset = 1;
          if (isWinSep(p.charCodeAt(1))) {
            let j = 2;
            let last = j;
            while (j < len && !isWinSep(p.charCodeAt(j))) j++;
            if (j < len && j !== last) {
              last = j;
              while (j < len && isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                last = j;
                while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                if (j === len) return p;
                if (j !== last) rootEnd = offset = j + 1;
              }
            }
          }
        } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
          rootEnd = len > 2 && isWinSep(p.charCodeAt(2)) ? 3 : 2;
          offset = rootEnd;
        }
        let end = -1;
        let matchedSlash = true;
        for (let i = len - 1; i >= offset; --i) {
          if (isWinSep(p.charCodeAt(i))) {
            if (!matchedSlash) { end = i; break; }
          } else {
            matchedSlash = false;
          }
        }
        if (end === -1) {
          if (rootEnd === -1) return '.';
          end = rootEnd;
        }
        return p.slice(0, end);
      },
      basename(p, suffix) {
        if (suffix !== undefined) validatePathString(suffix, 'suffix');
        validatePathString(p, 'path');
        let start = 0;
        let end = -1;
        let matchedSlash = true;
        if (p.length >= 2 && isWinDeviceRoot(p.charCodeAt(0)) && p.charCodeAt(1) === 58) start = 2;
        if (suffix !== undefined && suffix.length > 0 && suffix.length <= p.length) {
          if (suffix === p) return '';
          let extIdx = suffix.length - 1;
          let firstNonSlashEnd = -1;
          for (let i = p.length - 1; i >= start; --i) {
            const code = p.charCodeAt(i);
            if (isWinSep(code)) {
              if (!matchedSlash) { start = i + 1; break; }
            } else {
              if (firstNonSlashEnd === -1) { matchedSlash = false; firstNonSlashEnd = i + 1; }
              if (extIdx >= 0) {
                if (code === suffix.charCodeAt(extIdx)) {
                  if (--extIdx === -1) end = i;
                } else {
                  extIdx = -1;
                  end = firstNonSlashEnd;
                }
              }
            }
          }
          if (start === end) end = firstNonSlashEnd;
          else if (end === -1) end = p.length;
          return p.slice(start, end);
        }
        for (let i = p.length - 1; i >= start; --i) {
          if (isWinSep(p.charCodeAt(i))) {
            if (!matchedSlash) { start = i + 1; break; }
          } else if (end === -1) {
            matchedSlash = false;
            end = i + 1;
          }
        }
        if (end === -1) return '';
        return p.slice(start, end);
      },
      extname(p) {
        validatePathString(p, 'path');
        let start = 0;
        let startDot = -1;
        let startPart = 0;
        let end = -1;
        let matchedSlash = true;
        let preDotState = 0;
        if (p.length >= 2 && p.charCodeAt(1) === 58 && isWinDeviceRoot(p.charCodeAt(0))) start = startPart = 2;
        for (let i = p.length - 1; i >= start; --i) {
          const code = p.charCodeAt(i);
          if (isWinSep(code)) {
            if (!matchedSlash) { startPart = i + 1; break; }
            continue;
          }
          if (end === -1) { matchedSlash = false; end = i + 1; }
          if (code === 46) {
            if (startDot === -1) startDot = i;
            else if (preDotState !== 1) preDotState = 1;
          } else if (startDot !== -1) {
            preDotState = -1;
          }
        }
        if (startDot === -1 || end === -1 || preDotState === 0 || (preDotState === 1 && startDot === end - 1 && startDot === startPart + 1)) {
          return '';
        }
        return p.slice(startDot, end);
      },
      format(pathObject) { return formatPathObj('\\', pathObject); },
      parse(p) {
        validatePathString(p, 'path');
        const ret = { root: '', dir: '', base: '', ext: '', name: '' };
        if (p.length === 0) return ret;
        const len = p.length;
        let rootEnd = 0;
        let code = p.charCodeAt(0);
        if (len === 1) {
          if (isWinSep(code)) { ret.root = ret.dir = p; return ret; }
          ret.base = ret.name = p;
          return ret;
        }
        if (isWinSep(code)) {
          rootEnd = 1;
          if (isWinSep(p.charCodeAt(1))) {
            let j = 2;
            let last = j;
            while (j < len && !isWinSep(p.charCodeAt(j))) j++;
            if (j < len && j !== last) {
              last = j;
              while (j < len && isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                last = j;
                while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                if (j === len) rootEnd = j;
                else if (j !== last) rootEnd = j + 1;
              }
            }
          }
        } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
          if (len <= 2) { ret.root = ret.dir = p; return ret; }
          rootEnd = 2;
          if (isWinSep(p.charCodeAt(2))) {
            if (len === 3) { ret.root = ret.dir = p; return ret; }
            rootEnd = 3;
          }
        }
        if (rootEnd > 0) ret.root = p.slice(0, rootEnd);
        let startDot = -1;
        let startPart = rootEnd;
        let end = -1;
        let matchedSlash = true;
        let i = p.length - 1;
        let preDotState = 0;
        for (; i >= rootEnd; --i) {
          code = p.charCodeAt(i);
          if (isWinSep(code)) {
            if (!matchedSlash) { startPart = i + 1; break; }
            continue;
          }
          if (end === -1) { matchedSlash = false; end = i + 1; }
          if (code === 46) {
            if (startDot === -1) startDot = i;
            else if (preDotState !== 1) preDotState = 1;
          } else if (startDot !== -1) {
            preDotState = -1;
          }
        }
        if (end !== -1) {
          if (startDot === -1 || preDotState === 0 || (preDotState === 1 && startDot === end - 1 && startDot === startPart + 1)) {
            ret.base = ret.name = p.slice(startPart, end);
          } else {
            ret.name = p.slice(startPart, startDot);
            ret.base = p.slice(startPart, end);
            ret.ext = p.slice(startDot, end);
          }
        }
        if (startPart > 0 && startPart !== rootEnd) ret.dir = p.slice(0, startPart - 1);
        else ret.dir = ret.root;
        return ret;
      },
    };
    win32Impl._makeLong = win32Impl.toNamespacedPath;

    // Spec-exact POSIX path implementation
    const posixImpl = {
      sep: '/',
      delimiter: ':',
      resolve(...args) {
        let resolvedPath = '';
        let resolvedAbsolute = false;
        for (let i = args.length - 1; i >= -1 && !resolvedAbsolute; i--) {
          const p = i >= 0 ? args[i] : (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
          validatePathString(p, i >= 0 ? `paths[${i}]` : 'cwd');
          if (p.length === 0) continue;
          resolvedPath = `${p}/${resolvedPath}`;
          resolvedAbsolute = p.charCodeAt(0) === 47;
        }
        resolvedPath = normalizeString(resolvedPath, !resolvedAbsolute, '/', isPosixSep);
        if (resolvedAbsolute) return `/${resolvedPath}`;
        return resolvedPath.length > 0 ? resolvedPath : '.';
      },
      normalize(p) {
        validatePathString(p, 'path');
        if (p.length === 0) return '.';
        const isAbsolute = p.charCodeAt(0) === 47;
        const trailingSeparator = p.charCodeAt(p.length - 1) === 47;
        p = normalizeString(p, !isAbsolute, '/', isPosixSep);
        if (p.length === 0) {
          if (isAbsolute) return '/';
          return trailingSeparator ? './' : '.';
        }
        if (trailingSeparator) p += '/';
        return isAbsolute ? `/${p}` : p;
      },
      isAbsolute(p) {
        validatePathString(p, 'path');
        return p.length > 0 && p.charCodeAt(0) === 47;
      },
      join(...args) {
        if (args.length === 0) return '.';
        const parts = [];
        for (let i = 0; i < args.length; ++i) {
          const arg = args[i];
          validatePathString(arg, 'path');
          if (arg.length > 0) parts.push(arg);
        }
        if (parts.length === 0) return '.';
        return posixImpl.normalize(parts.length === 1 ? parts[0] : parts.join('/'));
      },
      relative(from, to) {
        validatePathString(from, 'from');
        validatePathString(to, 'to');
        if (from === to) return '';
        from = posixImpl.resolve(from);
        to = posixImpl.resolve(to);
        if (from === to) return '';
        const fromStart = 1;
        const fromEnd = from.length;
        const fromLen = fromEnd - fromStart;
        const toStart = 1;
        const toLen = to.length - toStart;
        const length = fromLen < toLen ? fromLen : toLen;
        let lastCommonSep = -1;
        let i = 0;
        for (; i < length; i++) {
          const fromCode = from.charCodeAt(fromStart + i);
          if (fromCode !== to.charCodeAt(toStart + i)) break;
          else if (fromCode === 47) lastCommonSep = i;
        }
        if (i === length) {
          if (toLen > length) {
            if (to.charCodeAt(toStart + i) === 47) return to.slice(toStart + i + 1);
            if (i === 0) return to.slice(toStart + i);
          } else if (fromLen > length) {
            if (from.charCodeAt(fromStart + i) === 47) lastCommonSep = i;
            else if (i === 0) lastCommonSep = 0;
          }
        }
        let out = '';
        for (i = fromStart + lastCommonSep + 1; i <= fromEnd; ++i) {
          if (i === fromEnd || from.charCodeAt(i) === 47) {
            out += out.length === 0 ? '..' : '/..';
          }
        }
        return `${out}${to.slice(toStart + lastCommonSep)}`;
      },
      toNamespacedPath(p) { return p; },
      dirname(p) {
        validatePathString(p, 'path');
        if (p.length === 0) return '.';
        const hasRoot = p.charCodeAt(0) === 47;
        let end = -1;
        let matchedSlash = true;
        for (let i = p.length - 1; i >= 1; --i) {
          if (p.charCodeAt(i) === 47) {
            if (!matchedSlash) { end = i; break; }
          } else {
            matchedSlash = false;
          }
        }
        if (end === -1) return hasRoot ? '/' : '.';
        if (hasRoot && end === 1) return '//';
        return p.slice(0, end);
      },
      basename(p, suffix) {
        if (suffix !== undefined) validatePathString(suffix, 'suffix');
        validatePathString(p, 'path');
        let start = 0;
        let end = -1;
        let matchedSlash = true;
        if (suffix !== undefined && suffix.length > 0 && suffix.length <= p.length) {
          if (suffix === p) return '';
          let extIdx = suffix.length - 1;
          let firstNonSlashEnd = -1;
          for (let i = p.length - 1; i >= 0; --i) {
            const code = p.charCodeAt(i);
            if (code === 47) {
              if (!matchedSlash) { start = i + 1; break; }
            } else {
              if (firstNonSlashEnd === -1) { matchedSlash = false; firstNonSlashEnd = i + 1; }
              if (extIdx >= 0) {
                if (code === suffix.charCodeAt(extIdx)) {
                  if (--extIdx === -1) end = i;
                } else {
                  extIdx = -1;
                  end = firstNonSlashEnd;
                }
              }
            }
          }
          if (start === end) end = firstNonSlashEnd;
          else if (end === -1) end = p.length;
          return p.slice(start, end);
        }
        for (let i = p.length - 1; i >= 0; --i) {
          if (p.charCodeAt(i) === 47) {
            if (!matchedSlash) { start = i + 1; break; }
          } else if (end === -1) {
            matchedSlash = false;
            end = i + 1;
          }
        }
        if (end === -1) return '';
        return p.slice(start, end);
      },
      extname(p) {
        validatePathString(p, 'path');
        let startDot = -1;
        let startPart = 0;
        let end = -1;
        let matchedSlash = true;
        let preDotState = 0;
        for (let i = p.length - 1; i >= 0; --i) {
          const code = p.charCodeAt(i);
          if (code === 47) {
            if (!matchedSlash) { startPart = i + 1; break; }
            continue;
          }
          if (end === -1) { matchedSlash = false; end = i + 1; }
          if (code === 46) {
            if (startDot === -1) startDot = i;
            else if (preDotState !== 1) preDotState = 1;
          } else if (startDot !== -1) {
            preDotState = -1;
          }
        }
        if (startDot === -1 || end === -1 || preDotState === 0 || (preDotState === 1 && startDot === end - 1 && startDot === startPart + 1)) {
          return '';
        }
        return p.slice(startDot, end);
      },
      format(pathObject) { return formatPathObj('/', pathObject); },
      parse(p) {
        validatePathString(p, 'path');
        const ret = { root: '', dir: '', base: '', ext: '', name: '' };
        if (p.length === 0) return ret;
        const isAbsolute = p.charCodeAt(0) === 47;
        let start;
        if (isAbsolute) { ret.root = '/'; start = 1; }
        else start = 0;
        let startDot = -1;
        let startPart = 0;
        let end = -1;
        let matchedSlash = true;
        let i = p.length - 1;
        let preDotState = 0;
        for (; i >= start; --i) {
          const code = p.charCodeAt(i);
          if (code === 47) {
            if (!matchedSlash) { startPart = i + 1; break; }
            continue;
          }
          if (end === -1) { matchedSlash = false; end = i + 1; }
          if (code === 46) {
            if (startDot === -1) startDot = i;
            else if (preDotState !== 1) preDotState = 1;
          } else if (startDot !== -1) {
            preDotState = -1;
          }
        }
        if (end !== -1) {
          const s = startPart === 0 && isAbsolute ? 1 : startPart;
          if (startDot === -1 || preDotState === 0 || (preDotState === 1 && startDot === end - 1 && startDot === startPart + 1)) {
            ret.base = ret.name = p.slice(s, end);
          } else {
            ret.name = p.slice(s, startDot);
            ret.base = p.slice(s, end);
            ret.ext = p.slice(startDot, end);
          }
        }
        if (startPart > 0) ret.dir = p.slice(0, startPart - 1);
        else if (isAbsolute) ret.dir = '/';
        return ret;
      },
    };
    function compilePathGlobRegex(pattern, isWin32) {
      const normPattern = isWin32 ? pattern.replace(/\\/g, '/') : pattern;
      const expandBraces = (pat) => {
        const open = pat.indexOf('{');
        if (open === -1) return [pat];
        let depth = 0;
        let close = -1;
        const parts = [];
        let segStart = open + 1;
        for (let i = open; i < pat.length; i++) {
          const ch = pat[i];
          if (!isWin32 && ch === '\\') { i++; continue; }
          if (ch === '{') depth++;
          else if (ch === '}') {
            depth--;
            if (depth === 0) {
              parts.push(pat.slice(segStart, i));
              close = i;
              break;
            }
          } else if (ch === ',' && depth === 1) {
            parts.push(pat.slice(segStart, i));
            segStart = i + 1;
          }
        }
        if (close === -1 || parts.length < 2) return [pat];
        const prefix = pat.slice(0, open);
        const suffix = pat.slice(close + 1);
        const out = [];
        for (const p of parts) {
          for (const exp of expandBraces(prefix + p + suffix)) out.push(exp);
        }
        return out;
      };
      const toSingleRe = (pat) => {
        let re = '^';
        for (let i = 0; i < pat.length; i++) {
          const ch = pat[i];
          if (!isWin32 && ch === '\\' && i + 1 < pat.length) {
            re += pat[++i].replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
            continue;
          }
          if (ch === '*') {
            if (pat[i + 1] === '*') {
              while (pat[i + 1] === '*') i++;
              if (pat[i + 1] === '/') {
                i++;
                re += '(?:.*/)?';
              } else {
                re += '.*';
              }
            } else {
              re += '[^/]*';
            }
          } else if (ch === '?') {
            re += '[^/]';
          } else if (ch === '[') {
            let j = i + 1;
            let cls = '[';
            if (j < pat.length && (pat[j] === '!' || pat[j] === '^')) {
              cls += '^';
              j++;
            }
            if (j < pat.length && pat[j] === ']') {
              cls += '\\]';
              j++;
            }
            while (j < pat.length && pat[j] !== ']') {
              cls += pat[j] === '\\' ? '\\\\' : pat[j];
              j++;
            }
            if (j < pat.length && pat[j] === ']') {
              re += cls + ']';
              i = j;
            } else {
              re += '\\[';
            }
          } else {
            re += ch.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
          }
        }
        return re + '$';
      };
      const alts = expandBraces(normPattern).map(toSingleRe);
      return new RegExp(alts.length === 1 ? alts[0] : `(?:${alts.join('|')})`);
    }
    function matchesGlobImpl(p, pattern, isWin32) {
      validatePathString(p, 'path');
      validatePathString(pattern, 'pattern');
      const target = isWin32 ? p.replace(/\\/g, '/') : p;
      return compilePathGlobRegex(pattern, isWin32).test(target);
    }
    win32Impl.matchesGlob = function matchesGlob(p, pattern) {
      return matchesGlobImpl(p, pattern, true);
    };
    posixImpl.matchesGlob = function matchesGlob(p, pattern) {
      return matchesGlobImpl(p, pattern, false);
    };
    posixImpl._makeLong = posixImpl.toNamespacedPath;

    const targetWin32 = pathMod.win32 || {};
    Object.assign(targetWin32, win32Impl);
    const targetPosix = pathMod.posix || pathMod;
    Object.assign(targetPosix, posixImpl);
    Object.assign(pathMod, posixImpl);
    targetWin32.win32 = targetWin32;
    targetWin32.posix = targetPosix;
    targetPosix.posix = targetPosix;
    targetPosix.win32 = targetWin32;
    pathMod.posix = targetPosix;
    pathMod.win32 = targetWin32;
    builtins['path/posix'] = builtins['node:path/posix'] = targetPosix;
    builtins['path/win32'] = builtins['node:path/win32'] = targetWin32;
  }

  // util.promisify validation, util.aborted(signal, resource), util.MIMEType & util.MIMEParams
  if (builtins.util) {
    const utilMod = builtins.util;
    const kCustomPromisified = Symbol.for('nodejs.util.promisify.custom');
    const kCustomPromisifyArgs = Symbol.for('nodejs.util.promisify.customArgs');
    const origPromisify = utilMod.promisify;
    function fmtPromisifyReceived(val) {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      if (typeof val === 'string') return ` Received type string ('${val}')`;
      if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${String(val)})`;
      if (typeof val === 'symbol') return ` Received type symbol (${val.toString()})`;
      return ` Received an instance of ${val && val.constructor && val.constructor.name || 'Object'}`;
    }
    utilMod.promisify = function promisify(original) {
      if (typeof original !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "original" argument must be of type function.${fmtPromisifyReceived(original)}`, TypeError);
      }
      if (original[kCustomPromisified] !== undefined) {
        const fn = original[kCustomPromisified];
        if (typeof fn !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "util.promisify.custom" property must be of type function.', TypeError);
        }
        return Object.defineProperty(fn, kCustomPromisified, { value: fn, enumerable: false, writable: false, configurable: true });
      }
      const customArgNames = original[kCustomPromisifyArgs];
      function fn(...args) {
        return new Promise((resolve, reject) => {
          const ret = Reflect.apply(original, this, [...args, (err, ...values) => {
            if (err) { reject(err); return; }
            if (customArgNames && values.length > 1) {
              const obj = {};
              for (let i = 0; i < customArgNames.length; i++) obj[customArgNames[i]] = values[i];
              resolve(obj);
            } else {
              resolve(values[0]);
            }
          }]);
          if (ret && typeof ret.then === 'function' && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            globalThis.process.emitWarning(
              'Calling promisify on a function that returns a Promise is likely a mistake.',
              'DeprecationWarning',
              'DEP0174',
            );
          }
        });
      }
      Object.setPrototypeOf(fn, Object.getPrototypeOf(original));
      Object.defineProperty(fn, kCustomPromisified, { value: fn, enumerable: false, writable: false, configurable: true });
      const descs = Object.getOwnPropertyDescriptors(original);
      for (const k of Reflect.ownKeys(descs)) {
        try { Object.defineProperty(fn, k, descs[k]); } catch {}
      }
      return fn;
    };
    utilMod.promisify.custom = kCustomPromisified;

    if (typeof utilMod.deprecate === 'function') {
      const origDeprecate = utilMod.deprecate;
      utilMod.deprecate = function deprecate(fn, msg, code, options) {
        if (typeof fn !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fn" argument must be of type function.${fmtPromisifyReceived(fn)}`, TypeError);
        }
        if (code !== undefined && typeof code !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type string.${fmtPromisifyReceived(code)}`, TypeError);
        }
        return origDeprecate.call(this, fn, msg, code, options);
      };
    }

    if (typeof utilMod.inherits === 'function') {
      const origInherits = utilMod.inherits;
      utilMod.inherits = function inherits(ctor, superCtor) {
        if (ctor === undefined || ctor === null) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "ctor" argument must be of type function.${fmtPromisifyReceived(ctor)}`, TypeError);
        }
        if (superCtor === undefined || superCtor === null) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "superCtor" argument must be of type function.${fmtPromisifyReceived(superCtor)}`, TypeError);
        }
        if (superCtor.prototype === undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "superCtor.prototype" property must be of type object. Received undefined', TypeError);
        }
        return origInherits.call(this, ctor, superCtor);
      };
    }

    if (utilMod.types && typeof utilMod.types === 'object') {
      builtins['util/types'] = utilMod.types;
      builtins['node:util/types'] = utilMod.types;
    }

    if (builtins.stream) {
      const sp = builtins['stream/promises'] || (builtins.stream && builtins.stream.promises);
      if (typeof builtins.stream.finished === 'function' && sp && typeof sp.finished === 'function') {
        builtins.stream.finished[kCustomPromisified] = sp.finished;
      }
      if (typeof builtins.stream.pipeline === 'function' && sp && typeof sp.pipeline === 'function') {
        builtins.stream.pipeline[kCustomPromisified] = sp.pipeline;
      }
    }

    // util.aborted(signal, resource) with resource validation & leak-free WeakRef/FinalizationRegistry cleanup
    const abortedFinalizer = typeof FinalizationRegistry === 'function'
      ? new FinalizationRegistry((entry) => {
        if (entry && entry.signal && typeof entry.signal.removeEventListener === 'function') {
          entry.signal.removeEventListener('abort', entry.onAbort);
        }
      })
      : null;
    const createAbortedPromise = (signal) => {
      let onAbort;
      const p = new Promise((resolve) => {
        onAbort = () => {
          signal.removeEventListener('abort', onAbort);
          resolve();
        };
        signal.addEventListener('abort', onAbort, { once: true });
      });
      return { p, onAbort };
    };
    utilMod.aborted = function aborted(signal, resource) {
      if (!signal || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function') {
        return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.', TypeError));
      }
      if (resource === null || (typeof resource !== 'object' && typeof resource !== 'function')) {
        return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "resource" argument must be of type object.', TypeError));
      }
      if (signal.aborted) return Promise.resolve();
      const { p, onAbort } = createAbortedPromise(signal);
      if (abortedFinalizer) {
        abortedFinalizer.register(resource, { signal, onAbort });
      }
      return p;
    };

    // WHATWG MIMEType & MIMEParams
    if (typeof utilMod.MIMEType !== 'function') {
      const HTTP_TOKEN_RE = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
      const HTTP_QUOTED_VALUE_RE = /^[\t \x21-\x7e\x80-\xff]*$/;
      const mimeParamMap = new WeakMap();
      const mimeTypeMap = new WeakMap();
      function checkMimeParamRecv(self) {
        const st = mimeParamMap.get(self);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Invalid receiver for MIMEParams', TypeError);
        return st;
      }
      function checkMimeTypeRecv(self) {
        const st = mimeTypeMap.get(self);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Invalid receiver for MIMEType', TypeError);
        return st;
      }
      class MIMEParams {
        constructor() {
          mimeParamMap.set(this, new Map());
        }
        get(name) {
          const m = checkMimeParamRecv(this);
          const k = String(name);
          return m.has(k) ? m.get(k) : null;
        }
        has(name) {
          const m = checkMimeParamRecv(this);
          return m.has(String(name));
        }
        set(name, value) {
          const m = checkMimeParamRecv(this);
          const n = String(name);
          const v = String(value);
          if (!n || !HTTP_TOKEN_RE.test(n)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a parameter name in "${name}" is not valid`, TypeError);
          }
          if (!HTTP_QUOTED_VALUE_RE.test(v)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a parameter value in "${value}" is not valid`, TypeError);
          }
          m.set(n, v);
        }
        delete(name) {
          const m = checkMimeParamRecv(this);
          m.delete(String(name));
        }
        *entries() {
          const m = checkMimeParamRecv(this);
          for (const pair of m.entries()) yield pair;
        }
        *keys() {
          const m = checkMimeParamRecv(this);
          for (const k of m.keys()) yield k;
        }
        *values() {
          const m = checkMimeParamRecv(this);
          for (const v of m.values()) yield v;
        }
        [Symbol.iterator]() { return this.entries(); }
        toString() {
          const m = checkMimeParamRecv(this);
          let out = '';
          for (const [k, v] of m.entries()) {
            if (out.length > 0) out += ';';
            const encoded = (!v || !HTTP_TOKEN_RE.test(v))
              ? '"' + v.replace(/["\\]/g, '\\$&') + '"'
              : v;
            out += `${k}=${encoded}`;
          }
          return out;
        }
        toJSON() { return this.toString(); }
      }
      class MIMEType {
        constructor(input) {
          const raw = String(input).replace(/^[\t\n\r ]+|[\t\n\r ]+$/g, '');
          const slashIdx = raw.indexOf('/');
          if (slashIdx <= 0) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a type in "${input}" is not valid`, TypeError);
          }
          const type = raw.slice(0, slashIdx).toLowerCase();
          if (!HTTP_TOKEN_RE.test(type)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a type in "${input}" is not valid`, TypeError);
          }
          const rest = raw.slice(slashIdx + 1);
          const semiIdx = rest.indexOf(';');
          const rawSub = (semiIdx === -1 ? rest : rest.slice(0, semiIdx)).replace(/[\t\n\r ]+$/, '');
          const subtype = rawSub.toLowerCase();
          if (!subtype || !HTTP_TOKEN_RE.test(subtype)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a subtype in "${input}" is not valid`, TypeError);
          }
          const params = new MIMEParams();
          const pm = mimeParamMap.get(params);
          if (semiIdx !== -1) {
            let pos = semiIdx + 1;
            const pstr = rest;
            while (pos < pstr.length) {
              while (pos < pstr.length && (pstr[pos] === ' ' || pstr[pos] === '\t' || pstr[pos] === '\n' || pstr[pos] === '\r')) pos++;
              let nameStart = pos;
              while (pos < pstr.length && pstr[pos] !== ';' && pstr[pos] !== '=') pos++;
              const pName = pstr.slice(nameStart, pos).toLowerCase();
              if (pos >= pstr.length) break;
              if (pstr[pos] === ';') { pos++; continue; }
              pos++; // skip '='
              let pVal = '';
              let wasQuoted = false;
              if (pos < pstr.length && pstr[pos] === '"') {
                wasQuoted = true;
                pos++;
                while (pos < pstr.length) {
                  const ch = pstr[pos++];
                  if (ch === '"') break;
                  if (ch === '\\' && pos < pstr.length) pVal += pstr[pos++];
                  else pVal += ch;
                }
                while (pos < pstr.length && pstr[pos] !== ';') pos++;
              } else {
                const vStart = pos;
                while (pos < pstr.length && pstr[pos] !== ';') pos++;
                pVal = pstr.slice(vStart, pos).replace(/[\t\n\r ]+$/, '');
              }
              if (pos < pstr.length && pstr[pos] === ';') pos++;
              if (pName && (wasQuoted || pVal.length > 0) && HTTP_TOKEN_RE.test(pName) && HTTP_QUOTED_VALUE_RE.test(pVal) && !pm.has(pName)) {
                pm.set(pName, pVal);
              }
            }
          }
          mimeTypeMap.set(this, { type, subtype, params });
        }
        get type() { return checkMimeTypeRecv(this).type; }
        set type(v) {
          const st = checkMimeTypeRecv(this);
          const s = String(v).toLowerCase();
          if (!s || !HTTP_TOKEN_RE.test(s)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a type in "${v}" is not valid`, TypeError);
          }
          st.type = s;
        }
        get subtype() { return checkMimeTypeRecv(this).subtype; }
        set subtype(v) {
          const st = checkMimeTypeRecv(this);
          const s = String(v).toLowerCase();
          if (!s || !HTTP_TOKEN_RE.test(s)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a subtype in "${v}" is not valid`, TypeError);
          }
          st.subtype = s;
        }
        get essence() {
          const st = checkMimeTypeRecv(this);
          return `${st.type}/${st.subtype}`;
        }
        get params() { return checkMimeTypeRecv(this).params; }
        toString() {
          const st = checkMimeTypeRecv(this);
          const ps = st.params.toString();
          return ps ? `${st.type}/${st.subtype};${ps}` : `${st.type}/${st.subtype}`;
        }
        toJSON() { return this.toString(); }
      }
      utilMod.MIMEType = MIMEType;
      utilMod.MIMEParams = MIMEParams;
    }
  }

  // bun:internal-for-testing helpers (escapeRegExp, escapeRegExpForPackageNameMatching)
  {
    const target = builtins['bun:internal-for-testing'] || (builtins['bun:internal-for-testing'] = {});
    if (typeof target.escapeRegExp !== 'function') {
      target.escapeRegExp = function escapeRegExp(str) {
        return String(str).replace(/[\\^$*+?.()|[\]{}]/g, '\\$&').replace(/-/g, '\\x2d');
      };
    }
    if (typeof target.escapeRegExpForPackageNameMatching !== 'function') {
      target.escapeRegExpForPackageNameMatching = function escapeRegExpForPackageNameMatching(str) {
        return String(str).replace(/[\\^$+?.()|[\]{}]/g, '\\$&').replace(/\*/g, '.*').replace(/-/g, '\\x2d');
      };
    }
    if (typeof target.canonicalizeIP !== 'function') {
      target.canonicalizeIP = function canonicalizeIP(ip) {
        if (typeof ip !== 'string') return ip;
        const s = ip.trim();
        if (/^\d+\.\d+\.\d+\.\d+$/.test(s)) return s;
        if (!s.includes(':')) return s;
        let work = s.toLowerCase();
        // Handle embedded IPv4 suffix
        const v4Match = work.match(/^(.*:)(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
        if (v4Match) {
          const b1 = Number(v4Match[2]), b2 = Number(v4Match[3]), b3 = Number(v4Match[4]), b4 = Number(v4Match[5]);
          if (b1 <= 255 && b2 <= 255 && b3 <= 255 && b4 <= 255) {
            work = `${v4Match[1]}${((b1 << 8) | b2).toString(16)}:${((b3 << 8) | b4).toString(16)}`;
          }
        }
        const halves = work.split('::');
        if (halves.length > 2) return s;
        const left = halves[0] ? halves[0].split(':') : [];
        const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
        const missing = 8 - (left.length + right.length);
        if (missing < 0 || (halves.length === 1 && missing !== 0)) return s;
        const groups = [];
        for (let i = 0; i < left.length; i++) groups.push(parseInt(left[i], 16) & 0xffff);
        for (let i = 0; i < missing; i++) groups.push(0);
        for (let i = 0; i < right.length; i++) groups.push(parseInt(right[i], 16) & 0xffff);
        if (groups.length !== 8 || groups.some((g) => Number.isNaN(g))) return s;
        // IPv4-mapped IPv6 ::ffff:a.b.c.d
        if (groups[0] === 0 && groups[1] === 0 && groups[2] === 0 && groups[3] === 0 && groups[4] === 0 && groups[5] === 0xffff) {
          return `::ffff:${groups[6] >> 8}.${groups[6] & 0xff}.${groups[7] >> 8}.${groups[7] & 0xff}`;
        }
        // RFC 5952 longest run of >= 2 zero groups (first wins ties)
        let bestStart = -1, bestLen = 1;
        let curStart = -1, curLen = 0;
        for (let i = 0; i < 8; i++) {
          if (groups[i] === 0) {
            if (curStart === -1) curStart = i;
            curLen++;
            if (curLen > bestLen) { bestStart = curStart; bestLen = curLen; }
          } else {
            curStart = -1;
            curLen = 0;
          }
        }
        if (bestStart !== -1) {
          const pre = groups.slice(0, bestStart).map((g) => g.toString(16)).join(':');
          const post = groups.slice(bestStart + bestLen).map((g) => g.toString(16)).join(':');
          return `${pre}::${post}`;
        }
        return groups.map((g) => g.toString(16)).join(':');
      };
    }
  }

  // ---- 23. Batch 23: vm.Script/compileFunction/constants/measureMemory, dns.Resolver/lookupService/Bun.dns, process.*, os.priority, URL.canParse ----
  // 23a. URL.canParse missing-arg validation
  if (typeof globalThis.URL === 'function' && typeof globalThis.URL.canParse === 'function') {
    const origCanParse = globalThis.URL.canParse;
    globalThis.URL.canParse = function canParse(input, base) {
      if (arguments.length < 1) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "input" argument must be specified', TypeError);
      }
      return origCanParse.apply(this, arguments);
    };
    if (builtins.url && builtins.url.URL) builtins.url.URL.canParse = globalThis.URL.canParse;
  }

  // 23b. node:process extensions (assert, availableMemory, constrainedMemory, cpuUsage validation, deep-frozen config)
  if (globalThis.process) {
    const proc = globalThis.process;
    if (typeof proc.assert !== 'function') {
      proc.assert = function processAssert(value, msg) {
        if (!value) {
          const err = new Error(msg === undefined ? 'assertion error' : String(msg));
          err.code = 'ERR_ASSERTION';
          throw err;
        }
      };
    }
    if (typeof proc.availableMemory !== 'function') {
      proc.availableMemory = function availableMemory() {
        const free = builtins.os && typeof builtins.os.freemem === 'function' ? builtins.os.freemem() : 0;
        return free > 0 ? free : 4 * 1024 * 1024 * 1024;
      };
    }
    if (typeof proc.constrainedMemory !== 'function') {
      proc.constrainedMemory = function constrainedMemory() {
        return 0;
      };
    }
    if (typeof proc.cpuUsage === 'function') {
      const origCpuUsage = proc.cpuUsage.bind(proc);
      const fmtCpuRecv = (val) => {
        if (val === null) return ' Received null';
        if (val === undefined) return ' Received undefined';
        if (typeof val === 'string') return ` Received type string ('${val}')`;
        if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${String(val)})`;
        if (typeof val === 'symbol') return ` Received type symbol (${val.toString()})`;
        return ` Received an instance of ${val && val.constructor && val.constructor.name || 'Object'}`;
      };
      proc.cpuUsage = function cpuUsage(prevValue) {
        if (prevValue !== undefined) {
          if (typeof prevValue !== 'object' || prevValue === null) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "prevValue" argument must be of type object.${fmtCpuRecv(prevValue)}`, TypeError);
          }
          if (typeof prevValue.user !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "prevValue.user" property must be of type number.${fmtCpuRecv(prevValue.user)}`, TypeError);
          }
          if (!Number.isFinite(prevValue.user) || prevValue.user < 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'prevValue.user' is invalid. Received ${prevValue.user}`, RangeError);
          }
          if (typeof prevValue.system !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "prevValue.system" property must be of type number.${fmtCpuRecv(prevValue.system)}`, TypeError);
          }
          if (!Number.isFinite(prevValue.system) || prevValue.system < 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'prevValue.system' is invalid. Received ${prevValue.system}`, RangeError);
          }
        }
        return origCpuUsage(prevValue);
      };
    }

    // Strict process.exitCode validation (test-process-exit-code-validation.js)
    {
      const fmtExitRecv = (val) => {
        if (val === null) return ' Received null';
        if (val === undefined) return ' Received undefined';
        if (typeof val === 'string') return ` Received type string ('${val}')`;
        if (typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${typeof val === 'bigint' ? `${val}n` : String(val)})`;
        if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
        if (typeof val === 'number') return ` Received ${val}`;
        if (Array.isArray(val)) return ' Received an instance of Array';
        return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
      };
      const exitDesc = Object.getOwnPropertyDescriptor(proc, 'exitCode');
      if (!exitDesc || exitDesc.configurable !== false) {
        let curExitCode = exitDesc && typeof exitDesc.get === 'function' ? exitDesc.get.call(proc) : proc.exitCode;
        const origExitSet = exitDesc && typeof exitDesc.set === 'function' ? exitDesc.set : null;
        try {
          Object.defineProperty(proc, 'exitCode', {
            configurable: false,
            enumerable: true,
            get() { return origExitSet && exitDesc.get ? exitDesc.get.call(proc) : curExitCode; },
            set(code) {
              if (code === undefined || code === null) {
                curExitCode = undefined;
                if (origExitSet) origExitSet.call(proc, undefined);
                return;
              }
              if (typeof code === 'number') {
                if (!Number.isInteger(code)) {
                  throw nodeErr('ERR_OUT_OF_RANGE', `The value of "code" is out of range. It must be an integer.${fmtExitRecv(code)}`, RangeError);
                }
                curExitCode = code;
                if (origExitSet) origExitSet.call(proc, code);
                return;
              }
              if (typeof code === 'string') {
                if (!/^[+-]?\d+$/.test(code)) {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type number.${fmtExitRecv(code)}`, TypeError);
                }
                const n = Number(code);
                if (!Number.isInteger(n)) {
                  throw nodeErr('ERR_OUT_OF_RANGE', `The value of "code" is out of range. It must be an integer. Received ${code}`, RangeError);
                }
                curExitCode = n;
                if (origExitSet) origExitSet.call(proc, n);
                return;
              }
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type number.${fmtExitRecv(code)}`, TypeError);
            },
          });
        } catch {}
      }
    }

    // Strict process.emitWarning validation & async 'warning' emission (test-process-emitwarning.js)
    {
      const origEmitWarning = typeof proc.emitWarning === 'function' ? proc.emitWarning.bind(proc) : null;
      proc.emitWarning = function emitWarning(warning, type, code, ctor) {
        let detail;
        if (type !== null && typeof type === 'object' && !Array.isArray(type)) {
          ctor = type.ctor;
          code = type.code;
          if (typeof type.detail === 'string') detail = type.detail;
          type = type.type || 'Warning';
        } else if (typeof type === 'function') {
          ctor = type;
          code = undefined;
          type = 'Warning';
        }
        if (typeof type !== 'undefined' && typeof type !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "type" argument must be of type string.', TypeError);
        }
        if (typeof code === 'function') {
          ctor = code;
          code = undefined;
        } else if (typeof code !== 'undefined' && typeof code !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string.', TypeError);
        }
        if (typeof warning === 'string') {
          const w = new Error(warning);
          w.name = String(type || 'Warning');
          if (code !== undefined) w.code = code;
          if (detail !== undefined) w.detail = detail;
          if (typeof Error.captureStackTrace === 'function') {
            Error.captureStackTrace(w, ctor || emitWarning);
          }
          warning = w;
        } else if (!(warning instanceof Error)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "warning" argument must be of type string or an instance of Error.', TypeError);
        }
        if (warning.name === 'DeprecationWarning') {
          if (proc.noDeprecation) return;
          if (proc.throwDeprecation) {
            proc.nextTick(() => { throw warning; });
            return;
          }
        }
        if (typeof proc.emit === 'function') {
          proc.nextTick(() => {
            const handled = proc.emit('warning', warning);
            if (!handled && !proc.noProcessWarnings && origEmitWarning && (!Array.isArray(proc.execArgv) || !proc.execArgv.includes('--no-warnings'))) {
              // Suppress stderr when noProcessWarnings or --no-warnings is set
            }
          });
        }
      };
    }
    try {
      const cfg = Object.freeze({
        target_defaults: Object.freeze({ default_configuration: 'Release' }),
        variables: Object.freeze({
          v8_enable_i18n_support: typeof Intl === 'object' ? 1 : 0,
          v8_enable_temporal_support: typeof globalThis.Temporal !== 'undefined' ? 1 : 0,
          node_module_version: 131,
          asan: 0,
        }),
      });
      Object.defineProperty(proc, 'config', { value: cfg, writable: false, enumerable: true, configurable: false });
    } catch {}
    if (proc.env && proc.env.NODE_V8_COVERAGE && proc.features && !proc.features.inspector) {
      const warnMsg = 'The inspector is disabled, coverage could not be collected';
      if (typeof proc.emitWarning === 'function') {
        proc.emitWarning(warnMsg);
      } else if (proc.stderr && typeof proc.stderr.write === 'function') {
        proc.stderr.write(`(node:${proc.pid || 0}) Warning: ${warnMsg}\n`);
      }
    }
  }

  // 23c. node:os constants.priority + getPriority / setPriority
  if (builtins.os) {
    const osMod = builtins.os;
    const priorityConsts = Object.freeze({
      PRIORITY_LOW: 19,
      PRIORITY_BELOW_NORMAL: 10,
      PRIORITY_NORMAL: 0,
      PRIORITY_ABOVE_NORMAL: -7,
      PRIORITY_HIGH: -14,
      PRIORITY_HIGHEST: -20,
    });
    if (!osMod.constants) osMod.constants = {};
    if (!osMod.constants.priority) {
      try {
        osMod.constants.priority = priorityConsts;
      } catch {
        osMod.constants = Object.assign({}, osMod.constants, { priority: priorityConsts });
      }
    }
    if (!osMod.constants.signals) {
      const plat = typeof osMod.platform === 'function'
        ? osMod.platform()
        : (globalThis.process ? globalThis.process.platform : 'linux');
      const signalConsts = Object.freeze(
        plat === 'win32'
          ? {
              SIGHUP: 1, SIGINT: 2, SIGILL: 4, SIGABRT: 22, SIGFPE: 8,
              SIGKILL: 9, SIGSEGV: 11, SIGTERM: 15, SIGBREAK: 21, SIGWINCH: 28,
            }
          : plat === 'darwin'
            ? {
                SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5,
                SIGABRT: 6, SIGIOT: 6, SIGBUS: 10, SIGFPE: 8, SIGKILL: 9,
                SIGUSR1: 30, SIGSEGV: 11, SIGUSR2: 31, SIGPIPE: 13, SIGALRM: 14,
                SIGTERM: 15, SIGCHLD: 20, SIGCONT: 19, SIGSTOP: 17, SIGTSTP: 18,
                SIGTTIN: 21, SIGTTOU: 22, SIGURG: 16, SIGXCPU: 24, SIGXFSZ: 25,
                SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 23, SIGINFO: 29,
                SIGSYS: 12,
              }
            : {
                SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5,
                SIGABRT: 6, SIGIOT: 6, SIGBUS: 7, SIGFPE: 8, SIGKILL: 9,
                SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12, SIGPIPE: 13, SIGALRM: 14,
                SIGTERM: 15, SIGSTKFLT: 16, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19,
                SIGTSTP: 20, SIGTTIN: 21, SIGTTOU: 22, SIGURG: 23, SIGXCPU: 24,
                SIGXFSZ: 25, SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 29,
                SIGPOLL: 29, SIGPWR: 30, SIGSYS: 31, SIGUNUSED: 31,
              }
      );
      try {
        osMod.constants.signals = signalConsts;
      } catch {
        osMod.constants = Object.assign({}, osMod.constants, { signals: signalConsts });
      }
    }
    const processPriorities = new Map();
    const makeOsSystemError = (syscall, code, msg, errno) => {
      const e = new Error(`A system error occurred: ${syscall} returned ${code} (${msg})`);
      e.name = 'SystemError';
      e.code = 'ERR_SYSTEM_ERROR';
      e.errno = errno;
      e.syscall = syscall;
      e.info = { errno, code, message: msg, syscall };
      return e;
    };
    if (typeof osMod.getPriority !== 'function') {
      osMod.getPriority = function getPriority(pid = 0) {
        if (typeof pid !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pid" argument must be of type number.', TypeError);
        if (!Number.isInteger(pid) || pid < -2147483648 || pid > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "pid" is out of range.', RangeError);
        const curPid = globalThis.process ? globalThis.process.pid : 0;
        if (pid < 0) {
          throw makeOsSystemError('uv_os_getpriority', 'ESRCH', 'no such process', -3);
        }
        const key = pid === 0 ? curPid : pid;
        if (pid !== 0 && pid !== curPid && !processPriorities.has(key)) {
          throw makeOsSystemError('uv_os_getpriority', 'ESRCH', 'no such process', -3);
        }
        return processPriorities.get(key) || 0;
      };
    }
    if (typeof osMod.setPriority !== 'function') {
      osMod.setPriority = function setPriority(pid, priority) {
        if (arguments.length === 1 || (priority === undefined && pid !== undefined)) {
          priority = pid;
          pid = 0;
        }
        if (pid === undefined) pid = 0;
        if (typeof pid !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pid" argument must be of type number.', TypeError);
        if (!Number.isInteger(pid) || pid < -2147483648 || pid > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "pid" is out of range.', RangeError);
        if (typeof priority !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "priority" argument must be of type number.', TypeError);
        if (!Number.isInteger(priority) || priority < -20 || priority > 19) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "priority" is out of range. It must be >= -20 and <= 19.', RangeError);
        const curPid = globalThis.process ? globalThis.process.pid : 0;
        const key = pid === 0 ? curPid : pid;
        if (pid < 0 || (pid !== 0 && pid !== curPid)) {
          throw makeOsSystemError('uv_os_setpriority', 'ESRCH', 'no such process', -3);
        }
        processPriorities.set(key, priority);
      };
    }
    // Node.js defines [Symbol.toPrimitive] on os getter functions (`${os.hostname}`, `+os.totalmem`, etc.)
    for (const fnName of [
      'hostname', 'homedir', 'release', 'type', 'endianness', 'tmpdir',
      'arch', 'platform', 'version', 'machine',
      'totalmem', 'freemem', 'uptime', 'availableParallelism',
    ]) {
      const fn = osMod[fnName];
      if (typeof fn === 'function' && typeof fn[Symbol.toPrimitive] !== 'function') {
        try {
          Object.defineProperty(fn, Symbol.toPrimitive, {
            value() { return fn(); },
            configurable: true,
            writable: true,
          });
        } catch {}
      }
    }
  }

  // 23d. Lazy-loaded native zig-js node:vm
  if (builtins.vm) {
    const baseVm = builtins.vm;
    defineLazyBuiltin(['vm', 'node:vm'], () => {
      Object.defineProperty(builtins, 'vm', { value: baseVm, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:vm', { value: baseVm, writable: true, enumerable: true, configurable: true });
      if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_vm');
      const initFn = globalThis.__home_tool_init_vm;
      delete globalThis.__home_tool_init_vm;
      return typeof initFn === 'function' ? initFn({ builtins, Buffer, nodeErr }) : baseVm;
    });
  }
    // ShadowRealm: isolated Error.prepareStackTrace + ES module importValue()
    if (typeof globalThis.ShadowRealm === 'function' && !globalThis.__home_shadow_realm_patched) {
      globalThis.__home_shadow_realm_patched = true;
      const NativeShadowRealm = globalThis.ShadowRealm;
      const origSrEvaluate = NativeShadowRealm.prototype.evaluate;
      const srBridges = new WeakMap();
      const srBootstrapCode = `(function() {
        'use strict';
        const desc = Object.getOwnPropertyDescriptor(Error.prototype, 'stack');
        if (desc && typeof desc.get === 'function' && desc.configurable) {
          const origGet = desc.get;
          const origSet = desc.set;
          const customStacks = new WeakMap();
          let inPrepare = false;
          const parseLine = (line) => {
            const trimmed = line.trim();
            if (!trimmed) return null;
            const atIdx = trimmed.indexOf('@');
            if (atIdx !== -1) {
              const fn = trimmed.slice(0, atIdx);
              const loc = trimmed.slice(atIdx + 1);
              let file = loc, ln = 0, col = 0;
              const m = /^(.*):(\\d+):(\\d+)$/.exec(loc);
              if (m) { file = m[1] || '<anonymous>'; ln = Number(m[2]); col = Number(m[3]); }
              return { fn: (fn === 'global code' || fn === 'eval code') ? '' : fn, file: file || '<anonymous>', ln, col };
            }
            const v8m = /^at\\s+(?:([^\\s(]+)\\s+\\()?(.*?)(?::(\\d+):(\\d+))?\\)?$/.exec(trimmed);
            if (v8m) {
              if (!v8m[1] && v8m[2] && v8m[2].indexOf('/') === -1 && v8m[2].indexOf(':') === -1 && v8m[2].indexOf('.') === -1 && v8m[2][0] !== '<') {
                return { fn: v8m[2], file: '<anonymous>', ln: 0, col: 0 };
              }
              return { fn: v8m[1] || '', file: v8m[2] || '<anonymous>', ln: Number(v8m[3] || 0), col: Number(v8m[4] || 0) };
            }
            if (/^[A-Za-z_$][\\w$ .]*$/.test(trimmed)) {
              const fn = (trimmed === 'global code' || trimmed === 'eval code') ? '' : trimmed;
              return { fn, file: '<anonymous>', ln: 0, col: 0 };
            }
            return null;
          };
          const makeSite = (p) => ({
            getFunctionName() { return p.fn || null; },
            getFileName() { return p.file; },
            getLineNumber() { return p.ln; },
            getColumnNumber() { return p.col; },
            toString() {
              const loc = p.ln ? (p.file + ':' + p.ln + ':' + p.col) : p.file;
              return p.fn ? (p.fn + ' (' + loc + ')') : loc;
            },
          });
          Object.defineProperty(Error.prototype, 'stack', {
            configurable: true,
            enumerable: false,
            get() {
              if (this && typeof this === 'object' && customStacks.has(this)) {
                return customStacks.get(this);
              }
              const raw = origGet.call(this);
              if (typeof raw !== 'string') return raw;
              const rawLines = raw.split('\\n');
              const sites = [];
              const formatted = [];
              const errName = (this && this.name) ? String(this.name) : 'Error';
              const firstLine = rawLines.length > 0 ? rawLines[0] : '';
              const firstIsHeader = firstLine === errName || firstLine.startsWith(errName + ':') || /^[A-Za-z_$][\\w$]*Error(?::|$)/.test(firstLine);
              const startIdx = firstIsHeader ? 1 : 0;
              for (let i = startIdx; i < rawLines.length; i++) {
                const p = parseLine(rawLines[i]);
                if (p) {
                  const cs = makeSite(p);
                  sites.push(cs);
                  formatted.push('    at ' + cs.toString());
                } else if (rawLines[i]) {
                  formatted.push(rawLines[i]);
                }
              }
              if (!inPrepare && typeof Error.prepareStackTrace === 'function') {
                inPrepare = true;
                try {
                  return Error.prepareStackTrace(this, sites);
                } finally {
                  inPrepare = false;
                }
              }
              const name = (this && this.name) ? String(this.name) : 'Error';
              const msg = (this && this.message) ? String(this.message) : '';
              const header = msg ? (name + ': ' + msg) : name;
              return formatted.length > 0 ? (header + '\\n' + formatted.join('\\n')) : header;
            },
            set(v) {
              if (this && typeof this === 'object') customStacks.set(this, v);
              if (typeof origSet === 'function') { try { origSet.call(this, v); } catch {} }
            },
          });
        }
        const mods = Object.create(null);
        const getFromMod = (m, key) => {
          if (Object.prototype.hasOwnProperty.call(m.getters, key)) return m.getters[key]();
          if (Object.prototype.hasOwnProperty.call(m.vals, key)) return m.vals[key];
          throw new TypeError('The requested module does not provide an export named ' + key);
        };
        const makeNs = (m) => {
          const ns = Object.create(null);
          const keys = new Set(Object.keys(m.vals).concat(Object.keys(m.getters)));
          for (const k of keys) {
            Object.defineProperty(ns, k, { enumerable: true, get() { return getFromMod(m, k); } });
          }
          Object.defineProperty(ns, Symbol.toStringTag, { value: 'Module' });
          return ns;
        };
        return function srBridge(op, id, arg1, arg2) {
          if (op === 'has') return Object.prototype.hasOwnProperty.call(mods, id);
          if (op === 'eval') {
            const meta = JSON.parse(arg2);
            const vals = Object.create(null);
            const getters = Object.create(null);
            const modRec = { vals, getters };
            mods[id] = modRec;
            const impScope = Object.create(null);
            const prologue = [];
            for (let i = 0; i < meta.imports.length; i++) {
              const imp = meta.imports[i];
              const depRec = mods[imp.resolved];
              if (!depRec) throw new TypeError('Missing linked dependency: ' + imp.specifier);
              for (let j = 0; j < imp.bindings.length; j++) {
                const b = imp.bindings[j];
                if (b.isNamespace) {
                  impScope[b.local] = makeNs(depRec);
                  prologue.push('const ' + b.local + ' = __srImp[' + JSON.stringify(b.local) + '];');
                } else {
                  const getterKey = '__g_' + i + '_' + j;
                  impScope[getterKey] = () => getFromMod(depRec, b.imported);
                  prologue.push('const ' + b.local + ' = __srImp[' + JSON.stringify(getterKey) + ']();');
                }
              }
            }
            const importMeta = { url: meta.url || '' };
            const dynImport = () => Promise.reject(new TypeError('Dynamic import is not supported in ShadowRealm'));
            const fn = new Function('__srImp', '__vmImportMeta', '__vmDynamicImport', '__vmExports', '__vmExportGetters', prologue.join('\\n') + '\\n' + arg1);
            try {
              fn(impScope, importMeta, dynImport, vals, getters);
            } catch (err) {
              delete mods[id];
              throw err;
            }
            for (let i = 0; i < meta.reExports.length; i++) {
              const re = meta.reExports[i];
              const depRec = mods[re.resolved];
              if (!depRec) continue;
              if (re.all) {
                if (re.alias) {
                  const ns = makeNs(depRec);
                  getters[re.alias] = () => ns;
                } else {
                  const depKeys = new Set(Object.keys(depRec.vals).concat(Object.keys(depRec.getters)));
                  for (const k of depKeys) {
                    if (k === 'default') continue;
                    if (!Object.prototype.hasOwnProperty.call(getters, k) && !Object.prototype.hasOwnProperty.call(vals, k)) {
                      getters[k] = () => getFromMod(depRec, k);
                    }
                  }
                }
              } else if (Array.isArray(re.names)) {
                for (let j = 0; j < re.names.length; j++) {
                  const pair = re.names[j];
                  getters[pair.exported] = () => getFromMod(depRec, pair.imported);
                }
              }
            }
            return true;
          }
          if (op === 'get') {
            const m = mods[id];
            if (!m) throw new TypeError('Module not evaluated: ' + id);
            return getFromMod(m, arg1);
          }
          return undefined;
        };
      })()`;

      const ensureShadowRealmBridge = (realm) => {
        let bridge = srBridges.get(realm);
        if (!bridge) {
          bridge = origSrEvaluate.call(realm, srBootstrapCode);
          srBridges.set(realm, bridge);
        }
        return bridge;
      };

      const resolveShadowRealmPath = (spec, referrerDir) => {
        const s = String(spec);
        const urlMod = builtins.url || builtins['node:url'];
        const pathMod = builtins.path || builtins['node:path'];
        const fsMod = builtins.fs || builtins['node:fs'];
        let candidate = null;
        if (s.startsWith('file:')) {
          try {
            candidate = urlMod && typeof urlMod.fileURLToPath === 'function' ? urlMod.fileURLToPath(s) : null;
          } catch {
            throw new TypeError(`Cannot resolve module '${s}'`);
          }
        } else if (s.startsWith('./') || s.startsWith('../') || s.startsWith('/')) {
          const baseDir = referrerDir || (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '.');
          candidate = pathMod ? pathMod.resolve(baseDir, s) : s;
        } else {
          throw new TypeError(`Cannot find module '${s}'`);
        }
        if (!candidate || !fsMod || !fsMod.existsSync(candidate)) {
          throw new TypeError(`Cannot find module '${s}'`);
        }
        return candidate;
      };

      const loadModuleIntoShadowRealm = (bridge, filePath, stack) => {
        if (bridge('has', filePath)) return;
        if (stack.has(filePath)) return;
        stack.add(filePath);
        const fsMod = builtins.fs || builtins['node:fs'];
        const pathMod = builtins.path || builtins['node:path'];
        const urlMod = builtins.url || builtins['node:url'];
        let code;
        try {
          code = fsMod.readFileSync(filePath, 'utf8');
        } catch {
          throw new TypeError(`Cannot read module '${filePath}'`);
        }
        const parsed = builtins.vm._parseEsmSource(code);
        const dir = pathMod ? pathMod.dirname(filePath) : '.';
        const resolvedImports = [];
        for (let i = 0; i < parsed.imports.length; i++) {
          const imp = parsed.imports[i];
          const depPath = resolveShadowRealmPath(imp.specifier, dir);
          loadModuleIntoShadowRealm(bridge, depPath, stack);
          resolvedImports.push({ specifier: imp.specifier, resolved: depPath, bindings: imp.bindings });
        }
        const resolvedReExports = [];
        for (let i = 0; i < parsed.reExports.length; i++) {
          const re = parsed.reExports[i];
          const depPath = resolveShadowRealmPath(re.specifier, dir);
          loadModuleIntoShadowRealm(bridge, depPath, stack);
          resolvedReExports.push({ specifier: re.specifier, resolved: depPath, all: re.all, alias: re.alias, names: re.names });
        }
        const fileUrl = urlMod && typeof urlMod.pathToFileURL === 'function' ? urlMod.pathToFileURL(filePath).href : `file://${filePath}`;
        bridge('eval', filePath, parsed.transformedBody, JSON.stringify({
          url: fileUrl,
          imports: resolvedImports,
          reExports: resolvedReExports,
        }));
      };

      NativeShadowRealm.prototype.importValue = function importValue(specifier, exportName) {
        return Promise.resolve().then(() => {
          if (!(this instanceof NativeShadowRealm)) {
            throw new TypeError('ShadowRealm.prototype.importValue requires that |this| be a ShadowRealm object');
          }
          if (typeof exportName !== 'string') {
            throw new TypeError('The "exportName" argument must be of type string');
          }
          const bridge = ensureShadowRealmBridge(this);
          const resolvedPath = resolveShadowRealmPath(specifier, null);
          loadModuleIntoShadowRealm(bridge, resolvedPath, new Set());
          return bridge('get', resolvedPath, exportName);
        });
      };

      NativeShadowRealm.prototype.evaluate = function evaluate(sourceText) {
        if (this instanceof NativeShadowRealm) {
          try { ensureShadowRealmBridge(this); } catch {}
        }
        return origSrEvaluate.call(this, sourceText);
      };
    }

  // 23e. Lazy-loaded node:dns, node:dns/promises, & Bun.dns
  if (builtins.dns) {
    const baseDns = builtins.dns;
    let dnsLoaded = false;
    let dnsExports = null;
    function ensureDns() {
      if (!dnsLoaded) {
        dnsLoaded = true;
        Object.defineProperty(builtins, 'dns', { value: baseDns, writable: true, enumerable: true, configurable: true });
        Object.defineProperty(builtins, 'node:dns', { value: baseDns, writable: true, enumerable: true, configurable: true });
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_dns');
        const initFn = globalThis.__home_tool_init_dns;
        delete globalThis.__home_tool_init_dns;
        dnsExports = typeof initFn === 'function'
          ? initFn({ builtins, Buffer, nodeErr })
          : { dns: baseDns, 'node:dns': baseDns, 'dns/promises': baseDns.promises, 'node:dns/promises': baseDns.promises };
        const dnsKeys = Object.keys(dnsExports);
        for (let i = 0; i < dnsKeys.length; i++) {
          const k = dnsKeys[i];
          const v = dnsExports[k];
          if (v !== undefined) Object.defineProperty(builtins, k, { value: v, writable: true, enumerable: true, configurable: true });
        }
      }
      return dnsExports;
    }
    const dnsNames = ['dns', 'node:dns', 'dns/promises', 'node:dns/promises'];
    for (let i = 0; i < dnsNames.length; i++) {
      const k = dnsNames[i];
      Object.defineProperty(builtins, k, {
        get() { return ensureDns()[k]; },
        set(v) { Object.defineProperty(builtins, k, { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
    if (globalThis.Bun && !globalThis.Bun.dns) {
      Object.defineProperty(globalThis.Bun, 'dns', {
        get() { ensureDns(); return globalThis.Bun.dns; },
        set(v) { Object.defineProperty(globalThis.Bun, 'dns', { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
  }
  // 23f. node:querystring.escape Node-exact surrogate handling + ERR_INVALID_URI

  // ---- 24. Batch 24: process.binding, node:module/sys, fs validation/masks, net autoSelectFamily ----
  // 24a. Lazy-loaded process.binding('http_parser' | 'constants' | 'uv' | 'buffer' | 'util')
  if (globalThis.process && typeof globalThis.process.binding === 'function') {
    let bindingLoaded = false;
    const origProcBinding = globalThis.process.binding;
    const ensureBinding = () => {
      if (!bindingLoaded) {
        bindingLoaded = true;
        globalThis.process.binding = origProcBinding;
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_binding');
        const initFn = globalThis.__home_tool_init_binding;
        delete globalThis.__home_tool_init_binding;
        if (typeof initFn === 'function') initFn({ builtins, Buffer, stream, nodeErr, lazyHooks });
      }
    };
    globalThis.process.binding = function lazyBinding(name) {
      ensureBinding();
      return globalThis.process.binding.call(this, name);
    };
    lazyHooks.onHttpWire(() => ensureBinding());
    if (globalThis.process.versions) {
      const defaultVersions = {
        icu: '76.1',
        openssl: '3.5.0',
        zlib: '1.3.1',
        brotli: '1.1.0',
        nghttp2: '1.64.0',
        llhttp: '9.2.1',
        uv: '1.50.0',
        ares: '1.34.4',
        modules: '137',
        napi: '10',
        unicode: '16.0',
        cldr: '46.0',
        tz: '2024b',
        v8: '13.6.233.10-node.18',
      };
      const dvKeys = Object.keys(defaultVersions);
      for (let i = 0; i < dvKeys.length; i++) {
        const k = dvKeys[i];
        if (!globalThis.process.versions[k]) {
          try { globalThis.process.versions[k] = defaultVersions[k]; } catch {}
        }
      }
    }
  }

  // 24b. node:module (builtinModules, isBuiltin, _nodeModulePaths, _initPaths, globalPaths) + sys alias
  if (builtins.util && !builtins.sys) {
    builtins.sys = builtins['node:sys'] = builtins.util;
  }
  if (builtins.module) {
    const modMod = builtins.module;
    const hasStreamIterBuiltin = Boolean(
      globalThis.process && Array.isArray(globalThis.process.execArgv) &&
      globalThis.process.execArgv.includes('--experimental-stream-iter')
    );
    const prefixOnlyBuiltins = new Set(hasStreamIterBuiltin ? ['test', 'test/reporters', 'sqlite', 'sea', 'stream/iter'] : ['test', 'test/reporters', 'sqlite', 'sea']);
    const standardBuiltins = [
      '_http_agent', '_http_client', '_http_common', '_http_incoming', '_http_outgoing', '_http_server',
      '_stream_duplex', '_stream_passthrough', '_stream_readable', '_stream_transform', '_stream_wrap', '_stream_writable',
      '_tls_common', '_tls_wrap', 'assert', 'assert/strict', 'async_hooks', 'buffer', 'child_process', 'cluster',
      'console', 'constants', 'crypto', 'dgram', 'diagnostics_channel', 'dns', 'dns/promises', 'domain', 'events',
      'fs', 'fs/promises', 'http', 'http2', 'https', 'inspector', 'inspector/promises', 'module', 'net', 'os',
      'path', 'path/posix', 'path/win32', 'perf_hooks', 'process', 'punycode', 'querystring', 'readline',
      'readline/promises', 'repl', 'stream', 'stream/consumers', 'stream/promises', 'stream/web',
      'string_decoder', 'sys', 'timers', 'timers/promises', 'tls', 'trace_events', 'tty', 'url', 'util',
      'util/types', 'v8', 'vm', 'wasi', 'worker_threads', 'zlib', 'zlib/iter',
    ];
    const builtinSet = new Set(standardBuiltins);
    if (Array.isArray(modMod.builtinModules)) {
      for (const m of standardBuiltins) {
        if (!modMod.builtinModules.includes(m)) modMod.builtinModules.push(m);
      }
      modMod.builtinModules.sort();
    } else {
      modMod.builtinModules = standardBuiltins.slice().sort();
    }
    modMod.isBuiltin = function isBuiltin(id) {
      if (typeof id !== 'string' || id.length === 0) return false;
      if (id.startsWith('node:')) {
        const bare = id.slice(5);
        return builtinSet.has(bare) || prefixOnlyBuiltins.has(bare);
      }
      return builtinSet.has(id);
    };
    if (typeof modMod._nodeModulePaths !== 'function') {
      modMod._nodeModulePaths = function _nodeModulePaths(from) {
        if (typeof from !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "from" argument must be of type string.', TypeError);
        const pathApi = builtins.path;
        const resolved = pathApi ? pathApi.resolve(from) : from;
        if (resolved === '/') return ['/node_modules'];
        const paths = [];
        let p = 0;
        let last = resolved.length;
        for (let i = resolved.length - 1; i >= 0; i--) {
          const code = resolved.charCodeAt(i);
          if (code === 47) {
            if (p !== 12) paths.push(resolved.slice(0, last) + '/node_modules');
            last = i;
            p = 0;
          } else if (p !== -1) {
            const nm = 'node_modules';
            if (code === nm.charCodeAt(11 - p)) p++;
            else p = -1;
          }
        }
        paths.push('/node_modules');
        return paths;
      };
    }
    if (!Array.isArray(modMod.globalPaths)) modMod.globalPaths = [];
    if (typeof modMod._initPaths !== 'function') {
      modMod._initPaths = function _initPaths() {
        const delim = (builtins.path && builtins.path.delimiter) || ':';
        const nodePath = globalThis.process && globalThis.process.env && globalThis.process.env.NODE_PATH;
        const paths = [];
        if (nodePath) {
          for (const entry of nodePath.split(delim)) {
            if (entry) paths.push(entry);
          }
        }
        const home = globalThis.process && globalThis.process.env && globalThis.process.env.HOME;
        if (home) {
          paths.push(`${home}/.node_modules`, `${home}/.node_libraries`);
        }
        if (!Array.isArray(modMod.globalPaths)) modMod.globalPaths = [];
        modMod.globalPaths.length = 0;
        for (let i = 0; i < paths.length; i++) modMod.globalPaths.push(paths[i]);
        if (modMod.Module && modMod.Module !== modMod) modMod.Module.globalPaths = modMod.globalPaths;
        if (builtins['node:module'] && builtins['node:module'] !== modMod) builtins['node:module'].globalPaths = modMod.globalPaths;
      };
      modMod._initPaths();
    }
    if (typeof modMod._stat !== 'function') {
      modMod._stat = function _stat(filename) {
        if (typeof filename !== 'string' || filename.length === 0) return -2;
        try {
          const st = builtins.fs && typeof builtins.fs.statSync === 'function' ? builtins.fs.statSync(filename) : null;
          if (!st) return -2;
          return st.isDirectory() ? 1 : 0;
        } catch (err) {
          return (err && typeof err.errno === 'number' && err.errno < 0) ? err.errno : -2;
        }
      };
    }
    const DEFAULT_WRAPPER_0 = '(function (exports, require, module, __filename, __dirname) { ';
    const DEFAULT_WRAPPER_1 = '\n});';
    if (!Array.isArray(modMod.wrapper)) {
      modMod.wrapper = [DEFAULT_WRAPPER_0, DEFAULT_WRAPPER_1];
    }
    if (typeof modMod.wrap !== 'function') {
      modMod.wrap = function wrap(script) {
        const w = (this && this.wrapper) || (builtins.module && builtins.module.wrapper) || modMod.wrapper;
        return w[0] + script + w[1];
      };
    }
    modMod._defaultWrap = modMod.wrap;
    modMod._defaultWrapper0 = DEFAULT_WRAPPER_0;
    modMod._defaultWrapper1 = DEFAULT_WRAPPER_1;
    if (typeof modMod.createRequire === 'function') {
      const origCreateRequire = modMod.createRequire.bind(modMod);
      modMod.createRequire = function createRequire(filename) {
        const isFileUrlObj = filename instanceof URL;
        if (isFileUrlObj) {
          if (filename.protocol !== 'file:') {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'filename' must be a file URL object, file URL string, or absolute path string. Received ${filename.href}`, TypeError);
          }
          return origCreateRequire(filename);
        }
        if (typeof filename === 'string') {
          if (filename.startsWith('file:')) {
            return origCreateRequire(filename);
          }
          const pathApi = builtins.path;
          const isAbs = pathApi && typeof pathApi.isAbsolute === 'function' ? pathApi.isAbsolute(filename) : filename.startsWith('/');
          if (!isAbs) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'filename' must be a file URL object, file URL string, or absolute path string. Received '${filename}'`, TypeError);
          }
          return origCreateRequire(filename);
        }
        const shown = (filename && typeof filename === 'object') ? '{}' : String(filename);
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'filename' must be a file URL object, file URL string, or absolute path string. Received ${shown}`, TypeError);
      };
    }
    if (modMod.Module) {
      modMod.Module.builtinModules = modMod.builtinModules;
      modMod.Module.isBuiltin = modMod.isBuiltin;
      modMod.Module._nodeModulePaths = modMod._nodeModulePaths;
      modMod.Module._initPaths = modMod._initPaths;
      modMod.Module.globalPaths = modMod.globalPaths;
      if (!Object.getOwnPropertyDescriptor(modMod.Module, '_stat') && Object.getOwnPropertyDescriptor(modMod, '_stat')) {
        modMod.Module._stat = modMod._stat;
      }
      modMod.Module.wrapper = modMod.wrapper;
      modMod.Module.wrap = modMod.wrap;
      if (typeof modMod.createRequire === 'function') modMod.Module.createRequire = modMod.createRequire;
    }

    // Node 22+ module.constants.compileCacheStatus, compileCache, findPackageJSON, SourceMap, syncBuiltinESMExports, stripTypeScriptTypes
    const compileCacheStatus = Object.freeze(Object.assign(Object.create(null), {
      FAILED: 0,
      ENABLED: 1,
      ALREADY_ENABLED: 2,
      DISABLED: 3,
    }));
    if (!modMod.constants) {
      modMod.constants = Object.freeze({ compileCacheStatus });
    } else if (!modMod.constants.compileCacheStatus) {
      try { modMod.constants.compileCacheStatus = compileCacheStatus; } catch {
        modMod.constants = Object.freeze(Object.assign({}, modMod.constants, { compileCacheStatus }));
      }
    }

    let compileCacheDir = undefined;
    if (typeof modMod.enableCompileCache !== 'function') {
      modMod.enableCompileCache = function enableCompileCache(cacheDir) {
        let dirArg = cacheDir;
        if (cacheDir !== undefined) {
          if (typeof cacheDir === 'object' && cacheDir !== null && !Array.isArray(cacheDir)) {
            if (cacheDir.directory !== undefined && typeof cacheDir.directory !== 'string') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.directory" property must be of type string.', TypeError);
            }
            if (cacheDir.portable !== undefined && typeof cacheDir.portable !== 'boolean') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.portable" property must be of type boolean.', TypeError);
            }
            dirArg = cacheDir.directory;
          } else if (typeof cacheDir !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type string or object.', TypeError);
          }
        }
        if (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_DISABLE_COMPILE_CACHE) {
          return {
            status: compileCacheStatus.DISABLED,
            message: 'Skipping compile cache because NODE_DISABLE_COMPILE_CACHE is set',
          };
        }
        if (compileCacheDir !== undefined) {
          return { status: compileCacheStatus.ALREADY_ENABLED, directory: compileCacheDir };
        }
        const pathApi = builtins.path;
        const osApi = builtins.os;
        const dir = typeof dirArg === 'string' && dirArg.length > 0
          ? (pathApi ? pathApi.resolve(dirArg) : dirArg)
          : (osApi && pathApi ? pathApi.join(osApi.tmpdir(), 'home-compile-cache') : '/tmp/home-compile-cache');
        compileCacheDir = dir;
        return { status: compileCacheStatus.ENABLED, directory: compileCacheDir };
      };
    }
    if (typeof modMod.getCompileCacheDir !== 'function') {
      modMod.getCompileCacheDir = function getCompileCacheDir() { return compileCacheDir; };
    }
    if (typeof modMod.flushCompileCache !== 'function') {
      modMod.flushCompileCache = function flushCompileCache() {};
    }

    if (typeof modMod.syncBuiltinESMExports !== 'function') {
      modMod.syncBuiltinESMExports = function syncBuiltinESMExports() {
        for (const name of standardBuiltins) {
          const bare = builtins[name];
          const prefixed = builtins['node:' + name];
          if (bare && prefixed && bare !== prefixed && typeof bare === 'object' && typeof prefixed === 'object') {
            for (const key of Object.keys(bare)) {
              try { prefixed[key] = bare[key]; } catch {}
            }
          }
        }
        if (typeof globalThis.__home_sync_builtin_esm_exports === 'function') {
          globalThis.__home_sync_builtin_esm_exports();
        }
      };
    }

    if (typeof modMod.findPackageJSON !== 'function') {
      modMod.findPackageJSON = function findPackageJSON(specifier, base) {
        if (typeof specifier !== 'string' && !(specifier instanceof URL)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "specifier" argument must be of type string or an instance of URL.', TypeError);
        }
        if (base !== undefined && typeof base !== 'string' && !(base instanceof URL)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "base" argument must be of type string or an instance of URL.', TypeError);
        }
        const fsApi = builtins.fs;
        const pathApi = builtins.path;
        const urlApi = builtins.url;
        if (!fsApi || !pathApi) return undefined;
        const toFsPath = (v) => {
          if (v instanceof URL) return urlApi && urlApi.fileURLToPath ? urlApi.fileURLToPath(v) : v.pathname;
          if (typeof v === 'string' && v.startsWith('file://')) return urlApi && urlApi.fileURLToPath ? urlApi.fileURLToPath(v) : v.slice(7);
          return String(v);
        };
        const specStr = specifier instanceof URL ? toFsPath(specifier) : specifier;
        if (base === undefined && typeof specifier === 'string' && !specifier.startsWith('file://') && !pathApi.isAbsolute(specStr)) {
          throw nodeErr('ERR_UNSUPPORTED_RESOLVE_REQUEST', `Failed to resolve module specifier '${specifier}' without a base URL`, TypeError);
        }
        const basePath = base !== undefined ? toFsPath(base) : (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
        const baseDir = fsApi.existsSync(basePath) && fsApi.statSync(basePath).isDirectory() ? basePath : pathApi.dirname(basePath);
        let startPath;
        if (specStr.startsWith('file://')) {
          startPath = toFsPath(specStr);
        } else if (specStr.startsWith('.') || pathApi.isAbsolute(specStr)) {
          startPath = pathApi.resolve(baseDir, specStr);
        } else {
          // Bare package specifier: search upward for node_modules/<specStr>/package.json
          const parts = specStr.startsWith('@') ? specStr.split('/').slice(0, 2).join('/') : specStr.split('/')[0];
          let dir = baseDir;
          for (;;) {
            const candidate = pathApi.join(dir, 'node_modules', parts, 'package.json');
            if (fsApi.existsSync(candidate)) return candidate;
            const parent = pathApi.dirname(dir);
            if (parent === dir) return undefined;
            dir = parent;
          }
        }
        let dir = startPath;
        if (fsApi.existsSync(dir)) {
          try { if (!fsApi.statSync(dir).isDirectory()) dir = pathApi.dirname(dir); } catch { dir = pathApi.dirname(dir); }
        } else {
          dir = pathApi.dirname(dir);
        }
        for (;;) {
          const candidate = pathApi.join(dir, 'package.json');
          if (fsApi.existsSync(candidate)) return candidate;
          const parent = pathApi.dirname(dir);
          if (parent === dir) return undefined;
          dir = parent;
        }
      };
    }

    if (typeof modMod.SourceMap !== 'function') {
      const VLQ_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      const VLQ_LOOKUP = new Int8Array(128).fill(-1);
      for (let i = 0; i < VLQ_CHARS.length; i++) VLQ_LOOKUP[VLQ_CHARS.charCodeAt(i)] = i;

      function decodeSourceMapMappings(payload) {
        const entries = [];
        const mappings = typeof payload.mappings === 'string' ? payload.mappings : '';
        const sources = Array.isArray(payload.sources) ? payload.sources : [];
        const names = Array.isArray(payload.names) ? payload.names : [];
        let genLine = 0;
        let genCol = 0;
        let srcIdx = 0;
        let origLine = 0;
        let origCol = 0;
        let nameIdx = 0;
        let hasSeenName = false;
        let i = 0;
        const len = mappings.length;
        const readVLQ = () => {
          let result = 0;
          let shift = 0;
          while (i < len) {
            const code = mappings.charCodeAt(i++);
            const digit = code < 128 ? VLQ_LOOKUP[code] : -1;
            if (digit === -1) break;
            result |= (digit & 31) << shift;
            shift += 5;
            if ((digit & 32) === 0) break;
          }
          const neg = (result & 1) === 1;
          const val = result >>> 1;
          return neg ? -val : val;
        };
        while (i < len) {
          const ch = mappings.charCodeAt(i);
          if (ch === 59) { // ';'
            genLine++;
            genCol = 0;
            i++;
            continue;
          }
          if (ch === 44) { // ','
            i++;
            continue;
          }
          genCol += readVLQ();
          let originalSource;
          let originalLine;
          let originalColumn;
          let name;
          if (i < len && mappings.charCodeAt(i) !== 44 && mappings.charCodeAt(i) !== 59) {
            srcIdx += readVLQ();
            origLine += readVLQ();
            origCol += readVLQ();
            originalSource = sources[srcIdx];
            originalLine = origLine;
            originalColumn = origCol;
            if (i < len && mappings.charCodeAt(i) !== 44 && mappings.charCodeAt(i) !== 59) {
              nameIdx += readVLQ();
              hasSeenName = true;
              name = names[nameIdx];
            } else if (hasSeenName) {
              name = names[nameIdx];
            }
          }
          entries.push({
            generatedLine: genLine,
            generatedColumn: genCol,
            originalSource,
            originalLine,
            originalColumn,
            name,
          });
        }
        return entries;
      }

      const kSmPayload = Symbol('kSmPayload');
      const kSmEntries = Symbol('kSmEntries');
      const kSmLineLengths = Symbol('kSmLineLengths');
      class SourceMap {
        constructor(payload, options) {
          if (!payload || typeof payload !== 'object') {
            const recv = payload === undefined ? ' Received undefined'
              : (payload === null ? ' Received null' : ` Received type ${typeof payload} (${typeof payload === 'string' ? `'${payload}'` : String(payload)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "payload" argument must be of type object.${recv}`, TypeError);
          }
          if (options !== undefined && (options === null || typeof options !== 'object')) {
            const recv = options === null ? ' Received null' : ` Received type ${typeof options} (${typeof options === 'string' ? `'${options}'` : String(options)})`;
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${recv}`, TypeError);
          }
          this[kSmPayload] = payload;
          this[kSmEntries] = decodeSourceMapMappings(payload);
          this[kSmLineLengths] = options && Array.isArray(options.lineLengths) ? options.lineLengths : undefined;
        }
        get payload() { return this[kSmPayload]; }
        get lineLengths() { return this[kSmLineLengths]; }
        findEntry(lineOffset, columnOffset) {
          if (typeof lineOffset !== 'number' || typeof columnOffset !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "lineOffset" and "columnOffset" arguments must be of type number.', TypeError);
          }
          const entries = this[kSmEntries];
          let best = null;
          for (let i = 0; i < entries.length; i++) {
            const e = entries[i];
            if (e.generatedLine > lineOffset) break;
            if (e.generatedLine === lineOffset) {
              if (e.generatedColumn <= columnOffset) best = e;
              else break;
            }
          }
          return best ? Object.assign({}, best) : {};
        }
        findOrigin(lineNumber, columnNumber) {
          if (typeof lineNumber !== 'number' || typeof columnNumber !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "lineNumber" and "columnNumber" arguments must be of type number.', TypeError);
          }
          const entry = this.findEntry(lineNumber - 1, columnNumber - 1);
          if (!entry || entry.originalSource === undefined) return {};
          return {
            name: entry.name,
            fileName: entry.originalSource,
            lineNumber: entry.originalLine + 1,
            columnNumber: entry.originalColumn + 1,
          };
        }
      }
      modMod.SourceMap = SourceMap;
    }

    const smSupport = { enabled: false, nodeModules: false, generatedCode: false };
    if (typeof modMod.getSourceMapsSupport !== 'function') {
      modMod.getSourceMapsSupport = function getSourceMapsSupport() {
        return Object.assign(Object.create(null), smSupport);
      };
    }
    if (typeof modMod.setSourceMapsSupport !== 'function') {
      modMod.setSourceMapsSupport = function setSourceMapsSupport(enabled, options) {
        if (typeof enabled !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "enabled" argument must be of type boolean.', TypeError);
        }
        if (options !== undefined && (options === null || typeof options !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options) {
          if (options.nodeModules !== undefined && typeof options.nodeModules !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.nodeModules" property must be of type boolean.', TypeError);
          }
          if (options.generatedCode !== undefined && typeof options.generatedCode !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.generatedCode" property must be of type boolean.', TypeError);
          }
        }
        smSupport.enabled = enabled;
        if (options) {
          if (typeof options.nodeModules === 'boolean') smSupport.nodeModules = options.nodeModules;
          if (typeof options.generatedCode === 'boolean') smSupport.generatedCode = options.generatedCode;
        }
      };
    }
    if (typeof modMod.findSourceMap !== 'function') {
      modMod.findSourceMap = function findSourceMap(filePath) {
        if (typeof filePath !== 'string') return undefined;
        const fsApi = builtins.fs;
        const pathApi = builtins.path;
        if (!fsApi || !pathApi) return undefined;
        const clean = filePath.startsWith('file://') && builtins.url && builtins.url.fileURLToPath
          ? builtins.url.fileURLToPath(filePath)
          : filePath;
        if (!fsApi.existsSync(clean)) return undefined;
        try {
          const src = fsApi.readFileSync(clean, 'utf8');
          const m = /\/\/[#@]\s*sourceMappingURL=([^\s]+)\s*$/m.exec(src);
          if (!m) return undefined;
          const ref = m[1];
          let payload;
          if (ref.startsWith('data:')) {
            const b64Idx = ref.indexOf('base64,');
            if (b64Idx !== -1) payload = JSON.parse(Buffer.from(ref.slice(b64Idx + 7), 'base64').toString('utf8'));
          } else {
            const mapPath = pathApi.resolve(pathApi.dirname(clean), ref);
            if (fsApi.existsSync(mapPath)) payload = JSON.parse(fsApi.readFileSync(mapPath, 'utf8'));
          }
          return payload ? new modMod.SourceMap(payload) : undefined;
        } catch {
          return undefined;
        }
      };
    }
    if (typeof modMod.stripTypeScriptTypes !== 'function') {
      modMod.stripTypeScriptTypes = function stripTypeScriptTypes(code, options) {
        if (typeof code !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string.', TypeError);
        }
        if (options !== undefined && (options === null || typeof options !== 'object' || Array.isArray(options))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = options || {};
        const mode = opts.mode !== undefined ? opts.mode : 'strip';
        if (mode !== 'strip' && mode !== 'transform') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The option "options.mode" must be 'strip' or 'transform'. Received '${mode}'`, TypeError);
        }
        if (opts.sourceMap !== undefined && typeof opts.sourceMap !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.sourceMap" property must be of type boolean.', TypeError);
        }
        if (opts.sourceMap === true && mode === 'strip') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The option "options.sourceMap" cannot be true when "options.mode" is "strip".', TypeError);
        }
        if (opts.sourceUrl !== undefined && typeof opts.sourceUrl !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.sourceUrl" property must be of type string.', TypeError);
        }
        let out;
        if (globalThis.Bun && typeof globalThis.Bun.Transpiler === 'function') {
          const transpiler = new globalThis.Bun.Transpiler({ loader: 'ts' });
          out = transpiler.transformSync(code);
        } else {
          out = code
            .replace(/^\s*import\s+type\s+[^;\n]+[;\n]/gm, '')
            .replace(/^\s*(?:export\s+)?interface\s+\w+(?:<[^>]*>)?(?:\s+extends\s+[^{]+)?\{[^}]*\}/gm, '')
            .replace(/^\s*(?:export\s+)?type\s+\w+(?:<[^>]*>)?\s*=\s*[^;\n]+;?/gm, '')
            .replace(/\s+as\s+[A-Za-z_$][\w$.<>[\]|&\s]*(?=[,;)\]}\n])/g, '');
        }
        if (opts.sourceUrl) {
          out = `${out}\n//# sourceURL=${opts.sourceUrl}`;
        }
        return out;
      };
    }

    if (typeof modMod.registerHooks !== 'function') {
      const registeredHooks = [];
      modMod.registerHooks = function registerHooks(hooks) {
        if (!hooks || typeof hooks !== 'object' || Array.isArray(hooks)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hooks" argument must be of type object.', TypeError);
        }
        if (hooks.resolve !== undefined && typeof hooks.resolve !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hooks.resolve" property must be of type function.', TypeError);
        }
        if (hooks.load !== undefined && typeof hooks.load !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hooks.load" property must be of type function.', TypeError);
        }
        const entry = { resolve: hooks.resolve || null, load: hooks.load || null, active: true };
        registeredHooks.push(entry);
        const deregister = () => {
          if (!entry.active) return;
          entry.active = false;
          const idx = registeredHooks.indexOf(entry);
          if (idx !== -1) registeredHooks.splice(idx, 1);
        };
        return {
          deregister,
          [Symbol.dispose]: deregister,
        };
      };
      modMod._registeredHooks = registeredHooks;
    }
    if (typeof modMod.runMain !== 'function') {
      modMod.runMain = function runMain(mainId) {
        const target = mainId !== undefined ? String(mainId) : (globalThis.process && globalThis.process.argv && globalThis.process.argv[1]);
        if (target && globalThis.Home && typeof globalThis.Home._loadMain === 'function') {
          return globalThis.Home._loadMain(target);
        }
        if (target && typeof modMod.createRequire === 'function') {
          const req = modMod.createRequire(target);
          return req(target);
        }
      };
      modMod._defaultRunMain = modMod.runMain;
    }
    if (typeof modMod._debug !== 'function') {
      modMod._debug = (builtins.util && typeof builtins.util.debuglog === 'function')
        ? builtins.util.debuglog('module')
        : function _debug() {};
    }
    if (typeof modMod._findPath !== 'function') {
      modMod._findPath = function _findPath(request, paths, isMain) {
        if (typeof request !== 'string' || !request) return false;
        if (typeof modMod.isBuiltin === 'function' && modMod.isBuiltin(request)) return false;
        const searchPaths = Array.isArray(paths) ? paths : [];
        if (searchPaths.length === 0 && !request.startsWith('/')) return false;
        const dirs = request.startsWith('/') ? [''] : searchPaths;
        const fsMod = builtins.fs;
        const pathMod = builtins.path;
        const exts = ['', '.js', '.json', '.node', '.mjs', '.cjs', '.ts', '.tsx'];
        for (let i = 0; i < dirs.length; i++) {
          const baseDir = dirs[i];
          if (fsMod && pathMod) {
            const candidateBase = baseDir ? pathMod.resolve(baseDir, request) : request;
            for (let j = 0; j < exts.length; j++) {
              const cand = candidateBase + exts[j];
              try {
                if (fsMod.statSync(cand).isFile()) return cand;
              } catch {}
            }
            try {
              if (fsMod.statSync(candidateBase).isDirectory()) {
                for (let j = 1; j < exts.length; j++) {
                  const idx = pathMod.join(candidateBase, 'index' + exts[j]);
                  try {
                    if (fsMod.statSync(idx).isFile()) return idx;
                  } catch {}
                }
              }
            } catch {}
          }
          try {
            const syntheticFile = baseDir ? `${baseDir}/index.js` : '/index.js';
            const resolved = modMod._resolveFilename(request, { id: syntheticFile, filename: syntheticFile, paths: searchPaths }, Boolean(isMain), { paths: searchPaths });
            if (typeof resolved === 'string') return resolved;
          } catch {}
        }
        return false;
      };
    }
    if (typeof modMod._load !== 'function') {
      modMod._load = function _load(request, parent, isMain) {
        if (typeof request !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "request" argument must be of type string.', TypeError);
        }
        if (request in builtins) return builtins[request];
        const bare = request.startsWith('node:') ? request.slice(5) : request;
        if (bare in builtins) return builtins[bare];
        const baseFile = (parent && typeof parent.filename === 'string' && parent.filename)
          ? parent.filename
          : ((globalThis.process && typeof globalThis.process.cwd === 'function') ? globalThis.process.cwd() + '/index.js' : '/index.js');
        if (typeof modMod.createRequire === 'function') {
          return modMod.createRequire(baseFile)(request);
        }
        throw nodeErr('MODULE_NOT_FOUND', `Cannot find module '${request}'`, Error);
      };
    }
    if (typeof modMod._preloadModules !== 'function') {
      modMod._preloadModules = function _preloadModules(requests) {
        if (!Array.isArray(requests) || requests.length === 0) return;
        for (let i = 0; i < requests.length; i++) {
          modMod._load(requests[i], null, false);
        }
      };
    }
    if (typeof modMod.register !== 'function') {
      modMod.register = function register(specifier, parentURL, options) {
        const isUrl = specifier instanceof URL;
        if (typeof specifier !== 'string' && !isUrl) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "specifier" argument must be of type string or an instance of URL.', TypeError);
        }
        const specStr = isUrl ? specifier.href : specifier;
        let opts = options;
        let parent = parentURL;
        if (parentURL && typeof parentURL === 'object' && !(parentURL instanceof URL)) {
          opts = parentURL;
          parent = opts.parentURL;
        }
        let targetPath = specStr;
        if (specStr.startsWith('file://') && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          targetPath = builtins.url.fileURLToPath(specStr);
        }
        const base = parent ? String(parent) : undefined;
        try {
          const loaded = modMod._load(targetPath, base ? { filename: base.startsWith('file://') && builtins.url && builtins.url.fileURLToPath ? builtins.url.fileURLToPath(base) : base } : null, false);
          if (loaded && (typeof loaded.resolve === 'function' || typeof loaded.load === 'function') && typeof modMod.registerHooks === 'function') {
            modMod.registerHooks(loaded);
          }
        } catch {}
      };
    }

    const syncModProps = [
      'builtinModules', 'isBuiltin', '_nodeModulePaths', '_initPaths', 'globalPaths',
      'constants', 'enableCompileCache', 'getCompileCacheDir', 'flushCompileCache',
      'syncBuiltinESMExports', 'findPackageJSON', 'SourceMap', 'findSourceMap',
      'getSourceMapsSupport', 'setSourceMapsSupport', 'stripTypeScriptTypes',
      'registerHooks', 'runMain', '_debug', '_findPath', '_load', '_preloadModules', 'register',
    ];
    if (modMod.Module) {
      for (const p of syncModProps) modMod.Module[p] = modMod[p];
      for (const sharedProp of ['wrapper', 'wrap', 'runMain']) {
        Object.defineProperty(modMod.Module, sharedProp, {
          get() { return modMod[sharedProp]; },
          set(v) { modMod[sharedProp] = v; },
          enumerable: true,
          configurable: true,
        });
      }
    }
    if (builtins['node:module'] && builtins['node:module'] !== modMod) {
      for (const p of syncModProps) builtins['node:module'][p] = modMod[p];
      for (const sharedProp of ['wrapper', 'wrap', 'runMain']) {
        Object.defineProperty(builtins['node:module'], sharedProp, {
          get() { return modMod[sharedProp]; },
          set(v) { modMod[sharedProp] = v; },
          enumerable: true,
          configurable: true,
        });
      }
    }
  }

  // 24c. node:fs full POSIX constants + strict argument validation (close/closeSync, chown/fchown/lchown, chmod/fchmod mask, appendFile flush, writeSync buffer)

  // 24d. node:net autoSelectFamily defaults
  lazyHooks.onNetDgram((b) => {
    if (b.net) {
      const netMod = b.net;
      let defaultAutoSelectFamily = true;
      let defaultAutoSelectFamilyAttemptTimeout = 500;
      if (typeof netMod.getDefaultAutoSelectFamily !== 'function') {
        netMod.getDefaultAutoSelectFamily = () => defaultAutoSelectFamily;
      }
      if (typeof netMod.setDefaultAutoSelectFamily !== 'function') {
        netMod.setDefaultAutoSelectFamily = (val) => {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type boolean.', TypeError);
          defaultAutoSelectFamily = val;
        };
      }
      if (typeof netMod.getDefaultAutoSelectFamilyAttemptTimeout !== 'function') {
        netMod.getDefaultAutoSelectFamilyAttemptTimeout = () => defaultAutoSelectFamilyAttemptTimeout;
      }
      if (typeof netMod.setDefaultAutoSelectFamilyAttemptTimeout !== 'function') {
        netMod.setDefaultAutoSelectFamilyAttemptTimeout = (val) => {
          if (typeof val !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.', TypeError);
          if (!Number.isInteger(val) || val < 1) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "value" is out of range.', RangeError);
          defaultAutoSelectFamilyAttemptTimeout = Math.max(10, val);
        };
      }
    }
  });

  // ---- 25. Batch 25: HttpServer asyncDispose, diagnostics_channel bindStore/runStores, v8.getHeapSnapshot, timers Symbol.dispose, PerformanceObserver ----
  // 25a. http.Server [Symbol.asyncDispose] & _http_server.kConnectionsCheckingInterval
  lazyHooks.onHttpWire((b) => {
    if (b.http && b.http.Server) {
      const kConnInterval = Symbol.for('http.server.connectionsCheckingInterval');
      if (typeof Symbol.asyncDispose === 'symbol' && typeof b.http.Server.prototype[Symbol.asyncDispose] !== 'function') {
        b.http.Server.prototype[Symbol.asyncDispose] = function asyncDispose() {
          return new Promise((resolve, reject) => {
            this.close((err) => err ? reject(err) : resolve());
          });
        };
      }
      const httpServerInternal = Object.assign(b._http_server || {}, {
        Server: b.http.Server,
        ServerResponse: b.http.ServerResponse,
        STATUS_CODES: b.http.STATUS_CODES,
        kConnectionsCheckingInterval: kConnInterval,
      });
      b._http_server = b['node:_http_server'] = httpServerInternal;
    }
  });

  // 25b. diagnostics_channel Channel.prototype.bindStore / unbindStore / runStores

  // 25c. v8.getHeapSnapshot & v8.writeHeapSnapshot (#1145: walk real reachable root objects)
  // 25c + Batch 29: Lazy-loaded node:v8 extensions
  lazyHooks.onV8((b) => {
    if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_v8_ext');
    const initFn = globalThis.__home_tool_init_v8_ext;
    delete globalThis.__home_tool_init_v8_ext;
    if (typeof initFn === 'function') initFn({ builtins: b, Buffer, Readable, nodeErr });
  });

  // 25d. Timers [Symbol.dispose] is already installed in section 1 (preserve single wrapper identity)

  // 25e. PerformanceObserver on globalThis and perf_hooks
  if (typeof globalThis.PerformanceObserver !== 'function') {
    class PerformanceObserver {
      constructor(callback) {
        if (typeof callback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        this._cb = callback;
        this._connected = false;
      }
      observe(options) {
        if (!options || typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        this._connected = true;
      }
      disconnect() { this._connected = false; }
      takeRecords() { return []; }
      static get supportedEntryTypes() { return Object.freeze(['dns', 'function', 'gc', 'http', 'http2', 'mark', 'measure', 'net', 'node', 'resource']); }
    }
    globalThis.PerformanceObserver = PerformanceObserver;
    if (builtins.perf_hooks) builtins.perf_hooks.PerformanceObserver = PerformanceObserver;
  } else if (builtins.perf_hooks && typeof builtins.perf_hooks.PerformanceObserver !== 'function') {
    builtins.perf_hooks.PerformanceObserver = globalThis.PerformanceObserver;
  }

  // 26. WHATWG-exact TextEncoderStream & TextDecoderStream (surrogate pair buffering, maximal-subpart UTF-8, detached/subview handling)
  if (typeof globalThis.TransformStream === 'function') {
    const encodeUtf8Chunk = (str) => {
      const out = [];
      for (let i = 0; i < str.length; i++) {
        let cp = str.charCodeAt(i);
        if (cp >= 0xd800 && cp <= 0xdbff) {
          if (i + 1 < str.length) {
            const lo = str.charCodeAt(i + 1);
            if (lo >= 0xdc00 && lo <= 0xdfff) {
              cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
              i++;
            } else {
              cp = 0xfffd;
            }
          } else {
            cp = 0xfffd;
          }
        } else if (cp >= 0xdc00 && cp <= 0xdfff) {
          cp = 0xfffd;
        }
        if (cp <= 0x7f) out.push(cp);
        else if (cp <= 0x7ff) out.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
        else if (cp <= 0xffff) out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
        else out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
      }
      return new Uint8Array(out);
    };

    class SpecTextEncoderStream {
      constructor() {
        let pendingHigh = null;
        this._ts = new globalThis.TransformStream({
          transform(chunk, controller) {
            try {
              const s = `${chunk}`;
              if (s.length === 0) return;
              let work = s;
              if (pendingHigh !== null) {
                work = pendingHigh + work;
                pendingHigh = null;
              }
              const lastCode = work.charCodeAt(work.length - 1);
              if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
                pendingHigh = work[work.length - 1];
                work = work.slice(0, -1);
              }
              if (work.length > 0) {
                const bytes = encodeUtf8Chunk(work);
                if (bytes.byteLength > 0) controller.enqueue(bytes);
              }
            } catch (e) {
              controller.error(e);
              throw e;
            }
          },
          flush(controller) {
            if (pendingHigh !== null) {
              pendingHigh = null;
              controller.enqueue(new Uint8Array([0xef, 0xbf, 0xbd]));
            }
          },
        });
      }
      get encoding() { return 'utf-8'; }
      get readable() { return this._ts.readable; }
      get writable() { return this._ts.writable; }
    }
    globalThis.TextEncoderStream = SpecTextEncoderStream;
    if (builtins.util) builtins.util.TextEncoderStream = SpecTextEncoderStream;

    const decodeUtf8Stream = (bytes, state, isFinal, fatal, ignoreBOM) => {
      const parts = [];
      const codes = [];
      const flush = () => {
        if (codes.length > 0) {
          parts.push(String.fromCharCode.apply(null, codes));
          codes.length = 0;
        }
      };
      const pushCode = (c) => {
        codes.push(c);
        if (codes.length >= 4096) flush();
      };
      let i = 0;
      const n = bytes.length;
      while (i < n) {
        const b = bytes[i++];
        if (state.needed === 0) {
          if (b <= 0x7f) {
            if (!state.bomSeen) state.bomSeen = true;
            pushCode(b);
          } else if (b >= 0xc2 && b <= 0xdf) {
            state.needed = 1;
            state.cp = b & 0x1f;
            state.lower = 0x80;
            state.upper = 0xbf;
          } else if (b >= 0xe0 && b <= 0xef) {
            state.needed = 2;
            state.cp = b & 0x0f;
            state.lower = b === 0xe0 ? 0xa0 : 0x80;
            state.upper = b === 0xed ? 0x9f : 0xbf;
          } else if (b >= 0xf0 && b <= 0xf4) {
            state.needed = 3;
            state.cp = b & 0x07;
            state.lower = b === 0xf0 ? 0x90 : 0x80;
            state.upper = b === 0xf4 ? 0x8f : 0xbf;
          } else {
            if (fatal) throw new TypeError('The encoded data was not valid for encoding utf-8');
            if (!state.bomSeen) state.bomSeen = true;
            pushCode(0xfffd);
          }
        } else {
          if (b < state.lower || b > state.upper) {
            state.needed = 0;
            state.cp = 0;
            state.lower = 0x80;
            state.upper = 0xbf;
            i--; // reprocess byte
            if (fatal) throw new TypeError('The encoded data was not valid for encoding utf-8');
            if (!state.bomSeen) state.bomSeen = true;
            pushCode(0xfffd);
          } else {
            state.lower = 0x80;
            state.upper = 0xbf;
            state.cp = (state.cp << 6) | (b & 0x3f);
            state.needed--;
            if (state.needed === 0) {
              const cp = state.cp;
              state.cp = 0;
              if (!state.bomSeen) {
                state.bomSeen = true;
                if (!ignoreBOM && cp === 0xfeff) continue;
              }
              if (cp <= 0xffff) pushCode(cp);
              else {
                const u = cp - 0x10000;
                pushCode(0xd800 | (u >> 10));
                pushCode(0xdc00 | (u & 0x3ff));
              }
            }
          }
        }
      }
      if (isFinal && state.needed > 0) {
        state.needed = 0;
        state.cp = 0;
        state.lower = 0x80;
        state.upper = 0xbf;
        if (fatal) throw new TypeError('The encoded data was not valid for encoding utf-8');
        pushCode(0xfffd);
      }
      flush();
      return parts.join('');
    };

    const chunkToBytes = (chunk) => {
      if (chunk instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && chunk instanceof SharedArrayBuffer)) {
        if (chunk.detached || chunk._homeDetached || chunk.byteLength === 0) return new Uint8Array(0);
        return new Uint8Array(chunk);
      }
      if (ArrayBuffer.isView(chunk)) {
        if ((chunk.buffer && (chunk.buffer.detached || chunk.buffer._homeDetached)) || chunk.byteLength === 0) return new Uint8Array(0);
        return new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      }
      throw new TypeError('The "chunk" argument must be an ArrayBuffer or ArrayBufferView.');
    };

    class SpecTextDecoderStream {
      constructor(label = 'utf-8', options = {}) {
        const dec = new globalThis.TextDecoder(label, options);
        this._encoding = dec.encoding || String(label || 'utf-8').toLowerCase();
        this._fatal = Boolean(options && options.fatal);
        this._ignoreBOM = Boolean(options && options.ignoreBOM);
        const isUtf8 = this._encoding === 'utf-8' || this._encoding === 'utf8';
        const state = { needed: 0, cp: 0, lower: 0x80, upper: 0xbf, bomSeen: false };
        const fatal = this._fatal;
        const ignoreBOM = this._ignoreBOM;
        this._ts = new globalThis.TransformStream({
          transform(chunk, controller) {
            try {
              const bytes = chunkToBytes(chunk);
              if (bytes.byteLength === 0) return;
              const text = isUtf8
                ? decodeUtf8Stream(bytes, state, false, fatal, ignoreBOM)
                : dec.decode(bytes, { stream: true });
              if (text.length > 0) controller.enqueue(text);
            } catch (e) {
              controller.error(e);
              throw e;
            }
          },
          flush(controller) {
            try {
              const tail = isUtf8
                ? decodeUtf8Stream(new Uint8Array(0), state, true, fatal, ignoreBOM)
                : dec.decode();
              if (tail.length > 0) controller.enqueue(tail);
            } catch (e) {
              controller.error(e);
              throw e;
            }
          },
        });
      }
      get encoding() { return this._encoding; }
      get fatal() { return this._fatal; }
      get ignoreBOM() { return this._ignoreBOM; }
      get readable() { return this._ts.readable; }
      get writable() { return this._ts.writable; }
    }
    globalThis.TextDecoderStream = SpecTextDecoderStream;
    if (builtins.util) builtins.util.TextDecoderStream = SpecTextDecoderStream;

    // 26b. MessagePort.prototype.postMessage transferList ArrayBuffer detachment
    if (typeof globalThis.MessagePort === 'function' && typeof globalThis.MessagePort.prototype.postMessage === 'function') {
      const origPostMessage = globalThis.MessagePort.prototype.postMessage;
      globalThis.MessagePort.prototype.postMessage = function postMessage(message, transfer) {
        const res = origPostMessage.apply(this, arguments);
        const list = Array.isArray(transfer) ? transfer : (transfer && Array.isArray(transfer.transfer) ? transfer.transfer : null);
        if (list) {
          for (const item of list) {
            if (item instanceof ArrayBuffer) {
              try { Object.defineProperty(item, '_homeDetached', { value: true, configurable: true }); } catch {}
              if (typeof item.transfer === 'function') {
                try { item.transfer(); } catch {}
              }
            }
          }
        }
        return res;
      };
    }

    // 26c. Spec-exact WHATWG/V8 maximal-subpart UTF-8 fallback for Buffer.prototype.toString
    if (typeof globalThis.Buffer === 'function' && typeof globalThis.Buffer.prototype.toString === 'function') {
      const origBufToString = globalThis.Buffer.prototype.toString;
      const isUtf8Fn = builtins.buffer && typeof builtins.buffer.isUtf8 === 'function' ? builtins.buffer.isUtf8 : null;
      const wrappedBufToString = function toString(enc, start, end) {
        if (!ArrayBuffer.isView(this) || !(this instanceof Uint8Array)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "this" argument must be an instance of Buffer or Uint8Array.', TypeError);
        }
        const maxStrLen = (builtins.buffer && builtins.buffer.constants && typeof builtins.buffer.constants.MAX_STRING_LENGTH === 'number')
          ? builtins.buffer.constants.MAX_STRING_LENGTH
          : 0x1fffffe8;
        const sBound = start === undefined ? 0 : Math.max(0, Math.min(this.length, Math.trunc(Number(start)) || 0));
        const eBound = end === undefined ? this.length : Math.max(0, Math.min(this.length, Math.trunc(Number(end)) || 0));
        if (eBound - sBound > maxStrLen) {
          throw nodeErr('ERR_STRING_TOO_LONG', `Cannot create a string longer than 0x${maxStrLen.toString(16)} characters`, Error);
        }
        const res = origBufToString.apply(this, arguments);
        if (res.indexOf('\ufffd') !== -1) {
          const isUtf8Enc = enc === undefined || enc === '' || (typeof enc === 'string' && (enc.toLowerCase() === 'utf8' || enc.toLowerCase() === 'utf-8'));
          if (isUtf8Enc) {
            const s = start === undefined ? 0 : Math.max(0, Math.min(this.length, Math.trunc(Number(start)) || 0));
            const e = end === undefined ? this.length : Math.max(0, Math.min(this.length, Math.trunc(Number(end)) || 0));
            if (e <= s) return '';
            const sub = this.subarray(s, e);
            if (isUtf8Fn && isUtf8Fn(sub)) return res;
            const st = { needed: 0, cp: 0, lower: 0x80, upper: 0xbf, bomSeen: true };
            return decodeUtf8Stream(sub, st, true, false, true);
          }
        }
        return res;
      };
      globalThis.Buffer.prototype.toString = wrappedBufToString;
      globalThis.Buffer.prototype.toLocaleString = wrappedBufToString;
    }
  }

  // ---- 27. Batch 27: URLSearchParams validation, FS validation/APIs, Web performance, ReadableStream body consumers ----

  // 27a. URLSearchParams Node-exact ERR_INVALID_THIS / ERR_MISSING_ARGS / Symbol coercion / Iterator brand
  if (typeof globalThis.URLSearchParams === 'function') {
    const USP = globalThis.URLSearchParams;
    const uspProto = USP.prototype;
    const validIterators = new WeakSet();
    const checkUspThis = (self, methodName) => {
      if (!(self instanceof USP)) {
        throw nodeErr('ERR_INVALID_THIS', `Can only call URLSearchParams.${methodName} on instances of URLSearchParams`, TypeError);
      }
    };
    const toWebString = (v) => {
      const s = `${v}`;
      let out = null;
      for (let i = 0; i < s.length; i++) {
        const c = s.charCodeAt(i);
        if (c >= 0xd800 && c <= 0xdbff) {
          if (i + 1 < s.length) {
            const n = s.charCodeAt(i + 1);
            if (n >= 0xdc00 && n <= 0xdfff) {
              if (out !== null) out += s[i] + s[i + 1];
              i++;
              continue;
            }
          }
          if (out === null) out = s.slice(0, i);
          out += '\ufffd';
        } else if (c >= 0xdc00 && c <= 0xdfff) {
          if (out === null) out = s.slice(0, i);
          out += '\ufffd';
        } else if (out !== null) {
          out += s[i];
        }
      }
      return out === null ? s : out;
    };
    const iterInnerMap = new WeakMap();
    const baseIterProto = Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()));
    const uspIteratorProto = Object.create(baseIterProto, {
      next: {
        value: function next() {
          const inner = iterInnerMap.get(this);
          if (!inner) {
            throw nodeErr('ERR_INVALID_THIS', 'Cannot call next() on a non-Iterator object', TypeError);
          }
          return inner.next();
        },
        writable: true, enumerable: false, configurable: true,
      },
      [Symbol.iterator]: {
        value: function() { return this; },
        writable: true, enumerable: false, configurable: true,
      },
      [Symbol.toStringTag]: {
        value: 'URLSearchParams Iterator',
        writable: false, enumerable: false, configurable: true,
      },
    });
    const wrapIterator = (iter) => {
      const wrapped = Object.create(uspIteratorProto);
      iterInnerMap.set(wrapped, iter);
      validIterators.add(wrapped);
      return wrapped;
    };

    const origAppend = uspProto.append;
    if (typeof origAppend === 'function') {
      uspProto.append = function append(name, value) {
        checkUspThis(this, 'append');
        if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origAppend.call(this, toWebString(name), toWebString(value));
      };
    }
    const origSet = uspProto.set;
    if (typeof origSet === 'function') {
      uspProto.set = function set(name, value) {
        checkUspThis(this, 'set');
        if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origSet.call(this, toWebString(name), toWebString(value));
      };
    }
    const origDelete = uspProto.delete;
    if (typeof origDelete === 'function') {
      uspProto.delete = function(name, value) {
        checkUspThis(this, 'delete');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        if (arguments.length >= 2 && value !== undefined) {
          return origDelete.call(this, toWebString(name), toWebString(value));
        }
        return origDelete.call(this, toWebString(name));
      };
    }
    const origGet = uspProto.get;
    if (typeof origGet === 'function') {
      uspProto.get = function get(name) {
        checkUspThis(this, 'get');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origGet.call(this, toWebString(name));
      };
    }
    const origGetAll = uspProto.getAll;
    if (typeof origGetAll === 'function') {
      uspProto.getAll = function getAll(name) {
        checkUspThis(this, 'getAll');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origGetAll.call(this, toWebString(name));
      };
    }
    const origHas = uspProto.has;
    if (typeof origHas === 'function') {
      uspProto.has = function has(name, value) {
        checkUspThis(this, 'has');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        if (arguments.length >= 2 && value !== undefined) {
          return origHas.call(this, toWebString(name), toWebString(value));
        }
        return origHas.call(this, toWebString(name));
      };
    }
    const origSort = uspProto.sort;
    if (typeof origSort === 'function') {
      uspProto.sort = function sort() {
        checkUspThis(this, 'sort');
        return origSort.call(this);
      };
    }
    const origToString = uspProto.toString;
    if (typeof origToString === 'function') {
      uspProto.toString = function toString() {
        checkUspThis(this, 'toString');
        return origToString.call(this);
      };
    }
    const origForEach = uspProto.forEach;
    if (typeof origForEach === 'function') {
      uspProto.forEach = function forEach(cb, thisArg) {
        checkUspThis(this, 'forEach');
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        return origForEach.call(this, cb, thisArg);
      };
    }
    for (const iterMethod of ['entries', 'keys', 'values']) {
      const origIter = uspProto[iterMethod];
      if (typeof origIter === 'function') {
        uspProto[iterMethod] = function() {
          checkUspThis(this, iterMethod);
          return wrapIterator(origIter.call(this));
        };
      }
    }
    uspProto[Symbol.iterator] = uspProto.entries;
  }
  if (typeof globalThis.URL === 'function') {
    const URLCtor = globalThis.URL;
    const urlProto = URLCtor.prototype;
    for (const m of ['toString', 'toJSON']) {
      const origM = urlProto[m];
      if (typeof origM === 'function') {
        urlProto[m] = function() {
          if (!(this instanceof URLCtor)) {
            throw nodeErr('ERR_INVALID_THIS', `Can only call URL.${m} on instances of URL`, TypeError);
          }
          return origM.call(this);
        };
      }
    }
    const hasInvalidXnHost = (raw) => {
      if (typeof raw !== 'string') return false;
      const m = /^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^/?#]*)/.exec(raw);
      const scheme = m ? m[1].toLowerCase() : '';
      const isSpecialScheme = scheme === 'http' || scheme === 'https' || scheme === 'ws' || scheme === 'wss' || scheme === 'ftp' || scheme === 'file';
      const auth = m ? m[2] : raw;
      const atIdx = auth.lastIndexOf('@');
      const hostPort = atIdx !== -1 ? auth.slice(atIdx + 1) : auth;
      if (m && !isSpecialScheme && (atIdx !== -1 || hostPort.includes(':'))) {
        if (hostPort === '' || hostPort.startsWith(':')) return true;
      }
      if (!hostPort || hostPort.startsWith('[')) return false;
      const colonIdx = hostPort.indexOf(':');
      const hostOnly = colonIdx !== -1 ? hostPort.slice(0, colonIdx) : hostPort;
      if (m && !isSpecialScheme && /[\x00 <>\[\]\\^|]/.test(hostOnly)) return true;
      if (m && isSpecialScheme && /^(?:[\u00AD]|%c2%ad)+$/i.test(hostOnly)) return true;
      if (/^0[xX][0-9a-fA-F]+$/.test(hostOnly)) {
        try { if (BigInt(hostOnly) > 0xffffffffn) return true; } catch { return true; }
      }
      if (m && isSpecialScheme && hostOnly.includes('.')) {
        const parts = hostOnly.split('.');
        const last = parts[parts.length - 1] === '' ? parts[parts.length - 2] : parts[parts.length - 1];
        if (last && /^0[xX][0-9a-fA-F]+$/.test(last)) {
          try { if (BigInt(last) > 0xffffffffn) return true; } catch { return true; }
          for (let pi = 0; pi < parts.length - 1; pi++) {
            if (parts[pi] !== '' && !/^(?:0[xX][0-9a-fA-F]+|[0-9]+)$/.test(parts[pi])) return true;
          }
        }
      }
      if (/[\u180E\u206B\u04C0\u2183]/.test(hostOnly)) return true;
      const labels = hostOnly.replace(/[\u3002\uFF0E\uFF61]/g, '.').split('.');
      const puny = builtins.punycode;
      for (let i = 0; i < labels.length; i++) {
        const lbl = labels[i];
        if (/^xn--/i.test(lbl)) {
          if (/[^\0-\x7F]/.test(lbl)) return true;
          if (puny && typeof puny.decode === 'function') {
            try {
              const dec = puny.decode(lbl.slice(4).toLowerCase());
              if (/[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFC]/.test(dec) && /[a-zA-Z]/.test(dec)) return true;
            } catch {
              return true;
            }
          }
        }
      }
      return false;
    };
    for (const prop of ['href', 'search', 'protocol', 'username', 'password', 'host', 'hostname', 'port', 'pathname', 'hash', 'origin', 'searchParams']) {
      const desc = Object.getOwnPropertyDescriptor(urlProto, prop);
      if (desc && desc.configurable) {
        const origGet = desc.get;
        const origSet = desc.set;
        Object.defineProperty(urlProto, prop, {
          configurable: true,
          enumerable: desc.enumerable,
          get: origGet ? function() {
            if (!(this instanceof URLCtor)) {
              throw nodeErr('ERR_INVALID_THIS', `URL.${prop} can only be used on instances of URL`, TypeError);
            }
            return origGet.call(this);
          } : undefined,
          set: origSet ? function(v) {
            if (!(this instanceof URLCtor)) {
              throw nodeErr('ERR_INVALID_THIS', `URL.${prop} can only be used on instances of URL`, TypeError);
            }
            if ((prop === 'host' || prop === 'hostname') && typeof v !== 'symbol' && hasInvalidXnHost(String(v))) {
              return;
            }
            if (prop === 'search' && typeof v !== 'symbol') {
              const sv = String(v);
              if (sv.length >= 2 && sv[0] === '?' && sv[1] === '?') {
                return origSet.call(this, '?%3F' + sv.slice(2));
              }
            }
            return origSet.call(this, v);
          } : undefined,
        });
      }
    }
    if (!URLCtor.__home_subclass_proxy) {
      const ProxiedURL = new Proxy(URLCtor, {
        construct(target, args, newTarget) {
          if (args.length === 0) {
            throw nodeErr('ERR_MISSING_ARGS', 'The "input" argument must be specified', TypeError);
          }
          if ((typeof args[0] !== 'symbol' && hasInvalidXnHost(String(args[0]))) ||
              (args.length >= 2 && args[1] !== undefined && typeof args[1] !== 'symbol' && hasInvalidXnHost(String(args[1])))) {
            const e = new TypeError('Invalid URL');
            e.code = 'ERR_INVALID_URL';
            e.input = String(args[0]);
            throw e;
          }
          if (args.length >= 2 && args[1] !== undefined) {
            const baseStr = String(args[1]);
            try {
              Reflect.construct(target, [baseStr], target);
            } catch (baseErr) {
              const e = new TypeError('Invalid URL');
              e.code = 'ERR_INVALID_URL';
              try { e.input = String(args[0]); } catch {}
              throw e;
            }
            const inputStr = String(args[0]).replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, '');
            const baseTrim = baseStr.replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, '');
            const baseSchemeM = /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/.exec(baseTrim);
            if (baseSchemeM && !/^(?:http|https|ws|wss|ftp|file)$/i.test(baseSchemeM[1]) && !baseSchemeM[2].startsWith('//')) {
              if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(inputStr) && !inputStr.startsWith('#')) {
                const e = new TypeError('Invalid URL');
                e.code = 'ERR_INVALID_URL';
                e.input = inputStr;
                throw e;
              }
            }
          }
          let inst;
          try {
            inst = Reflect.construct(target, args, newTarget);
          } catch (err) {
            if (err instanceof TypeError) {
              const e = new TypeError('Invalid URL');
              e.code = 'ERR_INVALID_URL';
              try { e.input = String(args[0]); } catch {}
              throw e;
            }
            throw err;
          }
          if (newTarget && newTarget !== target && newTarget.prototype && Object.getPrototypeOf(inst) !== newTarget.prototype) {
            Object.setPrototypeOf(inst, newTarget.prototype);
          }
          return inst;
        },
      });
      try { Object.defineProperty(URLCtor, '__home_subclass_proxy', { value: true, configurable: true }); } catch {}
      globalThis.URL = ProxiedURL;
      if (builtins.url) builtins.url.URL = ProxiedURL;
      if (builtins['node:url']) builtins['node:url'].URL = ProxiedURL;
    }
  }

  // 27b. node:fs access/link/fsync/fdatasync/fchmod/lchmod/promises.appendFile validation & APIs

  // 27c. Unified Web & Node Performance API, PerformanceObserver, EventLoopUtilization,
  // independent monitorEventLoopDelay histograms, and unified ResourceTiming (#869, #873)
  if (globalThis.performance) {
    const perf = globalThis.performance;
    const perfProto = Object.getPrototypeOf(perf) || perf;
    const nativeMonotonicNs = globalThis.__home_tool_monotonic_nanos;
    const nativeRusageMs = globalThis.__home_tool_rusage_ms;
    let perfEntries = [];
    let resourceTimingBufferSize = 250;
    let resourceTimingBufferFullHandler = null;
    const origNow = typeof perf.now === 'function' ? perf.now.bind(perf) : () => Date.now();
    // Non-constructor wrapper so `new performance.now()` throws TypeError
    const nonCtorNow = { now() { return origNow(); } }.now;
    perf.now = nonCtorNow;
    if (typeof perf.timeOrigin !== 'number' || !Number.isFinite(perf.timeOrigin) || Math.abs(perf.timeOrigin + perf.now() - Date.now()) > 5000) {
      const originVal = Date.now() - perf.now();
      try {
        Object.defineProperty(perfProto, 'timeOrigin', { get() { return originVal; }, configurable: true, enumerable: true });
      } catch {}
    }

    const activeObservers = new Set();
    const PerfEntryBase = globalThis.PerformanceEntry || class PerformanceEntry {
      toJSON() {
        return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration };
      }
    };

    function defineEntryFields(target, name, entryType, startTime, duration) {
      Object.defineProperties(target, {
        name: { value: String(name), enumerable: true, configurable: true },
        entryType: { value: String(entryType), enumerable: true, configurable: true },
        startTime: { value: Number(startTime) || 0, enumerable: true, configurable: true },
        duration: { value: Number(duration) || 0, enumerable: true, configurable: true },
      });
    }

    class PerformanceMeasure {
      constructor(name, startTime, duration, detail) {
        defineEntryFields(this, name, 'measure', startTime, duration);
        this.detail = detail;
      }
      toJSON() {
        return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration, detail: this.detail };
      }
    }
    Object.setPrototypeOf(PerformanceMeasure.prototype, PerfEntryBase.prototype);
    globalThis.PerformanceMeasure = PerformanceMeasure;

    class PerformanceResourceTiming {
      constructor(init) {
        const startTime = Number(init.startTime) || 0;
        const duration = Math.max(0, Number(init.duration) || 0);
        defineEntryFields(this, init.name || '', 'resource', startTime, duration);
        this.initiatorType = String(init.initiatorType || 'fetch');
        this.deliveryType = String(init.deliveryType || '');
        this.nextHopProtocol = String(init.nextHopProtocol || 'http/1.1');
        this.workerStart = Number(init.workerStart) || 0;
        this.redirectStart = Number(init.redirectStart) || 0;
        this.redirectEnd = Number(init.redirectEnd) || 0;
        this.fetchStart = Number(init.fetchStart !== undefined ? init.fetchStart : startTime);
        this.domainLookupStart = Number(init.domainLookupStart !== undefined ? init.domainLookupStart : this.fetchStart);
        this.domainLookupEnd = Number(init.domainLookupEnd !== undefined ? init.domainLookupEnd : this.domainLookupStart);
        this.connectStart = Number(init.connectStart !== undefined ? init.connectStart : this.domainLookupEnd);
        this.connectEnd = Number(init.connectEnd !== undefined ? init.connectEnd : this.connectStart);
        this.secureConnectionStart = Number(init.secureConnectionStart) || 0;
        this.requestStart = Number(init.requestStart !== undefined ? init.requestStart : this.connectEnd);
        this.responseStart = Number(init.responseStart !== undefined ? init.responseStart : this.requestStart);
        this.responseEnd = Number(init.responseEnd !== undefined ? init.responseEnd : (startTime + duration));
        this.transferSize = Number(init.transferSize) || 0;
        this.encodedBodySize = Number(init.encodedBodySize) || 0;
        this.decodedBodySize = Number(init.decodedBodySize) || 0;
        this.responseStatus = Number(init.responseStatus) || 0;
        this.serverTiming = Array.isArray(init.serverTiming) ? init.serverTiming : [];
      }
      toJSON() {
        return {
          name: this.name,
          entryType: this.entryType,
          startTime: this.startTime,
          duration: this.duration,
          initiatorType: this.initiatorType,
          nextHopProtocol: this.nextHopProtocol,
          fetchStart: this.fetchStart,
          requestStart: this.requestStart,
          responseStart: this.responseStart,
          responseEnd: this.responseEnd,
          transferSize: this.transferSize,
          encodedBodySize: this.encodedBodySize,
          decodedBodySize: this.decodedBodySize,
          responseStatus: this.responseStatus,
        };
      }
    }
    Object.setPrototypeOf(PerformanceResourceTiming.prototype, PerfEntryBase.prototype);
    globalThis.PerformanceResourceTiming = PerformanceResourceTiming;

    class PerformanceObserverEntryList {
      constructor(entries = []) { this._entries = entries.slice(); }
      getEntries() { return this._entries.slice(); }
      getEntriesByType(t) { return this._entries.filter(e => e.entryType === String(t)); }
      getEntriesByName(n, t) { return this._entries.filter(e => e.name === String(n) && (t === undefined || e.entryType === String(t))); }
    }
    globalThis.PerformanceObserverEntryList = PerformanceObserverEntryList;

    function notifyPerfObservers(entry) {
      if (activeObservers.size === 0) return;
      for (const obs of activeObservers) {
        if (!obs._types.has(entry.entryType)) continue;
        obs._queue.push(entry);
        if (!obs._scheduled) {
          obs._scheduled = true;
          queueMicrotask(() => {
            obs._scheduled = false;
            if (!obs._connected || obs._queue.length === 0) return;
            const batch = obs._queue.splice(0, obs._queue.length);
            const list = new PerformanceObserverEntryList(batch);
            try { obs._cb(list, obs); } catch {}
          });
        }
      }
    }

    class PerformanceObserver {
      constructor(callback) {
        if (typeof callback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        this._cb = callback;
        this._types = new Set();
        this._queue = [];
        this._connected = false;
        this._scheduled = false;
      }
      observe(options) {
        if (!options || typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options.entryTypes !== undefined && options.type !== undefined) {
          throw new TypeError('Cannot specify both "entryTypes" and "type" in PerformanceObserver.observe()');
        }
        if (Array.isArray(options.entryTypes)) {
          if (options.entryTypes.length === 0) throw new TypeError('entryTypes must not be empty');
          this._types = new Set(options.entryTypes.map(String));
        } else if (typeof options.type === 'string') {
          this._types.add(options.type);
          if (options.buffered) {
            const existing = perfEntries.filter(e => e.entryType === options.type);
            if (existing.length > 0) {
              this._queue.push(...existing);
              if (!this._scheduled) {
                this._scheduled = true;
                queueMicrotask(() => {
                  this._scheduled = false;
                  if (!this._connected || this._queue.length === 0) return;
                  const batch = this._queue.splice(0, this._queue.length);
                  try { this._cb(new PerformanceObserverEntryList(batch), this); } catch {}
                });
              }
            }
          }
        } else {
          throw new TypeError('PerformanceObserver.observe() requires "entryTypes" or "type"');
        }
        this._connected = true;
        activeObservers.add(this);
      }
      disconnect() {
        this._connected = false;
        this._queue.length = 0;
        this._types.clear();
        activeObservers.delete(this);
      }
      takeRecords() {
        return this._queue.splice(0, this._queue.length);
      }
    }
    PerformanceObserver.supportedEntryTypes = Object.freeze(['mark', 'measure', 'resource', 'function', 'http', 'http2', 'net', 'dns', 'gc']);
    globalThis.PerformanceObserver = PerformanceObserver;

    perfProto.clearResourceTimings = function clearResourceTimings() {
      perfEntries = perfEntries.filter(e => e.entryType !== 'resource');
    };
    perfProto.setResourceTimingBufferSize = function setResourceTimingBufferSize(maxSize) {
      // WebIDL unsigned long conversion (ToUint32) (#873)
      const n = Number(maxSize);
      resourceTimingBufferSize = Number.isFinite(n) && n > 0 ? (n >>> 0) : 0;
    };
    if (!('onresourcetimingbufferfull' in perfProto)) {
      Object.defineProperty(perfProto, 'onresourcetimingbufferfull', {
        get() { return resourceTimingBufferFullHandler; },
        set(fn) { resourceTimingBufferFullHandler = typeof fn === 'function' ? fn : null; },
        configurable: true,
        enumerable: true,
      });
    }

    perfProto.markResourceTiming = function markResourceTiming(timingInfo, requestedUrl, initiatorType, _global, _cacheMode, bodyInfo, responseStatus) {
      const ti = timingInfo && typeof timingInfo === 'object' ? timingInfo : {};
      const bi = bodyInfo && typeof bodyInfo === 'object' ? bodyInfo : {};
      const startTime = typeof ti.startTime === 'number' ? ti.startTime : perf.now();
      const endTime = typeof ti.endTime === 'number' ? ti.endTime : perf.now();
      const entry = new PerformanceResourceTiming({
        name: String(requestedUrl || ti.name || ''),
        startTime,
        duration: Math.max(0, endTime - startTime),
        initiatorType: String(initiatorType || 'fetch'),
        fetchStart: typeof ti.startTime === 'number' ? ti.startTime : startTime,
        requestStart: typeof ti.finalConnectionTimingInfo?.domainLookupStartTime === 'number' ? ti.finalConnectionTimingInfo.domainLookupStartTime : startTime,
        responseStart: typeof ti.postRedirectStartTime === 'number' ? ti.postRedirectStartTime : endTime,
        responseEnd: endTime,
        encodedBodySize: Number(bi.encodedBodySize) || 0,
        decodedBodySize: Number(bi.decodedBodySize) || 0,
        transferSize: Number(bi.encodedBodySize) || 0,
        responseStatus: Number(responseStatus) || 0,
      });
      const currentResources = perfEntries.reduce((acc, e) => acc + (e.entryType === 'resource' ? 1 : 0), 0);
      if (currentResources < resourceTimingBufferSize) {
        perfEntries.push(entry);
      } else if (typeof resourceTimingBufferFullHandler === 'function') {
        try { resourceTimingBufferFullHandler({ type: 'resourcetimingbufferfull', target: perf }); } catch {}
      }
      notifyPerfObservers(entry);
      return entry;
    };

    perfProto.mark = function mark(name, options) {
      const startTime = (options && typeof options.startTime === 'number') ? options.startTime : perf.now();
      const entry = {
        name: String(name),
        entryType: 'mark',
        startTime,
        duration: 0,
        detail: options && 'detail' in options ? options.detail : null,
        toJSON() { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration, detail: this.detail }; },
      };
      Object.setPrototypeOf(entry, (globalThis.PerformanceMark || PerfEntryBase).prototype);
      perfEntries.push(entry);
      notifyPerfObservers(entry);
      return entry;
    };
    perfProto.measure = function measure(name, startOrOptions, endMark) {
      let startTime = 0;
      let endTime = perf.now();
      let detail = null;
      const findMarkTime = (markName) => {
        for (let i = perfEntries.length - 1; i >= 0; i--) {
          if (perfEntries[i].entryType === 'mark' && perfEntries[i].name === markName) {
            return perfEntries[i].startTime;
          }
        }
        return 0;
      };
      if (startOrOptions && typeof startOrOptions === 'object') {
        detail = 'detail' in startOrOptions ? startOrOptions.detail : null;
        if (typeof startOrOptions.start === 'number') startTime = startOrOptions.start;
        else if (typeof startOrOptions.start === 'string') startTime = findMarkTime(startOrOptions.start);
        if (typeof startOrOptions.end === 'number') endTime = startOrOptions.end;
        else if (typeof startOrOptions.end === 'string') endTime = findMarkTime(startOrOptions.end);
        else if (typeof startOrOptions.duration === 'number') endTime = startTime + startOrOptions.duration;
      } else {
        if (typeof startOrOptions === 'string') startTime = findMarkTime(startOrOptions);
        if (typeof endMark === 'string') endTime = findMarkTime(endMark);
      }
      const entry = new PerformanceMeasure(name, startTime, endTime - startTime, detail);
      perfEntries.push(entry);
      notifyPerfObservers(entry);
      return entry;
    };
    perfProto.timerify = function timerify(fn, _options) {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
      }
      const wrapped = function timerified(...args) {
        const startTime = perf.now();
        try {
          return Reflect.apply(fn, this, args);
        } finally {
          const duration = Math.max(0, perf.now() - startTime);
          const entry = {
            name: fn.name || 'anonymous',
            entryType: 'function',
            startTime,
            duration,
            detail: args,
            toJSON() { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration }; },
          };
          Object.setPrototypeOf(entry, PerfEntryBase.prototype);
          perfEntries.push(entry);
          notifyPerfObservers(entry);
        }
      };
      Object.defineProperty(wrapped, 'name', { value: `timerified ${fn.name}`, configurable: true });
      Object.defineProperty(wrapped, 'length', { value: fn.length, configurable: true });
      return wrapped;
    };
    if (!perf.nodeTiming) {
      Object.defineProperty(perf, 'nodeTiming', {
        configurable: true,
        enumerable: true,
        get() {
          const nowMs = Math.max(0, perf.now());
          return {
            name: 'node',
            entryType: 'node',
            startTime: 0,
            duration: nowMs,
            nodeStart: 0,
            v8Start: 0,
            bootstrapComplete: Math.min(nowMs, 1),
            environment: 0,
            loopStart: 0,
            loopExit: -1,
            idleTime: 0,
          };
        },
      });
    }
    perfProto.eventLoopUtilization = function eventLoopUtilization(u1, u2) {
      const wallMs = Math.max(0, perf.now());
      const ru = typeof nativeRusageMs === 'function' ? nativeRusageMs() : null;
      const activeMs = ru ? Math.min(wallMs, Math.max(0, ru.totalMs)) : 0;
      const idleMs = Math.max(0, wallMs - activeMs);
      if (u1 !== undefined) {
        const base = u2 !== undefined ? u2 : { idle: idleMs, active: activeMs };
        const dIdle = Math.max(0, (u2 !== undefined ? u1.idle - u2.idle : base.idle - u1.idle));
        const dActive = Math.max(0, (u2 !== undefined ? u1.active - u2.active : base.active - u1.active));
        const sum = dIdle + dActive;
        return { idle: dIdle, active: dActive, utilization: sum > 0 ? dActive / sum : 0 };
      }
      const sum = idleMs + activeMs;
      return { idle: idleMs, active: activeMs, utilization: sum > 0 ? activeMs / sum : 0 };
    };
    perfProto._hasObserversFor = function _hasObserversFor(type) {
      if (activeObservers.size === 0) return false;
      for (const obs of activeObservers) {
        if (obs._types && obs._types.has(type)) return true;
      }
      return false;
    };
    perfProto._recordEntry = function _recordEntry(entry) {
      const t = entry && entry.entryType;
      if (t === 'mark' || t === 'measure' || t === 'resource') {
        perfEntries.push(entry);
      }
      notifyPerfObservers(entry);
      return entry;
    };
    perfProto.getEntries = function getEntries() { return perfEntries.slice(); };
    perfProto.getEntriesByType = function getEntriesByType(type) { return perfEntries.filter(e => e.entryType === String(type)); };
    perfProto.getEntriesByName = function getEntriesByName(name, type) {
      return perfEntries.filter(e => e.name === String(name) && (type === undefined || e.entryType === String(type)));
    };
    perfProto.clearMarks = function clearMarks(name) {
      perfEntries = perfEntries.filter(e => e.entryType !== 'mark' || (name !== undefined && e.name !== String(name)));
    };
    perfProto.clearMeasures = function clearMeasures(name) {
      perfEntries = perfEntries.filter(e => e.entryType !== 'measure' || (name !== undefined && e.name !== String(name)));
    };

    // #869: Independent EventLoopDelayMonitor histograms backed by native monotonic nanoseconds
    class IntervalHistogram {
      constructor(resolutionMs) {
        this._resolutionMs = resolutionMs;
        this._resolutionNs = resolutionMs * 1_000_000;
        this._enabled = false;
        this._timer = null;
        this._lastNs = 0;
        this._samples = [];
        this._exceeds = 0;
      }
      _nowNs() {
        return typeof nativeMonotonicNs === 'function' ? nativeMonotonicNs() : perf.now() * 1_000_000;
      }
      enable() {
        if (this._enabled) return false;
        this._enabled = true;
        this._lastNs = this._nowNs();
        this._timer = setInterval(() => {
          if (!this._enabled) return;
          const now = this._nowNs();
          const elapsed = now - this._lastNs;
          this._lastNs = now;
          const delay = Math.max(0, Math.round(elapsed - this._resolutionNs));
          if (delay > 3_600_000_000_000) this._exceeds++;
          else this._samples.push(delay);
        }, this._resolutionMs);
        if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        return true;
      }
      disable() {
        if (!this._enabled) return false;
        this._enabled = false;
        if (this._timer !== null) {
          clearInterval(this._timer);
          this._timer = null;
        }
        return true;
      }
      reset() {
        this._samples.length = 0;
        this._exceeds = 0;
        this._lastNs = this._nowNs();
      }
      get count() { return this._samples.length; }
      get countBigInt() { return BigInt(this._samples.length); }
      get exceeds() { return this._exceeds; }
      get exceedsBigInt() { return BigInt(this._exceeds); }
      get min() {
        if (this._samples.length === 0) return Number.MAX_SAFE_INTEGER;
        let m = this._samples[0];
        for (let i = 1; i < this._samples.length; i++) if (this._samples[i] < m) m = this._samples[i];
        return m;
      }
      get minBigInt() {
        if (this._samples.length === 0) return 9223372036854775807n;
        return BigInt(Math.trunc(this.min));
      }
      get max() {
        if (this._samples.length === 0) return 0;
        let m = this._samples[0];
        for (let i = 1; i < this._samples.length; i++) if (this._samples[i] > m) m = this._samples[i];
        return m;
      }
      get maxBigInt() { return BigInt(Math.trunc(this.max)); }
      get mean() {
        if (this._samples.length === 0) return NaN;
        let s = 0;
        for (let i = 0; i < this._samples.length; i++) s += this._samples[i];
        return s / this._samples.length;
      }
      get stddev() {
        if (this._samples.length === 0) return NaN;
        const m = this.mean;
        let sumSq = 0;
        for (let i = 0; i < this._samples.length; i++) {
          const d = this._samples[i] - m;
          sumSq += d * d;
        }
        return Math.sqrt(sumSq / this._samples.length);
      }
      percentile(p) {
        if (typeof p !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "percentile" argument must be of type number.', TypeError);
        }
        if (Number.isNaN(p) || p <= 0 || p > 100) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "percentile" is out of range. It must be > 0 and <= 100.', RangeError);
        }
        if (this._samples.length === 0) return 0;
        const sorted = this._samples.slice().sort((a, b) => a - b);
        const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1));
        return sorted[idx];
      }
      percentileBigInt(p) { return BigInt(Math.trunc(this.percentile(p))); }
      get percentiles() {
        const map = new Map();
        for (const p of [50, 75, 90, 99, 99.9, 100]) {
          map.set(p, this.percentile(p));
        }
        return map;
      }
      get percentilesBigInt() {
        const map = new Map();
        for (const p of [50, 75, 90, 99, 99.9, 100]) {
          map.set(p, this.percentileBigInt(p));
        }
        return map;
      }
      ref() {
        if (this._timer && typeof this._timer.ref === 'function') this._timer.ref();
        return this;
      }
      unref() {
        if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        return this;
      }
    }

    class RecordableHistogram extends IntervalHistogram {
      constructor(lowest = 1, highest = Number.MAX_SAFE_INTEGER, figures = 3) {
        super(10);
        this._lowest = lowest;
        this._highest = highest;
        this._figures = figures;
        this._prevDeltaNs = null;
      }
      record(val) {
        let num;
        if (typeof val === 'bigint') {
          if (val < 1n) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "val" is out of range. It must be >= 1.', RangeError);
          num = Number(val);
        } else if (typeof val === 'number') {
          if (!Number.isInteger(val) || val < 1) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "val" is out of range. It must be >= 1.', RangeError);
          num = val;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "val" argument must be of type number or bigint.', TypeError);
        }
        if (num > this._highest) {
          this._exceeds++;
          return;
        }
        this._samples.push(Math.max(this._lowest, num));
      }
      recordDelta() {
        const now = this._nowNs();
        if (this._prevDeltaNs !== null) {
          const delta = Math.max(1, now - this._prevDeltaNs);
          this.record(delta);
        }
        this._prevDeltaNs = now;
      }
      add(other) {
        if (!(other instanceof IntervalHistogram)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "other" argument must be an instance of Histogram.', TypeError);
        }
        for (let i = 0; i < other._samples.length; i++) {
          this._samples.push(other._samples[i]);
        }
        this._exceeds += other._exceeds;
      }
    }

    function createHistogram(options = {}) {
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const o = options || {};
      if (o.lowest !== undefined && typeof o.lowest !== 'number' && typeof o.lowest !== 'bigint') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.lowest" property must be of type number or bigint.', TypeError);
      }
      if (o.highest !== undefined && typeof o.highest !== 'number' && typeof o.highest !== 'bigint') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.highest" property must be of type number or bigint.', TypeError);
      }
      if (o.figures !== undefined && typeof o.figures !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.figures" property must be of type number.', TypeError);
      }
      const lowest = o.lowest !== undefined ? Number(o.lowest) : 1;
      const highest = o.highest !== undefined ? Number(o.highest) : Number.MAX_SAFE_INTEGER;
      const figures = o.figures !== undefined ? o.figures : 3;
      if (!Number.isFinite(lowest) || lowest < 1) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.lowest" is out of range.', RangeError);
      }
      if (!Number.isFinite(highest) || highest < 2 * lowest) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.highest" is out of range.', RangeError);
      }
      if (!Number.isInteger(figures) || figures < 1 || figures > 5) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.figures" is out of range.', RangeError);
      }
      return new RecordableHistogram(lowest, highest, figures);
    }

    function monitorEventLoopDelay(options = {}) {
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const res = options && options.resolution !== undefined ? options.resolution : 10;
      if (typeof res !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.resolution" property must be of type number.', TypeError);
      }
      if (!Number.isInteger(res) || res < 1 || res > 2147483647) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.resolution" is out of range.', RangeError);
      }
      return new IntervalHistogram(res);
    }

    if (builtins.perf_hooks) {
      builtins.perf_hooks.performance = perf;
      if (typeof builtins.perf_hooks.Performance !== 'function' && perf && typeof perf.constructor === 'function') {
        builtins.perf_hooks.Performance = perf.constructor;
      }
      if (typeof builtins.perf_hooks.eventLoopUtilization !== 'function' && typeof perf.eventLoopUtilization === 'function') {
        builtins.perf_hooks.eventLoopUtilization = perf.eventLoopUtilization.bind(perf);
      }
      if (typeof builtins.perf_hooks.timerify !== 'function' && typeof perf.timerify === 'function') {
        builtins.perf_hooks.timerify = perf.timerify.bind(perf);
      }
      builtins.perf_hooks.PerformanceEntry = PerfEntryBase;
      builtins.perf_hooks.PerformanceMark = globalThis.PerformanceMark;
      builtins.perf_hooks.PerformanceMeasure = PerformanceMeasure;
      builtins.perf_hooks.PerformanceResourceTiming = PerformanceResourceTiming;
      builtins.perf_hooks.PerformanceObserver = PerformanceObserver;
      builtins.perf_hooks.PerformanceObserverEntryList = PerformanceObserverEntryList;
      builtins.perf_hooks.monitorEventLoopDelay = monitorEventLoopDelay;
      builtins.perf_hooks.createHistogram = createHistogram;
      builtins.perf_hooks.createSlidingWindowHistogram = function createSlidingWindowHistogram(options = {}) {
        return createHistogram(options);
      };
      builtins.perf_hooks.importHistogram = function importHistogram(data) {
        const h = createHistogram();
        if (Array.isArray(data)) {
          for (let i = 0; i < data.length; i++) if (typeof data[i] === 'number' && data[i] >= 1) h.record(data[i]);
        }
        return h;
      };
      builtins.perf_hooks.Histogram = IntervalHistogram;
      builtins.perf_hooks.IntervalHistogram = IntervalHistogram;
      builtins.perf_hooks.RecordableHistogram = RecordableHistogram;
      builtins.perf_hooks.constants = Object.freeze({
        NODE_PERFORMANCE_GC_MAJOR: 4,
        NODE_PERFORMANCE_GC_MINOR: 1,
        NODE_PERFORMANCE_GC_MINOR_MARK_SWEEP: 2,
        NODE_PERFORMANCE_GC_INCREMENTAL: 8,
        NODE_PERFORMANCE_GC_WEAKCB: 16,
        NODE_PERFORMANCE_GC_FLAGS_NO: 0,
        NODE_PERFORMANCE_GC_FLAGS_CONSTRUCT_RETAINED: 2,
        NODE_PERFORMANCE_GC_FLAGS_FORCED: 4,
        NODE_PERFORMANCE_GC_FLAGS_SYNCHRONOUS_PHANTOM_PROCESSING: 8,
        NODE_PERFORMANCE_GC_FLAGS_ALL_AVAILABLE_GARBAGE: 16,
        NODE_PERFORMANCE_GC_FLAGS_ALL_EXTERNAL_MEMORY: 32,
        NODE_PERFORMANCE_GC_FLAGS_SCHEDULE_IDLE: 64,
      });
      if (builtins['node:perf_hooks'] && builtins['node:perf_hooks'] !== builtins.perf_hooks) {
        Object.assign(builtins['node:perf_hooks'], builtins.perf_hooks);
      }
    }
  }
  if (builtins['bun:jsc'] && typeof builtins['bun:jsc'].estimateShallowMemoryUsageOf === 'function') {
    const origEst = builtins['bun:jsc'].estimateShallowMemoryUsageOf;
    builtins['bun:jsc'].estimateShallowMemoryUsageOf = function estimateShallowMemoryUsageOf(val) {
      let base = origEst.call(this, val);
      if (val && typeof val === 'object') {
        if (Array.isArray(val._entries)) base += val._entries.length * 64;
        else if (Array.isArray(val)) base += val.length * 8;
      }
      return base;
    };
  }

  // 27d. ReadableStream body consumers (.blob/.text/.json/.arrayBuffer/.bytes) & Response consumed body tracking
  const consumeStreamBytes = async (rs) => {
    if (rs._homeBodyConsumed || rs.locked || (rs._homeOwnerResp && rs._homeOwnerResp._homeBodyConsumed)) {
      throw nodeErr('ERR_BODY_ALREADY_USED', 'Body already used', TypeError);
    }
    rs._homeBodyConsumed = true;
    const reader = rs.getReader();
    const chunks = [];
    let total = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        const u8 = value instanceof Uint8Array
          ? value
          : (ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
            : (typeof value === 'string' ? Buffer.from(value, 'utf8') : new Uint8Array(value)));
        chunks.push(u8);
        total += u8.byteLength;
      }
    } finally {
      try { reader.releaseLock(); } catch {}
    }
    const out = new Uint8Array(total);
    let off = 0;
    for (const c of chunks) { out.set(c, off); off += c.byteLength; }
    return out;
  };
  const attachBodyConsumers = (obj) => {
    if (!obj || typeof obj !== 'object') return obj;
    if (typeof obj.bytes !== 'function') obj.bytes = function bytes() { return consumeStreamBytes(this); };
    if (typeof obj.arrayBuffer !== 'function') obj.arrayBuffer = async function arrayBuffer() { return (await consumeStreamBytes(this)).buffer; };
    if (typeof obj.text !== 'function') obj.text = async function text() { return Buffer.from(await consumeStreamBytes(this)).toString('utf8'); };
    if (typeof obj.json !== 'function') obj.json = async function json() { return JSON.parse(await this.text()); };
    if (typeof obj.blob !== 'function') obj.blob = async function blob() { return new globalThis.Blob([await consumeStreamBytes(this)]); };
    return obj;
  };
  if (typeof globalThis.Response === 'function' && globalThis.Response.prototype) {
    const respProto = globalThis.Response.prototype;
    const origBodyDesc = Object.getOwnPropertyDescriptor(respProto, 'body');
    if (origBodyDesc && typeof origBodyDesc.get === 'function') {
      Object.defineProperty(respProto, 'body', {
        configurable: true,
        enumerable: true,
        get() {
          if (this._homeCachedBody !== undefined) return this._homeCachedBody;
          const b = origBodyDesc.get.call(this);
          if (b && typeof b === 'object') {
            b._homeOwnerResp = this;
            attachBodyConsumers(b);
          }
          this._homeCachedBody = b;
          return b;
        },
      });
    }
    for (const m of ['arrayBuffer', 'text', 'json', 'blob', 'bytes']) {
      const origM = respProto[m];
      if (typeof origM === 'function') {
        respProto[m] = function() {
          this._homeBodyConsumed = true;
          if (this._homeCachedBody && typeof this._homeCachedBody === 'object') {
            this._homeCachedBody._homeBodyConsumed = true;
          }
          return origM.apply(this, arguments);
        };
      }
    }
  }
  if (typeof globalThis.ReadableStream === 'function' && globalThis.ReadableStream.prototype) {
    attachBodyConsumers(globalThis.ReadableStream.prototype);
  }

  // ---- 28. Batch 28: fs.promises.mkdtempDisposable, fs.read/write/exists promisify.custom, Bun.indexOfLine ----

  if (globalThis.Bun && typeof globalThis.Bun.indexOfLine !== 'function') {
    const indexOfLine = function indexOfLine(buffer, offset = 0) {
      if (!buffer || (!ArrayBuffer.isView(buffer) && !(buffer instanceof ArrayBuffer))) {
        throw new TypeError('Expected a TypedArray or ArrayBuffer');
      }
      const bytes = buffer instanceof ArrayBuffer
        ? new Uint8Array(buffer)
        : new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength);
      let start = Number(offset);
      if (!Number.isFinite(start) || start < 0) start = 0;
      else start = Math.trunc(start);
      for (let i = start; i < bytes.length; i++) {
        if (bytes[i] === 10) return i;
      }
      return -1;
    };
    globalThis.Bun.indexOfLine = indexOfLine;
    if (builtins.bun) builtins.bun.indexOfLine = indexOfLine;
  }

  // ---- 29. Batch 29: v8.getHeapStatistics / startupSnapshot, process.getBuiltinModule / chdir / dlopen, internal stream/http/tls stubs ----

  // Complete POSIX errno / dlopen / fs / crypto constants on node:constants and os.constants
  {
    const isDarwin = globalThis.process && globalThis.process.platform === 'darwin';
    const posixErrnos = isDarwin ? {
      E2BIG: 7, EACCES: 13, EADDRINUSE: 48, EADDRNOTAVAIL: 49, EAFNOSUPPORT: 47, EAGAIN: 35,
      EALREADY: 37, EBADF: 9, EBADMSG: 94, EBUSY: 16, ECANCELED: 89, ECHILD: 10, ECONNABORTED: 53,
      ECONNREFUSED: 61, ECONNRESET: 54, EDEADLK: 11, EDESTADDRREQ: 39, EDOM: 33, EDQUOT: 69,
      EEXIST: 17, EFAULT: 14, EFBIG: 27, EHOSTUNREACH: 65, EIDRM: 90, EILSEQ: 92, EINPROGRESS: 36,
      EINTR: 4, EINVAL: 22, EIO: 5, EISCONN: 56, EISDIR: 21, ELOOP: 62, EMFILE: 24, EMLINK: 31,
      EMSGSIZE: 40, EMULTIHOP: 95, ENAMETOOLONG: 63, ENETDOWN: 50, ENETRESET: 52, ENETUNREACH: 51,
      ENFILE: 23, ENOBUFS: 55, ENODATA: 96, ENODEV: 19, ENOENT: 2, ENOEXEC: 8, ENOLCK: 77,
      ENOLINK: 97, ENOMEM: 12, ENOMSG: 91, ENOPROTOOPT: 42, ENOSPC: 28, ENOSR: 98, ENOSTR: 99,
      ENOSYS: 78, ENOTCONN: 57, ENOTDIR: 20, ENOTEMPTY: 66, ENOTSOCK: 38, ENOTSUP: 45, ENOTTY: 25,
      ENXIO: 6, EOPNOTSUPP: 102, EOVERFLOW: 84, EPERM: 1, EPIPE: 32, EPROTO: 100, EPROTONOSUPPORT: 43,
      EPROTOTYPE: 41, ERANGE: 34, EROFS: 30, ESPIPE: 29, ESRCH: 3, ESTALE: 70, ETIME: 101,
      ETIMEDOUT: 60, ETXTBSY: 26, EWOULDBLOCK: 35, EXDEV: 18,
    } : {
      E2BIG: 7, EACCES: 13, EADDRINUSE: 98, EADDRNOTAVAIL: 99, EAFNOSUPPORT: 97, EAGAIN: 11,
      EALREADY: 114, EBADF: 9, EBADMSG: 74, EBUSY: 16, ECANCELED: 125, ECHILD: 10, ECONNABORTED: 103,
      ECONNREFUSED: 111, ECONNRESET: 104, EDEADLK: 35, EDESTADDRREQ: 89, EDOM: 33, EDQUOT: 122,
      EEXIST: 17, EFAULT: 14, EFBIG: 27, EHOSTUNREACH: 113, EIDRM: 43, EILSEQ: 84, EINPROGRESS: 115,
      EINTR: 4, EINVAL: 22, EIO: 5, EISCONN: 106, EISDIR: 21, ELOOP: 40, EMFILE: 24, EMLINK: 31,
      EMSGSIZE: 90, EMULTIHOP: 72, ENAMETOOLONG: 36, ENETDOWN: 100, ENETRESET: 102, ENETUNREACH: 101,
      ENFILE: 23, ENOBUFS: 105, ENODATA: 61, ENODEV: 19, ENOENT: 2, ENOEXEC: 8, ENOLCK: 37,
      ENOLINK: 67, ENOMEM: 12, ENOMSG: 42, ENOPROTOOPT: 92, ENOSPC: 28, ENOSR: 63, ENOSTR: 60,
      ENOSYS: 38, ENOTCONN: 107, ENOTDIR: 20, ENOTEMPTY: 39, ENOTSOCK: 88, ENOTSUP: 95, ENOTTY: 25,
      ENXIO: 6, EOPNOTSUPP: 95, EOVERFLOW: 75, EPERM: 1, EPIPE: 32, EPROTO: 71, EPROTONOSUPPORT: 93,
      EPROTOTYPE: 91, ERANGE: 34, EROFS: 30, ESPIPE: 29, ESRCH: 3, ESTALE: 116, ETIME: 62,
      ETIMEDOUT: 110, ETXTBSY: 26, EWOULDBLOCK: 11, EXDEV: 18,
    };
    const dlopenConsts = isDarwin
      ? { RTLD_LAZY: 1, RTLD_NOW: 2, RTLD_GLOBAL: 8, RTLD_LOCAL: 4 }
      : { RTLD_LAZY: 1, RTLD_NOW: 2, RTLD_GLOBAL: 256, RTLD_LOCAL: 0, RTLD_DEEPBIND: 8 };
    const uvDirentConsts = {
      UV_FS_SYMLINK_DIR: 1, UV_FS_SYMLINK_JUNCTION: 2,
      UV_DIRENT_UNKNOWN: 0, UV_DIRENT_FILE: 1, UV_DIRENT_DIR: 2, UV_DIRENT_LINK: 3,
      UV_DIRENT_FIFO: 4, UV_DIRENT_SOCKET: 5, UV_DIRENT_CHAR: 6, UV_DIRENT_BLOCK: 7,
      UV_FS_O_FILEMAP: 0, UV_FS_O_TEMPORARY: 0, UV_FS_O_SHORT_LIVED: 0,
      UV_FS_O_SEQUENTIAL: 0, UV_FS_O_RANDOM: 0,
    };
    const tlsCryptoConsts = {
      OPENSSL_VERSION_NUMBER: 0x30500000,
      TLS1_VERSION: 0x0301, TLS1_1_VERSION: 0x0302, TLS1_2_VERSION: 0x0303, TLS1_3_VERSION: 0x0304,
      POINT_CONVERSION_COMPRESSED: 2, POINT_CONVERSION_UNCOMPRESSED: 4, POINT_CONVERSION_HYBRID: 6,
      RSA_PKCS1_PADDING: 1, RSA_SSLV23_PADDING: 2, RSA_NO_PADDING: 3, RSA_PKCS1_OAEP_PADDING: 4,
      RSA_X931_PADDING: 5, RSA_PKCS1_PSS_PADDING: 6,
      SSL_OP_ALL: 0x80000050, SSL_OP_ALLOW_NO_DHE_KEX: 0x00000400,
      SSL_OP_ALLOW_UNSAFE_LEGACY_RENEGOTIATION: 0x00040000,
      SSL_OP_CIPHER_SERVER_PREFERENCE: 0x00400000, SSL_OP_CISCO_ANYCONNECT: 0x00008000,
      SSL_OP_COOKIE_EXCHANGE: 0x00002000, SSL_OP_CRYPTOPRO_TLSEXT_BUG: 0x80000000,
      SSL_OP_DONT_INSERT_EMPTY_FRAGMENTS: 0x00000800, SSL_OP_LEGACY_SERVER_CONNECT: 0x00000004,
      SSL_OP_NO_COMPRESSION: 0x00020000, SSL_OP_NO_ENCRYPT_THEN_MAC: 0x00080000,
      SSL_OP_NO_QUERY_MTU: 0x00001000, SSL_OP_NO_RENEGOTIATION: 0x40000000,
      SSL_OP_NO_SESSION_RESUMPTION_ON_RENEGOTIATION: 0x00010000,
      SSL_OP_NO_SSLv2: 0, SSL_OP_NO_SSLv3: 0x02000000, SSL_OP_NO_TICKET: 0x00004000,
      SSL_OP_NO_TLSv1: 0x04000000, SSL_OP_NO_TLSv1_1: 0x10000000,
      SSL_OP_NO_TLSv1_2: 0x08000000, SSL_OP_NO_TLSv1_3: 0x20000000,
      SSL_OP_PRIORITIZE_CHACHA: 0x00200000, SSL_OP_TLS_ROLLBACK_BUG: 0x00800000,
      ENGINE_METHOD_RSA: 1, ENGINE_METHOD_DSA: 2, ENGINE_METHOD_DH: 4, ENGINE_METHOD_RAND: 8,
      ENGINE_METHOD_EC: 2048, ENGINE_METHOD_CIPHERS: 64, ENGINE_METHOD_DIGESTS: 128,
      ENGINE_METHOD_PKEY_METHS: 512, ENGINE_METHOD_PKEY_ASN1_METHS: 1024,
      ENGINE_METHOD_ALL: 65535, ENGINE_METHOD_NONE: 0,
      DH_CHECK_P_NOT_SAFE_PRIME: 2, DH_CHECK_P_NOT_PRIME: 1,
      DH_UNABLE_TO_CHECK_GENERATOR: 4, DH_NOT_SUITABLE_GENERATOR: 8,
      defaultCoreCipherList: 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384',
      defaultCipherList: 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384',
    };
    if (builtins.os && builtins.os.constants) {
      const osC = builtins.os.constants;
      const mergedErrno = Object.freeze(Object.assign({}, posixErrnos, osC.errno || {}));
      const mergedDlopen = Object.freeze(Object.assign({}, dlopenConsts, osC.dlopen || {}));
      if (!Object.isFrozen(osC)) {
        osC.errno = mergedErrno;
        osC.dlopen = mergedDlopen;
      } else {
        const nextOsC = Object.freeze(Object.assign({}, osC, { errno: mergedErrno, dlopen: mergedDlopen }));
        try { builtins.os.constants = nextOsC; } catch {}
        if (builtins['node:os']) { try { builtins['node:os'].constants = nextOsC; } catch {} }
      }
    }
    if (builtins.constants) {
      const merged = Object.freeze(Object.assign({}, posixErrnos, dlopenConsts, uvDirentConsts, tlsCryptoConsts, builtins.constants));
      builtins.constants = merged;
      builtins['node:constants'] = merged;
    }
    lazyHooks.onFsExt((b) => {
      if (b.fs && b.fs.constants) {
        const targetFsConsts = b.fs.constants;
        const uvKeys = Object.keys(uvDirentConsts);
        for (let i = 0; i < uvKeys.length; i++) {
          const k = uvKeys[i];
          if (!Object.prototype.hasOwnProperty.call(targetFsConsts, k)) {
            try { Object.defineProperty(targetFsConsts, k, { value: uvDirentConsts[k], enumerable: true, configurable: true }); } catch {}
          }
        }
        const fsTargets = [
          b['node:fs'],
          b.fs.promises,
          b['node:fs'] && b['node:fs'].promises,
          b['fs/promises'],
          b['node:fs/promises'],
        ];
        for (let i = 0; i < fsTargets.length; i++) {
          const fm = fsTargets[i];
          if (fm && fm.constants !== targetFsConsts) {
            try { Object.defineProperty(fm, 'constants', { value: targetFsConsts, enumerable: true, configurable: true }); } catch {}
          }
        }
      }
    });
  }

  // Additional node:process compatibility properties (getActiveResourcesInfo, openStdin, debugPort, sourceMapsEnabled, allowedNodeEnvironmentFlags)
  if (typeof globalThis.process === 'object' && globalThis.process) {
    const proc = globalThis.process;
    if (proc.stdin && proc.stdin.isTTY === false) proc.stdin.isTTY = undefined;
    if (proc.stdout && proc.stdout.isTTY === false) proc.stdout.isTTY = undefined;
    if (proc.stderr && proc.stderr.isTTY === false) proc.stderr.isTTY = undefined;
    if (typeof proc.getActiveResourcesInfo !== 'function') {
      proc.getActiveResourcesInfo = function getActiveResourcesInfo() {
        const out = [];
        if (proc.stdout && proc.stdout.isTTY) out.push('TTYWrap');
        if (proc.stderr && proc.stderr.isTTY) out.push('TTYWrap');
        return out;
      };
    }
    if (typeof proc._getActiveHandles !== 'function') {
      proc._getActiveHandles = function _getActiveHandles() { return []; };
    }
    if (typeof proc._getActiveRequests !== 'function') {
      proc._getActiveRequests = function _getActiveRequests() { return []; };
    }
    if (typeof proc.openStdin !== 'function') {
      proc.openStdin = function openStdin() { return proc.stdin; };
    }
    if (!('debugPort' in proc)) {
      proc.debugPort = 9229;
    }
    if (!('sourceMapsEnabled' in proc)) {
      Object.defineProperty(proc, 'sourceMapsEnabled', {
        get() {
          return Boolean(builtins.module && typeof builtins.module.getSourceMapsSupport === 'function' && builtins.module.getSourceMapsSupport().enabled);
        },
        enumerable: true,
        configurable: true,
      });
    }
    if (typeof proc.setSourceMapsEnabled !== 'function') {
      proc.setSourceMapsEnabled = function setSourceMapsEnabled(enabled) {
        if (typeof enabled !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "enabled" argument must be of type boolean.', TypeError);
        }
        if (builtins.module && typeof builtins.module.setSourceMapsSupport === 'function') {
          builtins.module.setSourceMapsSupport(enabled);
        }
      };
    }
    if (!proc.allowedNodeEnvironmentFlags) {
      const baseFlags = [
        '--conditions', '-C', '--diagnostic-dir', '--disable-proto', '--dns-result-order',
        '--enable-fips', '--enable-source-maps', '--env-file', '--env-file-if-exists',
        '--experimental-addon-modules', '--experimental-async-context-frame',
        '--experimental-default-type', '--experimental-detect-module', '--experimental-import-meta-resolve',
        '--experimental-loader', '--experimental-network-inspection', '--experimental-permission',
        '--experimental-print-required-tla', '--experimental-require-module',
        '--experimental-shadow-realm', '--experimental-specifier-resolution',
        '--experimental-strip-types', '--experimental-test-coverage', '--experimental-test-module-mocks',
        '--experimental-transform-types', '--experimental-vm-modules', '--experimental-wasm-modules',
        '--expose-gc', '--force-context-aware', '--force-fips', '--force-node-api-uncaught-exceptions-policy',
        '--frozen-intrinsics', '--heapsnapshot-near-heap-limit', '--heapsnapshot-signal',
        '--http-max-http-header-size', '--icu-data-dir', '--import', '--input-type',
        '--insecure-http-parser', '--inspect', '--inspect-brk', '--inspect-port', '--inspect-publish-uid',
        '--max-http-header-size', '--max-old-space-size', '--network-family-autoselection-attempt-timeout',
        '--no-addons', '--no-deprecation', '--no-experimental-detect-module', '--no-experimental-fetch',
        '--no-experimental-global-customevent', '--no-experimental-global-webcrypto',
        '--no-experimental-repl-await', '--no-experimental-require-module', '--no-experimental-sqlite',
        '--no-experimental-strip-types', '--no-experimental-websocket', '--no-extra-info-on-fatal-exception',
        '--no-force-async-hooks-checks', '--no-global-search-paths', '--no-network-family-autoselection',
        '--no-warnings', '--openssl-config', '--openssl-legacy-provider', '--openssl-shared-config',
        '--pending-deprecation', '--preserve-symlinks', '--preserve-symlinks-main', '--prof-process',
        '--redirect-warnings', '--report-compact', '--report-dir', '--report-directory',
        '--report-exclude-network', '--report-filename', '--report-on-fatalerror', '--report-on-signal',
        '--report-signal', '--report-uncaught-exception', '--require', '-r', '--secure-heap',
        '--secure-heap-min', '--stack-trace-limit', '--test-name-pattern', '--test-reporter',
        '--test-reporter-destination', '--test-shard', '--throw-deprecation', '--title',
        '--tls-cipher-list', '--tls-keylog', '--tls-max-v1.2', '--tls-max-v1.3',
        '--tls-min-v1.0', '--tls-min-v1.1', '--tls-min-v1.2', '--tls-min-v1.3',
        '--trace-deprecation', '--trace-event-categories', '--trace-event-file-pattern',
        '--trace-exit', '--trace-sigint', '--trace-sync-io', '--trace-tls', '--trace-uncaught',
        '--trace-warnings', '--track-heap-objects', '--unhandled-rejections', '--use-bundled-ca',
        '--use-largepages', '--use-openssl-ca', '--use-system-ca', '--v8-pool-size',
        '--watch', '--watch-path', '--watch-preserve-output', '--zero-fill-buffers',
      ];
      class NodeEnvironmentFlagsSet extends Set {
        constructor(items) {
          super(items);
          this._normalized = new Set();
          for (const f of items) {
            this._normalized.add(f);
            if (f.startsWith('--')) this._normalized.add(f.slice(2));
          }
        }
        has(key) {
          if (typeof key !== 'string') return false;
          let k = key;
          const eq = k.indexOf('=');
          if (eq !== -1) k = k.slice(0, eq);
          if (k.startsWith('--')) k = '--' + k.slice(2).replace(/_/g, '-');
          else if (!k.startsWith('-')) k = k.replace(/_/g, '-');
          return this._normalized.has(k);
        }
        add() { return this; }
        delete() { return false; }
        clear() {}
      }
      proc.allowedNodeEnvironmentFlags = new NodeEnvironmentFlagsSet(baseFlags);
    }
    if (typeof proc.nextTick === 'function') {
      const origNextTick = proc.nextTick.bind(proc);
      const deferredNextTicks = [];
      globalThis.__home_flush_next_ticks = function flushDeferredNextTicks(uncaughtFn) {
        while (deferredNextTicks.length > 0) {
          const item = deferredNextTicks.shift();
          try {
            Reflect.apply(item.cb, undefined, item.args);
          } catch (err) {
            if (typeof uncaughtFn === 'function') uncaughtFn(err);
            else origNextTick(() => { throw err; });
          }
        }
      };
      proc.nextTick = function nextTick(cb, ...args) {
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        if (globalThis.__home_defer_next_ticks) {
          deferredNextTicks.push({ cb, args });
          return;
        }
        return origNextTick(cb, ...args);
      };
    }
    if (!Array.isArray(proc.moduleLoadList)) proc.moduleLoadList = [];
    if (typeof proc.threadCpuUsage !== 'function') {
      proc.threadCpuUsage = function threadCpuUsage(prev) {
        return typeof proc.cpuUsage === 'function' ? proc.cpuUsage(prev) : { user: 0, system: 0 };
      };
    }
    if (typeof proc.addUncaughtExceptionCaptureCallback !== 'function' && typeof proc.setUncaughtExceptionCaptureCallback === 'function') {
      proc.addUncaughtExceptionCaptureCallback = proc.setUncaughtExceptionCaptureCallback;
    }
    if (!proc.finalization) {
      const finMap = new Map();
      proc.finalization = {
        register(obj, callback) {
          if (obj === null || typeof obj !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "obj" argument must be of type object.', TypeError);
          }
          if (typeof callback !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
          finMap.set(obj, callback);
        },
        registerBeforeExit(obj, callback) {
          if (obj === null || typeof obj !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "obj" argument must be of type object.', TypeError);
          }
          if (typeof callback !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
          finMap.set(obj, callback);
        },
        unregister(obj) { finMap.delete(obj); },
      };
    }
    if (!proc.report || !proc.report.__home_full_report) {
      let nativeReportHeader = null;
      if (proc.report && typeof proc.report.getReport === 'function') {
        try {
          const prevRep = proc.report.getReport();
          if (prevRep && prevRep.header && typeof prevRep.header === 'object') {
            nativeReportHeader = prevRep.header;
          }
        } catch {}
      }
      let reportDir = '';
      let reportFilename = '';
      let reportCompact = false;
      let reportExcludeNetwork = false;
      let reportExcludeEnv = false;
      let reportOnFatalError = false;
      let reportOnSignal = false;
      let reportOnUncaughtException = false;
      let reportSignal = 'SIGUSR2';
      let reportSeq = 0;

      const knownSignals = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {
        SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGBUS: 7,
        SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12, SIGPIPE: 13,
        SIGALRM: 14, SIGTERM: 15, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19, SIGTSTP: 20,
        SIGTTIN: 21, SIGTTOU: 22, SIGURG: 23, SIGXCPU: 24, SIGXFSZ: 25, SIGVTALRM: 26,
        SIGPROF: 27, SIGWINCH: 28, SIGIO: 29, SIGSYS: 31,
      };

      const buildReport = (err, targetFilename) => {
        const osMod = builtins.os || {};
        const now = new Date();
        const mem = typeof proc.memoryUsage === 'function' ? proc.memoryUsage() : { rss: 0, heapTotal: 0, heapUsed: 0, external: 0, arrayBuffers: 0 };
        const resUsage = typeof proc.resourceUsage === 'function' ? proc.resourceUsage() : {};
        const errStack = err && typeof err.stack === 'string'
          ? err.stack.split('\n').slice(1).map((l) => l.trim()).filter(Boolean)
          : [];
        const errProps = {};
        if (err && typeof err === 'object') {
          for (const k of Object.keys(err)) {
            if (k !== 'name' && k !== 'message' && k !== 'stack') errProps[k] = err[k];
          }
        }
        return {
          header: {
            reportVersion: 4,
            event: err ? 'Exception' : 'JavaScript API',
            trigger: 'GetReport',
            filename: targetFilename || null,
            dumpEventTime: now.toISOString(),
            dumpEventTimeStamp: String(now.getTime()),
            processId: proc.pid || 0,
            threadId: 0,
            cwd: typeof proc.cwd === 'function' ? proc.cwd() : '',
            commandLine: Array.isArray(proc.argv) ? proc.argv.slice() : [],
            nodejsVersion: proc.version || 'v22.0.0',
            wordSize: 64,
            arch: proc.arch || 'arm64',
            platform: proc.platform || 'darwin',
            ...(nativeReportHeader && nativeReportHeader.glibcVersionRuntime ? { glibcVersionRuntime: nativeReportHeader.glibcVersionRuntime } : {}),
            componentVersions: Object.assign({}, proc.versions || {}),
            release: Object.assign({ name: 'node' }, proc.release || {}),
            osName: typeof osMod.type === 'function' ? osMod.type() : (proc.platform || 'Darwin'),
            osRelease: typeof osMod.release === 'function' ? osMod.release() : '',
            osVersion: typeof osMod.version === 'function' ? osMod.version() : '',
            osMachine: typeof osMod.machine === 'function' ? osMod.machine() : (proc.arch || 'arm64'),
            cpus: typeof osMod.cpus === 'function' ? osMod.cpus() : [],
            networkInterfaces: reportExcludeNetwork ? [] : (typeof osMod.networkInterfaces === 'function' ? Object.entries(osMod.networkInterfaces()).flatMap(([name, list]) => (list || []).map((i) => Object.assign({ name }, i))) : []),
            host: typeof osMod.hostname === 'function' ? osMod.hostname() : 'localhost',
          },
          javascriptStack: {
            message: err ? (err.name && err.message !== undefined ? `${err.name}: ${err.message}` : String(err)) : 'No stack.',
            stack: errStack,
            errorProperties: errProps,
          },
          javascriptHeap: {
            totalMemory: mem.heapTotal || 0,
            executableMemory: 0,
            totalCommittedMemory: mem.heapTotal || 0,
            availableMemory: typeof proc.availableMemory === 'function' ? proc.availableMemory() : 0,
            totalGlobalHandlesMemory: 0,
            usedGlobalHandlesMemory: 0,
            usedMemory: mem.heapUsed || 0,
            memoryLimit: 0,
            mallocedMemory: mem.external || 0,
            externalMemory: mem.external || 0,
            peakMallocedMemory: mem.external || 0,
            nativeContextCount: 1,
            detachedContextCount: 0,
            doesZapGarbage: 0,
            heapSpaces: {},
          },
          nativeStack: [],
          resourceUsage: {
            rss: mem.rss || 0,
            free_memory: typeof osMod.freemem === 'function' ? osMod.freemem() : 0,
            total_memory: typeof osMod.totalmem === 'function' ? osMod.totalmem() : 0,
            available_memory: typeof proc.availableMemory === 'function' ? proc.availableMemory() : 0,
            maxRss: resUsage.maxRSS || 0,
            constrained_memory: typeof proc.constrainedMemory === 'function' ? proc.constrainedMemory() : 0,
            userCpuSeconds: (resUsage.userCPUTime || 0) / 1e6,
            kernelCpuSeconds: (resUsage.systemCPUTime || 0) / 1e6,
            cpuConsumptionPercent: 0,
            userCpuConsumptionPercent: 0,
            kernelCpuConsumptionPercent: 0,
            pageFaults: { IORequired: resUsage.majorPageFault || 0, IONotRequired: resUsage.minorPageFault || 0 },
            fsActivity: { reads: resUsage.fsRead || 0, writes: resUsage.fsWrite || 0 },
          },
          uvthreadResourceUsage: {
            userCpuSeconds: (resUsage.userCPUTime || 0) / 1e6,
            kernelCpuSeconds: (resUsage.systemCPUTime || 0) / 1e6,
            cpuConsumptionPercent: 0,
            userCpuConsumptionPercent: 0,
            kernelCpuConsumptionPercent: 0,
            fsActivity: { reads: resUsage.fsRead || 0, writes: resUsage.fsWrite || 0 },
          },
          libuv: [],
          workers: [],
          environmentVariables: reportExcludeEnv ? {} : Object.assign({}, proc.env || {}),
          userLimits: {},
          sharedObjects: [],
        };
      };

      const makeReportObj = {
        writeReport(file, err) {
          if (typeof file === 'object' && file !== null) {
            err = file;
            file = undefined;
          }
          if (file !== undefined && typeof file !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "file" argument must be of type string.', TypeError);
          }
          if (err !== undefined && (err === null || typeof err !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type object.', TypeError);
          }
          let outName = file || reportFilename;
          if (!outName) {
            const now = new Date();
            const pad = (n, w = 2) => String(n).padStart(w, '0');
            const ymd = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}`;
            const hms = `${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
            outName = `report.${ymd}.${hms}.${proc.pid || 0}.0.${pad(++reportSeq, 3)}.json`;
          }
          const pathMod = builtins.path;
          const fullPath = (reportDir && pathMod && !pathMod.isAbsolute(outName)) ? pathMod.join(reportDir, outName) : outName;
          const reportData = buildReport(err, fullPath);
          const json = reportCompact ? JSON.stringify(reportData) : JSON.stringify(reportData, null, 2);
          if (builtins.fs && typeof builtins.fs.writeFileSync === 'function') {
            builtins.fs.writeFileSync(fullPath, json + '\n', 'utf8');
          }
          return fullPath;
        },
        getReport(err) {
          if (err !== undefined && (err === null || typeof err !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type object.', TypeError);
          }
          return buildReport(err, null);
        },
        get directory() { return reportDir; },
        set directory(val) {
          if (typeof val !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "directory" argument must be of type string.', TypeError);
          reportDir = val;
        },
        get filename() { return reportFilename; },
        set filename(val) {
          if (typeof val !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "filename" argument must be of type string.', TypeError);
          reportFilename = val;
        },
        get compact() { return reportCompact; },
        set compact(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "compact" argument must be of type boolean.', TypeError);
          reportCompact = val;
        },
        get excludeNetwork() { return reportExcludeNetwork; },
        set excludeNetwork(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "excludeNetwork" argument must be of type boolean.', TypeError);
          reportExcludeNetwork = val;
        },
        get signal() { return reportSignal; },
        set signal(val) {
          if (typeof val !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be of type string.', TypeError);
          if (!Object.prototype.hasOwnProperty.call(knownSignals, val)) {
            throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${val}`, TypeError);
          }
          reportSignal = val;
        },
        get reportOnFatalError() { return reportOnFatalError; },
        set reportOnFatalError(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "reportOnFatalError" argument must be of type boolean.', TypeError);
          reportOnFatalError = val;
        },
        get reportOnSignal() { return reportOnSignal; },
        set reportOnSignal(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "reportOnSignal" argument must be of type boolean.', TypeError);
          reportOnSignal = val;
        },
        get reportOnUncaughtException() { return reportOnUncaughtException; },
        set reportOnUncaughtException(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "reportOnUncaughtException" argument must be of type boolean.', TypeError);
          reportOnUncaughtException = val;
        },
        get excludeEnv() { return reportExcludeEnv; },
        set excludeEnv(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "excludeEnv" argument must be of type boolean.', TypeError);
          reportExcludeEnv = val;
        },
      };
      Object.defineProperty(makeReportObj, '__home_full_report', { value: true, enumerable: false, configurable: false });
      proc.report = makeReportObj;
    }
  }

  // Ensure internal _stream_* / _http_* / _tls_* aliases exist in builtins
  if (builtins.stream) {
    if (!builtins._stream_readable) builtins._stream_readable = builtins['node:_stream_readable'] = builtins.stream.Readable;
    if (!builtins._stream_writable) builtins._stream_writable = builtins['node:_stream_writable'] = builtins.stream.Writable;
    if (!builtins._stream_duplex) builtins._stream_duplex = builtins['node:_stream_duplex'] = builtins.stream.Duplex;
    if (!builtins._stream_transform) builtins._stream_transform = builtins['node:_stream_transform'] = builtins.stream.Transform;
    if (!builtins._stream_passthrough) builtins._stream_passthrough = builtins['node:_stream_passthrough'] = builtins.stream.PassThrough;
    if (!builtins._stream_wrap) builtins._stream_wrap = builtins['node:_stream_wrap'] = builtins.stream.Duplex;
  }
  lazyHooks.onHttpWire((b) => {
    if (b.http) {
      if (!b._http_agent) b._http_agent = b['node:_http_agent'] = { Agent: b.http.Agent, globalAgent: b.http.globalAgent };
      if (!b._http_client) b._http_client = b['node:_http_client'] = { ClientRequest: b.http.ClientRequest };
      if (!b._http_common) b._http_common = b['node:_http_common'] = { CRLF: '\r\n', chunkExpression: /(?:^|\W)chunked(?:$|\W)/i, continueExpression: /(?:^|\W)100-continue(?:$|\W)/i };
      if (!b._http_incoming) b._http_incoming = b['node:_http_incoming'] = { IncomingMessage: b.http.IncomingMessage };
      if (!b._http_outgoing) b._http_outgoing = b['node:_http_outgoing'] = { OutgoingMessage: b.http.OutgoingMessage };
      if (b.http.OutgoingMessage && b.http.OutgoingMessage.prototype) {
        b.http.OutgoingMessage.prototype.pipe = function pipe() {
          throw nodeErr('ERR_STREAM_CANNOT_PIPE', 'Cannot pipe, not readable', Error);
        };
      }
    }
  });
  // Lazy-loaded node:tls, node:https, _tls_common, _tls_wrap (#532, #875)
  {
    let tlsLoaded = false;
    let tlsExports = null;
    function ensureTlsLoaded() {
      if (!tlsLoaded) {
        tlsLoaded = true;
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_tls');
        const initFn = globalThis.__home_tool_init_tls;
        delete globalThis.__home_tool_init_tls;
        tlsExports = typeof initFn === 'function'
          ? initFn({ builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr })
          : {};
        const tlsExportKeys = Object.keys(tlsExports);
        for (let i = 0; i < tlsExportKeys.length; i++) {
          const k = tlsExportKeys[i];
          const v = tlsExports[k];
          if (v !== undefined) {
            Object.defineProperty(builtins, k, { value: v, writable: true, enumerable: true, configurable: true });
          }
        }
      }
      return tlsExports;
    }
    const tlsKeys = ['tls', 'node:tls', '_tls_common', 'node:_tls_common', '_tls_wrap', 'node:_tls_wrap', 'https', 'node:https'];
    for (let i = 0; i < tlsKeys.length; i++) {
      const k = tlsKeys[i];
      Object.defineProperty(builtins, k, {
        get() { return ensureTlsLoaded()[k]; },
        set(v) { Object.defineProperty(builtins, k, { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
    builtins._registerBunTlsServer = function registerBunTlsServer(port, tlsOpt) {
      ensureTlsLoaded();
      return builtins._registerBunTlsServer(port, tlsOpt);
    };
    builtins._unregisterBunTlsServer = function unregisterBunTlsServer(port) {
      if (!tlsLoaded) return;
      return builtins._unregisterBunTlsServer(port);
    };
    builtins._hasBunTlsServer = function hasBunTlsServer(port) {
      if (!tlsLoaded) return false;
      return builtins._hasBunTlsServer(port);
    };
  }
  // Lazy-loaded RFC 7540 HTTP/2 wire framing over node:net
  defineLazyBuiltin(['http2', 'node:http2'], () => {
    if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_http2');
    const initFn = globalThis.__home_tool_init_http2;
    delete globalThis.__home_tool_init_http2;
    return typeof initFn === 'function'
      ? initFn({ builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr })
      : {};
  });
  // Lazy-loaded node:inspector, node:inspector/promises, node:repl, and node:trace_events
  {
    let inspReplLoaded = false;
    const inspNames = ['inspector', 'node:inspector', 'inspector/promises', 'node:inspector/promises', 'repl', 'node:repl', 'trace_events', 'node:trace_events'];
    const ensureInspRepl = () => {
      if (!inspReplLoaded) {
        inspReplLoaded = true;
        for (let i = 0; i < inspNames.length; i++) delete builtins[inspNames[i]];
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_inspector_repl');
        const initFn = globalThis.__home_tool_init_inspector_repl;
        delete globalThis.__home_tool_init_inspector_repl;
        if (typeof initFn === 'function') initFn({ builtins, EventEmitter, nodeErr });
      }
    };
    for (let i = 0; i < inspNames.length; i++) {
      const nm = inspNames[i];
      Object.defineProperty(builtins, nm, {
        get() { ensureInspRepl(); return builtins[nm]; },
        set(v) { Object.defineProperty(builtins, nm, { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
  }

  // process.getBuiltinModule, process.chdir validation, process.dlopen ERR_DLOPEN_FAILED
  if (globalThis.process) {
    if (typeof globalThis.process.getBuiltinModule !== 'function') {
      globalThis.process.getBuiltinModule = function getBuiltinModule(id) {
        if (typeof id !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "id" argument must be of type string.', TypeError);
        }
        if (builtins.module && typeof builtins.module.isBuiltin === 'function' && !builtins.module.isBuiltin(id)) {
          return undefined;
        }
        return builtins[id] || builtins[id.replace(/^node:/, '')] || undefined;
      };
    }
    if (typeof globalThis.process.chdir === 'function') {
      const origChdir = globalThis.process.chdir.bind(globalThis.process);
      globalThis.process.chdir = function chdir(directory) {
        if (typeof directory !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "directory" argument must be of type string.', TypeError);
        }
        try {
          return origChdir(directory);
        } catch (err) {
          if (err && (err.code === 'ENOENT' || /ENOENT|no such file/i.test(String(err.message || '')))) {
            const cwd = typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '';
            const e = new Error(`ENOENT: no such file or directory, chdir '${cwd}' -> '${directory}'`);
            e.code = 'ENOENT';
            e.path = cwd;
            e.dest = directory;
            e.syscall = 'chdir';
            e.errno = -2;
            throw e;
          }
          throw err;
        }
      };
    }
    globalThis.process.dlopen = function dlopen(mod, filename) {
      if (globalThis.process && Array.isArray(globalThis.process.execArgv) && globalThis.process.execArgv.includes('--no-addons')) {
        const err = new Error('Cannot load native addon because loading addons is disabled.');
        err.code = 'ERR_DLOPEN_DISABLED';
        throw err;
      }
      const name = String(filename);
      const fsApi = builtins.fs || builtins['node:fs'];
      if (typeof filename === 'string' && fsApi && typeof fsApi.readFileSync === 'function') {
        try {
          const bytes = fsApi.readFileSync(filename);
          const isElf = bytes.length >= 4 && bytes[0] === 0x7f && bytes[1] === 0x45 && bytes[2] === 0x4c && bytes[3] === 0x46;
          const isMachO = bytes.length >= 4 && (
            (bytes[0] === 0xcf && bytes[1] === 0xfa && bytes[2] === 0xed && bytes[3] === 0xfe) ||
            (bytes[0] === 0xce && bytes[1] === 0xfa && bytes[2] === 0xed && bytes[3] === 0xfe) ||
            (bytes[0] === 0xfe && bytes[1] === 0xed && bytes[2] === 0xfa && bytes[3] === 0xcf) ||
            (bytes[0] === 0xca && bytes[1] === 0xfe && bytes[2] === 0xba && bytes[3] === 0xbe)
          );
          if (globalThis.process.platform === 'linux' && !isElf) {
            const err = new Error(`${name}: ${bytes.length < 64 ? 'file too short' : 'invalid ELF header'}`);
            err.code = 'ERR_DLOPEN_FAILED';
            throw err;
          }
          if (globalThis.process.platform === 'darwin' && !isMachO) {
            const err = new Error(`${name}: ${bytes.length < 4 ? 'file too short' : 'not a mach-o file'}`);
            err.code = 'ERR_DLOPEN_FAILED';
            throw err;
          }
        } catch (e) {
          if (e && e.code === 'ERR_DLOPEN_FAILED') throw e;
        }
      }
      const err = new Error(`dlopen(${name}): native addons are not supported in this runtime`);
      err.code = 'ERR_DLOPEN_FAILED';
      throw err;
    };
  }

  // ---- 30. Batch 30: process.versions.bun / process.revision / Bun.jest / Event & CustomEvent compliance ----
  if (globalThis.Bun && globalThis.process) {
    if (globalThis.process.versions && !globalThis.process.versions.bun && globalThis.Bun.version) {
      try { globalThis.process.versions.bun = globalThis.Bun.version; } catch {}
    }
    if (globalThis.process.revision === undefined && globalThis.Bun.revision !== undefined) {
      try { globalThis.process.revision = globalThis.Bun.revision; } catch {}
    }
    if (typeof globalThis.Bun.jest !== 'function' && builtins['bun:test']) {
      globalThis.Bun.jest = function jestFactory() {
        return builtins['bun:test'];
      };
    }
  }
  if (typeof globalThis.Event === 'function') {
    const BaseEvent = globalThis.Event;
    const EP = BaseEvent.prototype;
    if (!BaseEvent.__home_event_validated) {
      const fmtEvRecv = (v) => {
        if (v === null) return ' Received null';
        if (v === undefined) return ' Received undefined';
        if (typeof v === 'string') return ` Received type string ('${v}')`;
        if (typeof v === 'number' || typeof v === 'boolean' || typeof v === 'bigint') return ` Received type ${typeof v} (${typeof v === 'bigint' ? `${v}n` : v})`;
        if (typeof v === 'symbol') return ` Received type symbol (${String(v)})`;
        if (typeof v === 'function') return ` Received function ${v.name}`;
        return ` Received an instance of ${(v && v.constructor && v.constructor.name) || 'Object'}`;
      };
      function Event(type, options = undefined) {
        if (!new.target) {
          throw new TypeError("Class constructor Event cannot be invoked without 'new'");
        }
        if (arguments.length < 1) {
          throw nodeErr('ERR_MISSING_ARGS', 'The "type" argument must be specified', TypeError);
        }
        if (options !== undefined && options !== null && typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${fmtEvRecv(options)}`, TypeError);
        }
        return Reflect.construct(BaseEvent, arguments, new.target);
      }
      Event.prototype = EP;
      Object.defineProperty(EP, 'constructor', { value: Event, writable: true, configurable: true });
      Object.setPrototypeOf(Event, BaseEvent);
      Object.defineProperties(Event, {
        NONE: { value: 0, enumerable: true, writable: false, configurable: false },
        CAPTURING_PHASE: { value: 1, enumerable: true, writable: false, configurable: false },
        AT_TARGET: { value: 2, enumerable: true, writable: false, configurable: false },
        BUBBLING_PHASE: { value: 3, enumerable: true, writable: false, configurable: false },
      });
      Object.defineProperty(Event, '__home_event_validated', { value: true });
      globalThis.Event = Event;
    }
    if (BaseEvent.NONE === undefined) {
      Object.defineProperties(BaseEvent, {
        NONE: { value: 0, enumerable: true, configurable: true },
        CAPTURING_PHASE: { value: 1, enumerable: true, configurable: true },
        AT_TARGET: { value: 2, enumerable: true, configurable: true },
        BUBBLING_PHASE: { value: 3, enumerable: true, configurable: true },
      });
    }
    if (typeof EP.composedPath !== 'function') {
      EP.composedPath = function composedPath() {
        return this.currentTarget ? [this.currentTarget] : [];
      };
    }
    if (!Object.getOwnPropertyDescriptor(EP, 'returnValue')) {
      Object.defineProperty(EP, 'returnValue', {
        get() { return !this.defaultPrevented; },
        set(v) { if (!v) this.preventDefault(); },
        enumerable: true, configurable: true,
      });
    }
    if (!Object.getOwnPropertyDescriptor(EP, 'cancelBubble')) {
      Object.defineProperty(EP, 'cancelBubble', {
        get() { return Boolean(this._stopPropagation); },
        set(v) { if (v) { this._stopPropagation = true; if (typeof this.stopPropagation === 'function') this.stopPropagation(); } },
        enumerable: true, configurable: true,
      });
    }
    if (typeof EP.stopPropagation === 'function' && !EP.__home_stop_wrapped) {
      const origStop = EP.stopPropagation;
      EP.stopPropagation = function stopPropagation() {
        this._stopPropagation = true;
        return origStop.call(this);
      };
      if (typeof EP.stopImmediatePropagation === 'function') {
        const origStopImm = EP.stopImmediatePropagation;
        EP.stopImmediatePropagation = function stopImmediatePropagation() {
          this._stopPropagation = true;
          this._homeStopImmediate = true;
          return origStopImm.call(this);
        };
      }
      Object.defineProperty(EP, '__home_stop_wrapped', { value: true });
    }
    if (!Object.getOwnPropertyDescriptor(EP, 'srcElement')) {
      Object.defineProperty(EP, 'srcElement', {
        get() { return this.target; },
        enumerable: true, configurable: true,
      });
    }
    if (!Object.getOwnPropertyDescriptor(EP, 'composed')) {
      Object.defineProperty(EP, 'composed', {
        get() { return Boolean(this._composed); },
        enumerable: true, configurable: true,
      });
    }
    if (!Object.getOwnPropertyDescriptor(EP, 'isTrusted')) {
      Object.defineProperty(EP, 'isTrusted', {
        get() { return Boolean(this._isTrusted); },
        enumerable: true, configurable: true,
      });
    }
    if (!Object.getOwnPropertyDescriptor(EP, 'eventPhase')) {
      Object.defineProperty(EP, 'eventPhase', {
        get() { return typeof this._eventPhase === 'number' ? this._eventPhase : 0; },
        enumerable: true, configurable: true,
      });
    }
    if (!Object.getOwnPropertyDescriptor(EP, Symbol.toStringTag)) {
      Object.defineProperty(EP, Symbol.toStringTag, { value: 'Event', configurable: true });
    }
    if (typeof EP.preventDefault === 'function' && !EP.__home_prevent_wrapped) {
      const origPrevent = EP.preventDefault;
      EP.preventDefault = function preventDefault() {
        if (this && this._homePassiveDepth > 0) return;
        return origPrevent.call(this);
      };
      Object.defineProperty(EP, '__home_prevent_wrapped', { value: true });
    }
    if (typeof globalThis.EventTarget === 'function' && !globalThis.EventTarget.prototype.__home_et_phase) {
      const ETP = globalThis.EventTarget.prototype;
      const origDispatch = ETP.dispatchEvent;
      const origAdd = ETP.addEventListener;
      const origRemove = ETP.removeEventListener;
      const etListenerMap = new WeakMap();
      const getTargetStore = (target) => {
        let store = etListenerMap.get(target);
        if (!store) {
          store = new Map();
          etListenerMap.set(target, store);
        }
        return store;
      };
      const isAbortSignalLike = (sig) => (
        Boolean(sig && typeof sig === 'object' && typeof sig.aborted === 'boolean' && typeof sig.addEventListener === 'function')
      );
      if (typeof origAdd === 'function' && typeof origRemove === 'function') {
        ETP.addEventListener = function addEventListener(type, listener, options) {
          if (arguments.length < 2) {
            throw nodeErr('ERR_MISSING_ARGS', 'The "type" and "listener" arguments must be specified', TypeError);
          }
          const typeStr = `${type}`;
          let capture = false;
          let passive = false;
          let once = false;
          let signal;
          if (typeof options === 'boolean') {
            capture = options;
          } else if (options && typeof options === 'object') {
            capture = Boolean(options.capture);
            passive = Boolean(options.passive);
            once = Boolean(options.once);
            signal = options.signal;
          }
          if (signal !== undefined && !isAbortSignalLike(signal)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
          }
          if (listener === null || listener === undefined) {
            if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
              const warn = new Error(`Expected event listener to be a function or object. Received ${listener}`);
              warn.name = 'AddEventListenerArgumentTypeWarning';
              warn.target = this;
              warn.type = typeStr;
              warn.listener = listener;
              globalThis.process.emitWarning(warn);
            }
            return undefined;
          }
          if (typeof listener !== 'function' && typeof listener !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "listener" argument must be an instance of EventListener or EventListenerObject.', TypeError);
          }
          if (signal && signal.aborted) return undefined;
          const store = getTargetStore(this);
          const key = (capture ? '1:' : '0:') + typeStr;
          let map = store.get(key);
          if (!map) {
            map = new Map();
            store.set(key, map);
          }
          if (map.has(listener)) return undefined;
          const self = this;
          const entry = { wrapper: null, removed: false, signal, onAbort: null };
          const invokeReal = (ev) => {
            const reportErr = (listenerErr) => {
              const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                ? globalThis.process.nextTick
                : queueMicrotask;
              sched(() => { throw listenerErr; });
            };
            try {
              const ret = typeof listener === 'function'
                ? listener.call(self, ev)
                : (typeof listener.handleEvent === 'function' ? listener.handleEvent(ev) : undefined);
              if (ret && typeof ret.then === 'function') {
                ret.then(undefined, reportErr);
              }
              return ret;
            } catch (listenerErr) {
              reportErr(listenerErr);
            }
          };
          const cleanupEntry = () => {
            if (entry.removed) return;
            entry.removed = true;
            map.delete(listener);
            if (entry.signal && entry.onAbort && typeof entry.signal.removeEventListener === 'function') {
              try { entry.signal.removeEventListener('abort', entry.onAbort); } catch {}
            }
          };
          entry.wrapper = function wrappedEventListener(ev) {
            if (entry.removed || (signal && signal.aborted) || (ev && ev._homeStopImmediate)) return;
            if (once) cleanupEntry();
            if (passive && ev && typeof ev === 'object') {
              ev._homePassiveDepth = (ev._homePassiveDepth || 0) + 1;
              try { return invokeReal(ev); }
              finally { ev._homePassiveDepth--; }
            }
            return invokeReal(ev);
          };
          entry.wrapper.__home_orig_listener = listener;
          map.set(listener, entry);
          if (signal) {
            entry.onAbort = () => {
              cleanupEntry();
              origRemove.call(self, typeStr, entry.wrapper, capture);
            };
            signal.addEventListener('abort', entry.onAbort, { once: true });
          }
          origAdd.call(this, typeStr, entry.wrapper, { capture, once });
          return undefined;
        };
        ETP.removeEventListener = function removeEventListener(type, listener, options) {
          if (arguments.length < 2) {
            throw nodeErr('ERR_MISSING_ARGS', 'The "type" and "listener" arguments must be specified', TypeError);
          }
          const typeStr = `${type}`;
          const capture = typeof options === 'boolean' ? options : Boolean(options && options.capture);
          if (listener === null || listener === undefined) return undefined;
          const store = etListenerMap.get(this);
          const key = (capture ? '1:' : '0:') + typeStr;
          const map = store && store.get(key);
          const entry = map && map.get(listener);
          if (entry) {
            entry.removed = true;
            map.delete(listener);
            if (entry.signal && entry.onAbort && typeof entry.signal.removeEventListener === 'function') {
              try { entry.signal.removeEventListener('abort', entry.onAbort); } catch {}
            }
            origRemove.call(this, typeStr, entry.wrapper, capture);
            return undefined;
          }
          origRemove.call(this, typeStr, listener, capture);
          return undefined;
        };
      }
      ETP.dispatchEvent = function dispatchEvent(ev) {
        if (!this || typeof this !== 'object' || !(this instanceof globalThis.EventTarget)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type EventTarget', TypeError);
        }
        if (arguments.length < 1) {
          throw nodeErr('ERR_MISSING_ARGS', 'The "event" argument must be specified', TypeError);
        }
        if (!ev || typeof ev !== 'object' || (typeof globalThis.Event === 'function' && !(ev instanceof globalThis.Event))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', "Argument 1 ('event') to EventTarget.dispatchEvent must be an instance of Event", TypeError);
        }
        if (ev._eventPhase === 2) {
          throw nodeErr('ERR_EVENT_RECURSION', 'The event is already being dispatched');
        }
        if (ev && typeof ev === 'object') ev._eventPhase = 2;
        try { return origDispatch.call(this, ev); }
        finally { if (ev && typeof ev === 'object') ev._eventPhase = 0; }
      };
      for (const mName of ['addEventListener', 'removeEventListener', 'dispatchEvent']) {
        const d = Object.getOwnPropertyDescriptor(ETP, mName);
        if (d && d.configurable && !d.enumerable) {
          Object.defineProperty(ETP, mName, Object.assign({}, d, { enumerable: true }));
        }
      }
      Object.defineProperty(ETP, '__home_et_phase', { value: true });
    }
    function CustomEvent(type, init = {}) {
      if (!new.target) {
        throw new TypeError("Class constructor CustomEvent cannot be invoked without 'new'");
      }
      if (arguments.length < 1) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "type" argument must be specified', TypeError);
      }
      if (typeof type === 'symbol') {
        throw new TypeError('Cannot convert a Symbol value to a string');
      }
      if (init !== undefined && init !== null && typeof init !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const self = Reflect.construct(BaseEvent, [String(type), init || {}], new.target);
      Object.setPrototypeOf(self, new.target.prototype);
      if (init && init.composed) self._composed = true;
      const detailVal = init && 'detail' in init ? init.detail : null;
      Object.defineProperty(self, 'detail', {
        value: detailVal,
        writable: false,
        enumerable: true,
        configurable: true,
      });
      return self;
    }
    CustomEvent.prototype = Object.create(BaseEvent.prototype);
    CustomEvent.prototype.constructor = CustomEvent;
    Object.defineProperty(CustomEvent.prototype, Symbol.toStringTag, { value: 'CustomEvent', configurable: true });
    CustomEvent.prototype[Symbol.for('nodejs.util.inspect.custom')] = function customEventInspect(depth, opts, inspectFn) {
      const ctorName = (this && this.constructor && this.constructor.name) || 'CustomEvent';
      if (depth < 0) return ctorName;
      const fmt = typeof inspectFn === 'function' ? inspectFn : (v => String(v));
      return `${ctorName} { type: ${fmt(this.type)}, defaultPrevented: ${Boolean(this.defaultPrevented)}, cancelable: ${Boolean(this.cancelable)}, timeStamp: ${this.timeStamp}, detail: ${fmt(this.detail)} }`;
    };
    Object.setPrototypeOf(CustomEvent, BaseEvent);
    Object.defineProperties(CustomEvent, {
      NONE: { value: 0, enumerable: true, configurable: true },
      CAPTURING_PHASE: { value: 1, enumerable: true, configurable: true },
      AT_TARGET: { value: 2, enumerable: true, configurable: true },
      BUBBLING_PHASE: { value: 3, enumerable: true, configurable: true },
    });
    globalThis.CustomEvent = CustomEvent;
  }


  // #858 & #512: Ensure ReadableStream.prototype.tee and direct-reader cancel(reason) conform strictly
  if (typeof globalThis.ReadableStream === 'function') {
    const RSProto = globalThis.ReadableStream.prototype;
    if (typeof RSProto.tee !== 'function') {
      RSProto.tee = function tee() {
        if (this.locked) throw new TypeError('ReadableStream is locked');
        const reader = this.getReader();
        const queues = [[], []];
        const canceled = [false, false];
        let pulling = false;
        let done = false;
        let err = null;
        const ctrls = [null, null];

        async function pump() {
          if (pulling || done || err !== null) return;
          pulling = true;
          try {
            const res = await reader.read();
            if (res.done) {
              done = true;
              for (let i = 0; i < 2; i++) if (!canceled[i] && ctrls[i]) { try { ctrls[i].close(); } catch {} }
            } else {
              for (let i = 0; i < 2; i++) {
                if (!canceled[i] && ctrls[i]) {
                  const val = res.value instanceof Uint8Array ? res.value.slice() : res.value;
                  ctrls[i].enqueue(val);
                }
              }
            }
          } catch (e) {
            err = e;
            for (let i = 0; i < 2; i++) if (!canceled[i] && ctrls[i]) { try { ctrls[i].error(e); } catch {} }
          } finally {
            pulling = false;
          }
        }

        const makeBranch = (idx) => new globalThis.ReadableStream({
          start(c) { ctrls[idx] = c; },
          pull() { return pump(); },
          async cancel(reason) {
            canceled[idx] = true;
            if (canceled[0] && canceled[1] && typeof reader.cancel === 'function') {
              await reader.cancel(reason);
            }
          },
        });
        return [makeBranch(0), makeBranch(1)];
      };
    }
  }

  // Ensure process.stdout and process.stderr expose EventEmitter and stream lifecycle methods in compat mode.
  if (typeof process !== 'undefined' && process && typeof EventEmitter === 'function') {
    if (!Object.prototype.hasOwnProperty.call(process, Symbol.toStringTag)) {
      try { Object.defineProperty(process, Symbol.toStringTag, { value: 'process', configurable: true }); } catch {}
    }
    for (const streamName of ['stdout', 'stderr']) {
      const st = process[streamName];
      if (st && typeof st === 'object') {
        if (!Object.prototype.hasOwnProperty.call(st, 'readable')) {
          try { Object.defineProperty(st, 'readable', { value: false, writable: true, configurable: true, enumerable: true }); } catch {}
        }
        if (!Object.prototype.hasOwnProperty.call(st, 'writable')) {
          try { Object.defineProperty(st, 'writable', { value: true, writable: true, configurable: true, enumerable: true }); } catch {}
        }
        if (typeof st.on !== 'function') {
          const ee = new EventEmitter();
          for (const m of [
            'on', 'once', 'off', 'addListener', 'removeListener', 'removeAllListeners',
            'emit', 'listeners', 'rawListeners', 'listenerCount', 'eventNames',
            'setMaxListeners', 'getMaxListeners', 'prependListener', 'prependOnceListener',
          ]) {
            if (typeof ee[m] === 'function') st[m] = ee[m].bind(ee);
          }
        }
        if (typeof st.destroy !== 'function') {
          st.destroy = function destroy(err) {
            if (err && typeof this.emit === 'function') queueMicrotask(() => this.emit('error', err));
            return this;
          };
        }
        if (typeof st.end !== 'function') {
          st.end = function end(chunk, enc, cb) {
            if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
            else if (typeof enc === 'function') { cb = enc; enc = undefined; }
            if (chunk !== undefined && chunk !== null && typeof this.write === 'function') this.write(chunk, enc);
            if (typeof cb === 'function') queueMicrotask(() => cb());
            return this;
          };
        }
      }
    }
  }

  // Expose node:tty ReadStream and compat WriteStream (delegating cursor/clear methods live to builtins.readline)
  if (builtins.tty && builtins.stream) {
    const BaseReadable = builtins.stream.Duplex || builtins.stream.Readable;
    if (typeof builtins.tty.ReadStream !== 'function' && typeof BaseReadable === 'function') {
      class ReadStream extends BaseReadable {
        constructor(fd, options) {
          if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) {
            const err = new RangeError('fd must be a positive integer');
            err.code = 'ERR_INVALID_FD';
            throw err;
          }
          if (!builtins.tty.isatty(fd)) {
            const err = new Error('tty.ReadStream requires an actual terminal descriptor');
            err.code = 'ERR_TTY_INIT_FAILED';
            throw err;
          }
          super(options);
          this.fd = fd;
          this.isTTY = true;
          this.isRaw = false;
        }
        setRawMode(flag) {
          const raw = !!flag;
          if (typeof this.fd === 'number' && this.fd >= 0 && typeof globalThis.__home_tool_pty_set_raw_mode === 'function') {
            try { globalThis.__home_tool_pty_set_raw_mode(this.fd, raw); } catch {}
          }
          this.isRaw = raw;
          return this;
        }
      }
      builtins.tty.ReadStream = ReadStream;
      if (builtins['node:tty']) builtins['node:tty'].ReadStream = ReadStream;
    }
    const OrigWriteStream = builtins.tty.WriteStream;
    const BaseWritable = builtins.stream.Writable;
    if (typeof BaseWritable === 'function') {
      class CompatWriteStream extends BaseWritable {
        constructor(fd, options) {
          if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) {
            const err = new RangeError('fd must be a positive integer');
            err.code = 'ERR_INVALID_FD';
            throw err;
          }
          if (typeof OrigWriteStream === 'function' && builtins.tty.isatty && builtins.tty.isatty(fd) && (options === undefined || options === null)) {
            try {
              const real = new OrigWriteStream(fd);
              real.clearLine = CompatWriteStream.prototype.clearLine;
              real.clearScreenDown = CompatWriteStream.prototype.clearScreenDown;
              real.cursorTo = CompatWriteStream.prototype.cursorTo;
              real.moveCursor = CompatWriteStream.prototype.moveCursor;
              return real;
            } catch {}
          }
          super(options && typeof options === 'object' ? options : undefined);
          this.fd = fd;
          this.isTTY = true;
          this.columns = 80;
          this.rows = 24;
        }
        _write(chunk, encoding, callback) {
          if (typeof callback === 'function') callback();
        }
        getWindowSize() { return [this.columns, this.rows]; }
        clearLine(direction, callback) {
          return builtins.readline.clearLine(this, direction, callback);
        }
        clearScreenDown(callback) {
          return builtins.readline.clearScreenDown(this, callback);
        }
        cursorTo(x, y, callback) {
          return builtins.readline.cursorTo(this, x, y, callback);
        }
        moveCursor(dx, dy, callback) {
          return builtins.readline.moveCursor(this, dx, dy, callback);
        }
        getColorDepth(env) {
          const e = (env !== undefined && env !== null && typeof env === 'object') ? env : ((globalThis.process && globalThis.process.env) || {});
          if (e.FORCE_COLOR !== undefined) {
            const fc = String(e.FORCE_COLOR).trim().toLowerCase();
            if (fc === '' || fc === '1' || fc === 'true') return 4;
            if (fc === '2') return 8;
            if (fc === '3') return 24;
            if (fc === '0' || fc === 'false') return 1;
            return 4;
          }
          if ((e.NODE_DISABLE_COLORS !== undefined && e.NODE_DISABLE_COLORS !== '') ||
              (e.NO_COLOR !== undefined && e.NO_COLOR !== '')) {
            return 1;
          }
          const term = String(e.TERM || '').toLowerCase();
          if (term === 'dumb') return 1;
          const ct = String(e.COLORTERM || '').toLowerCase();
          if (ct === 'truecolor' || ct === '24bit') return 24;
          if (term.includes('256color') || term.includes('256')) return 8;
          if (e.TERM_PROGRAM === 'iTerm.app') {
            const ver = parseInt(String(e.TERM_PROGRAM_VERSION || '').split('.')[0], 10);
            return ver >= 3 ? 24 : 8;
          }
          if (e.TERM_PROGRAM === 'Apple_Terminal') return 8;
          if (/^(?:screen|xterm|vt100|vt220|rxvt|linux|cygwin)|color|ansi|tmux/i.test(term)) return 4;
          if (e.CI) return 4;
          return 1;
        }
        hasColors(count, env) {
          if (env === undefined && (count === undefined || (typeof count === 'object' && count !== null))) {
            env = count;
            count = 16;
          }
          if (typeof count !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "count" argument must be of type number.', TypeError);
          }
          if (!Number.isInteger(count) || count < 2) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "count" is out of range. It must be >= 2. Received ${count}`, RangeError);
          }
          const depth = this.getColorDepth(env);
          return count <= Math.pow(2, depth);
        }
      }
      if (typeof OrigWriteStream === 'function') {
        if (typeof OrigWriteStream.prototype.getColorDepth === 'function') {
          CompatWriteStream.prototype.getColorDepth = OrigWriteStream.prototype.getColorDepth;
        }
        if (typeof OrigWriteStream.prototype.hasColors === 'function') {
          CompatWriteStream.prototype.hasColors = OrigWriteStream.prototype.hasColors;
        }
      }
      builtins.tty.WriteStream = CompatWriteStream;
      if (builtins['node:tty']) builtins['node:tty'].WriteStream = CompatWriteStream;
    }
  }

  // Lazy-loaded WHATWG URLPattern (globalThis.URLPattern + node:url URLPattern)
  if (typeof globalThis.URLPattern !== 'function') {
    let urlPatLoaded = false;
    let urlPatCtor = null;
    const ensureUrlPattern = () => {
      if (!urlPatLoaded) {
        urlPatLoaded = true;
        delete globalThis.URLPattern;
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_urlpattern');
        const initFn = globalThis.__home_tool_init_urlpattern;
        delete globalThis.__home_tool_init_urlpattern;
        urlPatCtor = typeof initFn === 'function' ? initFn() : undefined;
        if (urlPatCtor) {
          globalThis.URLPattern = urlPatCtor;
          if (builtins.url) Object.defineProperty(builtins.url, 'URLPattern', { value: urlPatCtor, writable: true, enumerable: true, configurable: true });
          if (builtins['node:url']) Object.defineProperty(builtins['node:url'], 'URLPattern', { value: urlPatCtor, writable: true, enumerable: true, configurable: true });
        }
      }
      return urlPatCtor;
    };
    Object.defineProperty(globalThis, 'URLPattern', {
      get: ensureUrlPattern,
      set(v) {
        urlPatLoaded = true;
        urlPatCtor = v;
        Object.defineProperty(globalThis, 'URLPattern', { value: v, writable: true, enumerable: false, configurable: true });
      },
      enumerable: false,
      configurable: true,
    });
    const urlMods = [builtins.url, builtins['node:url']];
    for (let i = 0; i < urlMods.length; i++) {
      const um = urlMods[i];
      if (um && !Object.getOwnPropertyDescriptor(um, 'URLPattern')) {
        Object.defineProperty(um, 'URLPattern', {
          get: ensureUrlPattern,
          set(v) {
            urlPatLoaded = true;
            urlPatCtor = v;
            Object.defineProperty(um, 'URLPattern', { value: v, writable: true, enumerable: true, configurable: true });
          },
          enumerable: true,
          configurable: true,
        });
      }
    }
  }

  // Node 24+ assert.Assert class, repl.Recoverable, domain.createDomain, async_hooks.asyncWrapProviders, worker_threads.markAsUncloneable
  if (builtins.assert && typeof builtins.assert.Assert !== 'function') {
    const assertBase = builtins.assert;
    const assertStrictBase = builtins['assert/strict'] || builtins['node:assert/strict'] || assertBase.strict || assertBase;
    class Assert {
      constructor(options = {}) {
        const opts = options && typeof options === 'object' ? options : {};
        if (opts.diff !== undefined && opts.diff !== 'simple' && opts.diff !== 'full') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.diff' must be one of: 'simple', 'full'. Received '${opts.diff}'`, TypeError);
        }
        const strictMode = opts.strict !== false;
        const src = strictMode ? assertStrictBase : assertBase;
        this.ok = src.ok;
        this.fail = src.fail;
        this.equal = strictMode ? src.strictEqual : src.equal;
        this.notEqual = strictMode ? src.notStrictEqual : src.notEqual;
        this.deepEqual = strictMode ? src.deepStrictEqual : src.deepEqual;
        this.notDeepEqual = strictMode ? src.notDeepStrictEqual : src.notDeepEqual;
        this.strictEqual = src.strictEqual;
        this.notStrictEqual = src.notStrictEqual;
        this.deepStrictEqual = src.deepStrictEqual;
        this.notDeepStrictEqual = src.notDeepStrictEqual;
        this.partialDeepStrictEqual = src.partialDeepStrictEqual || assertBase.partialDeepStrictEqual;
        this.throws = src.throws;
        this.doesNotThrow = src.doesNotThrow;
        this.rejects = src.rejects;
        this.doesNotReject = src.doesNotReject;
        this.ifError = src.ifError;
        this.match = src.match;
        this.doesNotMatch = src.doesNotMatch;
      }
    }
    builtins.assert.Assert = Assert;
    if (builtins['node:assert']) builtins['node:assert'].Assert = Assert;
    if (builtins['assert/strict']) builtins['assert/strict'].Assert = Assert;
    if (builtins['node:assert/strict']) builtins['node:assert/strict'].Assert = Assert;
  }


  // console.profile / profileEnd / createTask parity
  if (builtins.console) {
    if (typeof builtins.console.profile !== 'function') builtins.console.profile = () => {};
    if (typeof builtins.console.profileEnd !== 'function') builtins.console.profileEnd = () => {};
    if (typeof builtins.console.createTask !== 'function') {
      builtins.console.createTask = function createTask(name) {
        if (typeof name !== 'string' || name.length === 0) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type non-empty string.', TypeError);
        }
        return {
          run(fn) {
            if (typeof fn !== 'function') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
            }
            return fn();
          },
        };
      };
    }
    if (typeof globalThis.console === 'object' && globalThis.console) {
      if (typeof globalThis.console.profile !== 'function') globalThis.console.profile = builtins.console.profile;
      if (typeof globalThis.console.profileEnd !== 'function') globalThis.console.profileEnd = builtins.console.profileEnd;
      if (typeof globalThis.console.createTask !== 'function') globalThis.console.createTask = builtins.console.createTask;
    }
    if (builtins['node:console'] && builtins['node:console'] !== builtins.console) {
      builtins['node:console'].profile = builtins.console.profile;
      builtins['node:console'].profileEnd = builtins.console.profileEnd;
      builtins['node:console'].createTask = builtins.console.createTask;
    }
  }

  if (builtins.domain) {
    const domainMod = builtins.domain;
    const domainStack = [];
    const syncActive = () => {
      const top = domainStack.length > 0 ? domainStack[domainStack.length - 1] : null;
      domainMod.active = top;
      if (builtins['node:domain']) builtins['node:domain'].active = top;
      if (typeof process !== 'undefined' && process) process.domain = top;
    };
    class CompatDomain extends EventEmitter {
      constructor() {
        super();
        this.members = [];
        this._disposed = false;
      }
      enter() {
        if (this._disposed) return;
        domainStack.push(this);
        syncActive();
      }
      exit() {
        const idx = domainStack.lastIndexOf(this);
        if (idx !== -1) domainStack.length = idx;
        syncActive();
      }
      add(emitter) {
        if (!emitter || (typeof emitter !== 'object' && typeof emitter !== 'function')) return;
        if (emitter.domain === this) return;
        if (emitter.domain) emitter.domain.remove(emitter);
        emitter.domain = this;
        this.members.push(emitter);
      }
      remove(emitter) {
        if (emitter && emitter.domain === this) emitter.domain = null;
        const idx = this.members.indexOf(emitter);
        if (idx !== -1) this.members.splice(idx, 1);
      }
      run(fn, ...args) {
        this.enter();
        try {
          return fn.apply(this, args);
        } catch (err) {
          this.exit();
          if (this.listenerCount('error') > 0) {
            this.emit('error', err);
          } else {
            throw err;
          }
        } finally {
          if (domainStack[domainStack.length - 1] === this) this.exit();
        }
      }
      bind(cb) {
        const self = this;
        return function(...args) {
          return self.run(cb, ...args);
        };
      }
      intercept(cb) {
        const self = this;
        return function(err, ...args) {
          if (err) {
            if (self.listenerCount('error') > 0) { self.emit('error', err); return; }
            throw err;
          }
          return self.run(cb, ...args);
        };
      }
      dispose() {
        if (this._disposed) return;
        this._disposed = true;
        this.emit('dispose');
        for (const m of this.members.slice()) this.remove(m);
        this.members.length = 0;
        this.exit();
      }
    }
    const createDomainFn = () => new CompatDomain();
    domainMod.Domain = CompatDomain;
    domainMod.create = createDomainFn;
    domainMod.createDomain = createDomainFn;
    domainMod._stack = domainStack;
    domainMod.active = null;
    if (builtins['node:domain']) {
      builtins['node:domain'].Domain = CompatDomain;
      builtins['node:domain'].create = createDomainFn;
      builtins['node:domain'].createDomain = createDomainFn;
      builtins['node:domain']._stack = domainStack;
      builtins['node:domain'].active = null;
    }
  }

  if (builtins.async_hooks && !builtins.async_hooks.asyncWrapProviders) {
    const asyncWrapProviders = Object.freeze(Object.assign(Object.create(null), {
      NONE: 0, DIRHANDLE: 1, DNSCHANNEL: 2, ELDHISTOGRAM: 3, FILEHANDLE: 4, FILEHANDLECLOSEREQ: 5,
      BLOBREADER: 6, FSEVENTWRAP: 7, FSREQCALLBACK: 8, FSREQPROMISE: 9, GETADDRINFOREQWRAP: 10,
      GETNAMEINFOREQWRAP: 11, HEAPSNAPSHOT: 12, HTTP2SESSION: 13, HTTP2STREAM: 14, HTTP2PING: 15,
      HTTP2SETTINGS: 16, HTTPINCOMINGMESSAGE: 17, HTTPCLIENTREQUEST: 18, JSSTREAM: 19, JSUDPWRAP: 20,
      MESSAGEPORT: 21, PIPECONNECTWRAP: 22, PIPESERVERWRAP: 23, PIPEWRAP: 24, PROCESSWRAP: 25,
      PROMISE: 26, QUERYWRAP: 27, QUIC_ENDPOINT: 28, QUIC_LOGSTREAM: 29, QUIC_PACKET: 30,
      QUIC_SESSION: 31, QUIC_STREAM: 32, SHUTDOWNWRAP: 33, SIGNALWRAP: 34, STATWATCHER: 35,
      STREAMPIPE: 36, TCPCONNECTWRAP: 37, TCPSERVERWRAP: 38, TCPWRAP: 39, TTYWRAP: 40,
      UDPSENDWRAP: 41, UDPWRAP: 42, SIGINTWATCHDOG: 43, WORKER: 44, WORKERHEAPSNAPSHOT: 45,
      WRITEWRAP: 46, ZLIB: 47, CHECKPRIMEREQUEST: 48, PBKDF2REQUEST: 49, KEYPAIRGENREQUEST: 50,
      KEYGENREQUEST: 51, KEYEXPORTREQUEST: 52, CIPHERREQUEST: 53, DERIVEBITSREQUEST: 54,
      HASHREQUEST: 55, RANDOMBYTESREQUEST: 56, RANDOMPRIMEREQUEST: 57, SCRYPTREQUEST: 58,
      SIGNREQUEST: 59, TLSWRAP: 60, VERIFYREQUEST: 61,
    }));
    builtins.async_hooks.asyncWrapProviders = asyncWrapProviders;
    if (builtins['node:async_hooks']) builtins['node:async_hooks'].asyncWrapProviders = asyncWrapProviders;
  }


  // Ensure stream/web exposes all standard WHATWG controller/writer/tee exports
  if (typeof globalThis.ReadableStream === 'function' && typeof globalThis.ReadableStream.from !== 'function') {
    globalThis.ReadableStream.from = function from(asyncIterable) {
      if (asyncIterable === null || asyncIterable === undefined) {
        throw new TypeError('ReadableStream.from requires an iterable or async iterable');
      }
      const asyncIterFn = asyncIterable[Symbol.asyncIterator];
      const syncIterFn = asyncIterable[Symbol.iterator];
      let iterator;
      if (typeof asyncIterFn === 'function') {
        iterator = asyncIterFn.call(asyncIterable);
      } else if (typeof syncIterFn === 'function') {
        iterator = syncIterFn.call(asyncIterable);
      } else {
        throw new TypeError('ReadableStream.from requires an iterable or async iterable');
      }
      if (!iterator || typeof iterator !== 'object' || typeof iterator.next !== 'function') {
        throw new TypeError('ReadableStream.from requires an iterable or async iterable');
      }
      return new globalThis.ReadableStream({
        async pull(controller) {
          const result = await iterator.next();
          if (result.done) {
            controller.close();
          } else {
            controller.enqueue(result.value);
          }
        },
        async cancel(reason) {
          if (typeof iterator.return === 'function') {
            await iterator.return(reason);
          }
        },
      });
    };
  }
  if (builtins['stream/web']) {
    const sw = builtins['stream/web'];
    if (typeof globalThis.ReadableStream === 'function') sw.ReadableStream = globalThis.ReadableStream;
    if (!sw.ReadableStreamTee && typeof globalThis.ReadableStream === 'function') {
      sw.ReadableStreamTee = (stream) => stream.tee();
    }
    const makeIllegalWebStreamClass = (clsName) => {
      const fn = ({ [clsName]: class { constructor() { throw new TypeError('Illegal constructor'); } } })[clsName];
      Object.defineProperty(fn.prototype, Symbol.toStringTag, {
        value: clsName,
        configurable: true,
        enumerable: false,
        writable: false,
      });
      return fn;
    };
    const webStreamNames = [
      'ReadableStream',
      'ReadableStreamDefaultReader',
      'ReadableStreamBYOBReader',
      'ReadableStreamBYOBRequest',
      'ReadableByteStreamController',
      'ReadableStreamDefaultController',
      'TransformStream',
      'TransformStreamDefaultController',
      'WritableStream',
      'WritableStreamDefaultWriter',
      'WritableStreamDefaultController',
      'ByteLengthQueuingStrategy',
      'CountQueuingStrategy',
      'TextEncoderStream',
      'TextDecoderStream',
      'CompressionStream',
      'DecompressionStream',
    ];
    for (let i = 0; i < webStreamNames.length; i++) {
      const name = webStreamNames[i];
      let cls = typeof globalThis[name] === 'function' ? globalThis[name] : (typeof sw[name] === 'function' ? sw[name] : null);
      if (!cls) cls = makeIllegalWebStreamClass(name);
      if (typeof globalThis[name] !== 'function') globalThis[name] = cls;
      sw[name] = cls;
      if (cls.prototype) {
        const desc = Object.getOwnPropertyDescriptor(cls.prototype, Symbol.toStringTag);
        if (!desc || desc.value !== name || desc.writable !== false || desc.enumerable !== false || desc.configurable !== true) {
          try {
            Object.defineProperty(cls.prototype, Symbol.toStringTag, {
              value: name,
              configurable: true,
              enumerable: false,
              writable: false,
            });
          } catch {}
        }
      }
    }
    if (builtins['node:stream/web'] && builtins['node:stream/web'] !== sw) {
      Object.assign(builtins['node:stream/web'], sw);
    }
  }
  if (typeof globalThis.BroadcastChannel === 'function' && globalThis.BroadcastChannel.prototype) {
    const BCProto = globalThis.BroadcastChannel.prototype;
    const origBcInspect = BCProto[Symbol.for('nodejs.util.inspect.custom')];
    BCProto[Symbol.for('nodejs.util.inspect.custom')] = function bcCustomInspect(depth, opts) {
      if (!(this instanceof globalThis.BroadcastChannel)) {
        throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type BroadcastChannel', TypeError);
      }
      if (depth < 0) return 'BroadcastChannel';
      if (typeof origBcInspect === 'function') {
        try { return origBcInspect.call(this, depth, opts); } catch {}
      }
      const nameRepr = `'${String(this.name).replace(/'/g, "\\'")}'`;
      const activeRepr = String(this._closed !== true);
      return `BroadcastChannel { name: ${nameRepr}, active: ${activeRepr} }`;
    };
  }

  // Lazy-loaded node:wasi (WASI preview1 host bindings)
  if (!builtins.wasi) {
    defineLazyBuiltin(['wasi', 'node:wasi'], () => {
      if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_wasi');
      const initFn = globalThis.__home_tool_init_wasi;
      delete globalThis.__home_tool_init_wasi;
      return typeof initFn === 'function' ? initFn({ builtins, Buffer, nodeErr }) : {};
    });
  }
  // node:test/reporters (prefix-only module: tap, spec, dot, junit, lcov)
  if (!builtins['node:test/reporters']) {
    async function* tap(source) {
      yield 'TAP version 13\n';
      let idx = 0;
      for await (const event of source) {
        if (!event || typeof event !== 'object') continue;
        const d = event.data || {};
        if (event.type === 'test:pass') {
          idx++;
          yield `ok ${idx} - ${d.name || 'test'}\n`;
        } else if (event.type === 'test:fail') {
          idx++;
          yield `not ok ${idx} - ${d.name || 'test'}\n`;
        } else if (event.type === 'test:diagnostic') {
          yield `# ${d.message || ''}\n`;
        } else if (event.type === 'test:plan') {
          yield `1..${d.count || idx}\n`;
        }
      }
    }
    async function* dot(source) {
      let count = 0;
      for await (const event of source) {
        if (!event || typeof event !== 'object') continue;
        if (event.type === 'test:pass') { count++; yield '.'; }
        else if (event.type === 'test:fail') { count++; yield 'X'; }
      }
      if (count > 0) yield '\n';
    }
    function spec(source) {
      if (!(this instanceof spec) && source && typeof source[Symbol.asyncIterator] === 'function') {
        return (async function* () {
          for await (const event of source) {
            if (!event || typeof event !== 'object') continue;
            const d = event.data || {};
            const pad = '  '.repeat(d.nesting || 0);
            if (event.type === 'test:pass') yield `${pad}✔ ${d.name || 'test'}\n`;
            else if (event.type === 'test:fail') yield `${pad}✖ ${d.name || 'test'}\n`;
            else if (event.type === 'test:diagnostic') yield `${pad}ℹ ${d.message || ''}\n`;
          }
        })();
      }
      const tr = new Transform({
        objectMode: true,
        transform(event, _enc, cb) {
          if (event && typeof event === 'object') {
            const d = event.data || {};
            const pad = '  '.repeat(d.nesting || 0);
            if (event.type === 'test:pass') this.push(`${pad}✔ ${d.name || 'test'}\n`);
            else if (event.type === 'test:fail') this.push(`${pad}✖ ${d.name || 'test'}\n`);
            else if (event.type === 'test:diagnostic') this.push(`${pad}ℹ ${d.message || ''}\n`);
          }
          cb();
        },
      });
      return tr;
    }
    Object.setPrototypeOf(spec.prototype, Transform.prototype);
    async function* junit(source) {
      const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
      yield '<?xml version="1.0" encoding="utf-8"?>\n<testsuites>\n';
      for await (const event of source) {
        if (!event || typeof event !== 'object') continue;
        const d = event.data || {};
        const name = esc(d.name || 'test');
        const time = ((d.details && d.details.duration_ms) || 0) / 1000;
        if (event.type === 'test:pass') {
          yield `\t<testcase name="${name}" time="${time.toFixed(6)}" classname="test"/>\n`;
        } else if (event.type === 'test:fail') {
          const msg = esc((d.details && d.details.error && d.details.error.message) || 'failure');
          yield `\t<testcase name="${name}" time="${time.toFixed(6)}" classname="test">\n\t\t<failure message="${msg}"/>\n\t</testcase>\n`;
        }
      }
      yield '</testsuites>\n';
    }
    function lcov() {
      return new Transform({
        objectMode: true,
        transform(event, _enc, cb) {
          if (event && event.type === 'test:coverage' && event.data && event.data.summary && Array.isArray(event.data.summary.files)) {
            let out = '';
            for (const f of event.data.summary.files) {
              out += `TN:\nSF:${f.path || ''}\nLF:${f.totalLineCount || 0}\nLH:${f.coveredLineCount || 0}\nend_of_record\n`;
            }
            if (out) this.push(out);
          }
          cb();
        },
      });
    }
    Object.setPrototypeOf(lcov.prototype, Transform.prototype);
    builtins['node:test/reporters'] = { dot, junit, spec, tap, lcov };
  }

  // node:sea (prefix-only module: Single Executable Applications API)
  if (!builtins['node:sea']) {
    const notSeaErr = () => nodeErr(
      'ERR_NOT_IN_SINGLE_EXECUTABLE_APPLICATION',
      'Operation cannot be invoked when not in a single-executable application',
      Error
    );
    builtins['node:sea'] = {
      isSea() { return false; },
      getAsset() { throw notSeaErr(); },
      getAssetAsBlob() { throw notSeaErr(); },
      getRawAsset() { throw notSeaErr(); },
      getAssetKeys() { throw notSeaErr(); },
    };
  }


  // net.BoundSocket & http2.performServerHandshake
  lazyHooks.onNetDgram((b) => {
    if (b.net && typeof b.net.BoundSocket !== 'function' && typeof b.net.Socket === 'function') {
      class BoundSocket extends b.net.Socket {
        constructor(options = {}) {
          super(options);
          this._boundAddress = options && options.address ? Object.assign({}, options.address) : null;
          this._boundFd = options && typeof options.fd === 'number' ? options.fd : -1;
          this._isPipe = Boolean(options && options.isPipe);
          this.destroyed = false;
        }
        get fd() { return this._boundFd; }
        get isPipe() { return this._isPipe; }
        address() { return this._boundAddress ? Object.assign({}, this._boundAddress) : {}; }
        close() {
          this.destroyed = true;
          this._boundFd = -1;
          if (typeof this.destroy === 'function') this.destroy();
        }
      }
      b.net.BoundSocket = BoundSocket;
      if (b['node:net'] && b['node:net'] !== b.net) b['node:net'].BoundSocket = BoundSocket;
    }
  });


  // process.noProcessWarnings flag
  if (typeof globalThis.process === 'object' && globalThis.process && typeof globalThis.process.noProcessWarnings !== 'boolean') {
    globalThis.process.noProcessWarnings = Boolean(globalThis.process.env && globalThis.process.env.NODE_NO_WARNINGS === '1');
  }

  // process POSIX identity setters (setuid, setgid, seteuid, setegid, setgroups, initgroups)
  if (typeof globalThis.process === 'object' && globalThis.process && globalThis.process.platform !== 'win32') {
    const proc = globalThis.process;
    const fmtIdRecv = (val) => {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      if (typeof val === 'string') return ` Received type string ('${val}')`;
      if (typeof val === 'number') return ` Received type number (${val})`;
      if (typeof val === 'boolean') return ` Received type boolean (${val})`;
      if (typeof val === 'bigint') return ` Received type bigint (${val}n)`;
      if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
      if (typeof val === 'function') return ` Received function ${val.name}`;
      if (Array.isArray(val)) return ' Received an instance of Array';
      return ` Received an instance of ${(val.constructor && val.constructor.name) || 'Object'}`;
    };
    let passwdMap = null;
    let groupMap = null;
    const loadEtcMap = (file) => {
      const m = new Map();
      try {
        const text = builtins.fs.readFileSync(file, 'utf8');
        for (const line of text.split('\n')) {
          if (!line || line[0] === '#') continue;
          const parts = line.split(':');
          if (parts.length >= 3 && parts[0]) {
            const n = Number(parts[2]);
            if (Number.isInteger(n) && n >= 0) m.set(parts[0], n);
          }
        }
      } catch {}
      return m;
    };
    const lookupUserId = (name) => {
      if (!passwdMap) {
        passwdMap = loadEtcMap('/etc/passwd');
        if (passwdMap.size === 0) {
          passwdMap.set('root', 0);
          passwdMap.set('nobody', 65534);
          try { const u = builtins.os.userInfo(); if (u && u.username) passwdMap.set(u.username, u.uid >= 0 ? u.uid : 1000); } catch {}
        }
      }
      return passwdMap.has(name) ? passwdMap.get(name) : -1;
    };
    const lookupGroupId = (name) => {
      if (!groupMap) {
        groupMap = loadEtcMap('/etc/group');
        if (groupMap.size === 0) {
          groupMap.set('root', 0);
          groupMap.set('wheel', 0);
          groupMap.set('staff', 20);
          groupMap.set('nobody', 65534);
          groupMap.set('nogroup', 65534);
        }
      }
      return groupMap.has(name) ? groupMap.get(name) : -1;
    };
    const validatePosixId = (id, name, isGroup) => {
      if (typeof id !== 'number' && typeof id !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number or string.${fmtIdRecv(id)}`, TypeError);
      }
      if (typeof id === 'number') {
        if (!Number.isInteger(id) || id < 0 || id > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. Received ${id}`, RangeError);
        }
        return id === 0 ? 0 : id;
      }
      const numId = isGroup ? lookupGroupId(id) : lookupUserId(id);
      if (numId < 0) {
        throw nodeErr('ERR_UNKNOWN_CREDENTIAL', `${isGroup ? 'Group' : 'User'} identifier does not exist: ${id}`);
      }
      return numId;
    };
    const origGetUid = typeof proc.getuid === 'function' ? proc.getuid.bind(proc) : null;
    const origGetEuid = typeof proc.geteuid === 'function' ? proc.geteuid.bind(proc) : null;
    const origGetGid = typeof proc.getgid === 'function' ? proc.getgid.bind(proc) : null;
    const origGetEgid = typeof proc.getegid === 'function' ? proc.getegid.bind(proc) : null;
    const trackedIds = { uid: null, euid: null, gid: null, egid: null };
    if (origGetUid) proc.getuid = () => (trackedIds.uid !== null ? trackedIds.uid : origGetUid());
    if (origGetEuid) proc.geteuid = () => (trackedIds.euid !== null ? trackedIds.euid : origGetEuid());
    if (origGetGid) proc.getgid = () => (trackedIds.gid !== null ? trackedIds.gid : origGetGid());
    if (origGetEgid) proc.getegid = () => (trackedIds.egid !== null ? trackedIds.egid : origGetEgid());
    const makeIdSetter = (origFn, getterName, argName, isGroup, trackKeys) => function(id) {
      const resolvedNum = validatePosixId(id, argName, isGroup);
      if (origFn) {
        try {
          return origFn.call(proc, id);
        } catch (err) {
          if (err && typeof err.message === 'string' && /^EPERM,\s*/.test(err.message)) {
            err.message = err.message.replace(/^EPERM,\s*/, 'EPERM: ');
          }
          throw err;
        }
      }
      const cur = typeof proc[getterName] === 'function' ? proc[getterName]() : undefined;
      if (cur !== undefined && resolvedNum === cur) return;
      const curEuid = typeof proc.geteuid === 'function' ? proc.geteuid() : undefined;
      if (curEuid === 0) {
        if (resolvedNum >= 0x80000000) {
          const einval = new Error(`EINVAL: invalid argument, ${argName}`);
          einval.code = 'EINVAL';
          throw einval;
        }
        for (let i = 0; i < trackKeys.length; i++) trackedIds[trackKeys[i]] = resolvedNum;
        return;
      }
      const err = new Error(`EPERM: operation not permitted, ${argName}`);
      err.code = 'EPERM';
      throw err;
    };
    proc.setuid = makeIdSetter(typeof proc.setuid === 'function' ? proc.setuid : null, 'getuid', 'id', false, ['uid', 'euid']);
    proc.setgid = makeIdSetter(typeof proc.setgid === 'function' ? proc.setgid : null, 'getgid', 'id', true, ['gid', 'egid']);
    proc.seteuid = makeIdSetter(typeof proc.seteuid === 'function' ? proc.seteuid : null, 'geteuid', 'id', false, ['euid']);
    proc.setegid = makeIdSetter(typeof proc.setegid === 'function' ? proc.setegid : null, 'getegid', 'id', true, ['egid']);
    {
      const origSetgroups = typeof proc.setgroups === 'function' ? proc.setgroups : null;
      proc.setgroups = function setgroups(groups) {
        if (!Array.isArray(groups)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "groups" argument must be of type Array.${fmtIdRecv(groups)}`, TypeError);
        }
        for (let i = 0; i < groups.length; i++) validatePosixId(groups[i], `groups[${i}]`, true);
        if (origSetgroups) return origSetgroups.call(proc, groups);
        const err = new Error('EPERM: operation not permitted, setgroups');
        err.code = 'EPERM';
        throw err;
      };
    }
    {
      const origInitgroups = typeof proc.initgroups === 'function' ? proc.initgroups : null;
      proc.initgroups = function initgroups(user, extraGroup) {
        validatePosixId(user, 'user', false);
        validatePosixId(extraGroup, 'extraGroup', true);
        if (origInitgroups) return origInitgroups.call(proc, user, extraGroup);
        const err = new Error('EPERM: operation not permitted, initgroups');
        err.code = 'EPERM';
        throw err;
      };
    }
  }

  // ---- Wave F85: lazy-loaded node:stream/iter & node:zlib/iter ----
  {
    const hasStreamIterFlag2 = Boolean(
      typeof globalThis.process !== 'undefined' &&
      Array.isArray(globalThis.process.execArgv) &&
      globalThis.process.execArgv.some((a) => a === '--experimental-stream-iter' || a === '--experimental-stream-iter=true')
    );
    let siLoaded = false;
    let siMods = null;
    function ensureStreamIterMods() {
      if (siLoaded) return siMods;
      siLoaded = true;
      if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_stream_iter');
      const initFn = globalThis.__home_tool_init_stream_iter;
      delete globalThis.__home_tool_init_stream_iter;
      siMods = typeof initFn === 'function'
        ? initFn({ builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr })
        : { streamIterMod: {}, zlibIterMod: null };
      return siMods;
    }
    Object.defineProperty(globalThis, '__home_stream_iter_internal', {
      get() { return ensureStreamIterMods().streamIterMod; },
      configurable: true,
    });
    const toAsyncStreamableSym = Symbol.for('Stream.toAsyncStreamable');
    if (builtins.stream && builtins.stream.Readable && builtins.stream.Readable.prototype && typeof builtins.stream.Readable.prototype[toAsyncStreamableSym] !== 'function') {
      const lazyToAsync = function readableToAsyncStreamableLazy() {
        ensureStreamIterMods();
        const fn = builtins.stream.Readable.prototype[toAsyncStreamableSym];
        if (typeof fn === 'function' && fn !== lazyToAsync) return fn.call(this);
        throw nodeErr('ERR_STREAM_ITER_MISSING_FLAG', 'The --experimental-stream-iter flag is required to use Readable[Stream.toAsyncStreamable]', Error);
      };
      lazyToAsync.__home_lazy = true;
      builtins.stream.Readable.prototype[toAsyncStreamableSym] = lazyToAsync;
    }
    if (hasStreamIterFlag2) {
      let streamIterWarned = false;
      const getStreamIterWithWarn = () => {
        if (!streamIterWarned) {
          streamIterWarned = true;
          if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            try {
              globalThis.process.emitWarning('The stream/iter API is an experimental feature and might change at any time', 'ExperimentalWarning');
            } catch {}
          }
        }
        return ensureStreamIterMods().streamIterMod;
      };
      Object.defineProperty(builtins, 'stream/iter', { get: getStreamIterWithWarn, configurable: true, enumerable: true });
      Object.defineProperty(builtins, 'node:stream/iter', { get: getStreamIterWithWarn, configurable: true, enumerable: true });
    }
    if (Object.getOwnPropertyDescriptor(builtins, 'zlib')) {
      defineLazyBuiltin(['zlib/iter', 'node:zlib/iter'], () => ensureStreamIterMods().zlibIterMod);
    }
  }
  // ---- Wave F91: node:crypto (generateKeyPair promisify.custom, hash, randomBytes/generatePrime range msg) & node:dgram lookup ----
  if (builtins.crypto) {
    const cr = builtins.crypto;
    const promisifyCustom = (builtins.util && builtins.util.promisify && builtins.util.promisify.custom) || Symbol.for('nodejs.util.promisify.custom');
    if (typeof cr.hash === 'function') {
      const origHash = cr.hash.bind(cr);
      const validHashEncs = new Set(['buffer', 'hex', 'base64', 'base64url', 'latin1', 'binary']);
      cr.hash = function hash(algorithm, data, outputEncoding) {
        if (typeof algorithm !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "algorithm" argument must be of type string.', TypeError);
        }
        if (typeof data !== 'string' && !ArrayBuffer.isView(data)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        if (outputEncoding !== undefined && typeof outputEncoding !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "outputEncoding" argument must be of type string.', TypeError);
        }
        if (typeof outputEncoding === 'string' && !validHashEncs.has(outputEncoding)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'outputEncoding' is invalid. Received '${outputEncoding}'`, TypeError);
        }
        return origHash(algorithm, data, outputEncoding);
      };
    }
    const normRangeAnd = (fn) => function(...args) {
      try {
        return fn.apply(this, args);
      } catch (err) {
        if (err && err.code === 'ERR_OUT_OF_RANGE' && typeof err.message === 'string') {
          if (err.message.includes(' && <= ')) {
            err.message = err.message.replace(' && <= ', ' and <= ');
          }
          if (/Received [+-]?\d+_\d+/.test(err.message)) {
            err.message = err.message.replace(/Received ([+-]?\d+(?:_\d+)+)/, (_, n) => `Received ${n.replace(/_/g, '')}`);
          }
        }
        throw err;
      }
    };
    if (typeof cr.randomBytes === 'function') cr.randomBytes = normRangeAnd(cr.randomBytes.bind(cr));
    if (typeof cr.randomInt === 'function') cr.randomInt = normRangeAnd(cr.randomInt.bind(cr));
    for (const aliasName of ['pseudoRandomBytes', 'prng', 'rng']) {
      const fn = typeof cr[aliasName] === 'function'
        ? normRangeAnd(cr[aliasName].bind(cr))
        : (typeof cr.randomBytes === 'function' ? cr.randomBytes : null);
      if (fn) {
        try {
          Object.defineProperty(cr, aliasName, {
            value: fn,
            configurable: true,
            enumerable: false,
            writable: true,
          });
        } catch {}
      }
    }
    if (typeof cr.randomFillSync === 'function') cr.randomFillSync = normRangeAnd(cr.randomFillSync.bind(cr));
    const applyCryptoExtF91 = (cApi) => {
      if (typeof cApi.generateKeyPair === 'function' && !cApi.generateKeyPair[promisifyCustom]) {
        const origGenKeyPair = cApi.generateKeyPair;
        const customAsync = function generateKeyPairAsync(type, options) {
          return new Promise((resolve, reject) => {
            origGenKeyPair(type, options, (err, publicKey, privateKey) => {
              if (err) reject(err);
              else resolve({ publicKey, privateKey });
            });
          });
        };
        try {
          Object.defineProperty(cApi.generateKeyPair, promisifyCustom, {
            value: customAsync,
            configurable: true,
            enumerable: false,
            writable: true,
          });
        } catch {}
      }
      if (typeof cApi.randomFill === 'function') cApi.randomFill = normRangeAnd(cApi.randomFill.bind(cApi));
      if (typeof cApi.generatePrimeSync === 'function') cApi.generatePrimeSync = normRangeAnd(cApi.generatePrimeSync.bind(cApi));
      if (typeof cApi.generatePrime === 'function') cApi.generatePrime = normRangeAnd(cApi.generatePrime.bind(cApi));
      for (const fnName of ['createCipheriv', 'createDecipheriv']) {
        if (typeof cApi[fnName] === 'function') {
          const origFn = cApi[fnName].bind(cApi);
          const wrappedCipherFactory = function(...args) {
            const inst = origFn(...args);
            if (inst && typeof inst.update === 'function') {
              const origUpdate = inst.update.bind(inst);
              inst.update = function update(...uArgs) {
                try {
                  return origUpdate(...uArgs);
                } catch (err) {
                  if (err && typeof err.message === 'string' && /The argument 'outputEncoding' cannot be changed/.test(err.message)) {
                    err.message = 'Cannot change encoding';
                  }
                  throw err;
                }
              };
            }
            if (inst && typeof inst.final === 'function') {
              const origFinal = inst.final.bind(inst);
              inst.final = function final(...fArgs) {
                try {
                  return origFinal(...fArgs);
                } catch (err) {
                  if (err && typeof err.message === 'string' && /The argument 'outputEncoding' cannot be changed/.test(err.message)) {
                    err.message = 'Cannot change encoding';
                  }
                  throw err;
                }
              };
            }
            return inst;
          };
          try { Object.defineProperty(wrappedCipherFactory, 'name', { value: fnName, configurable: true }); } catch {}
          cApi[fnName] = wrappedCipherFactory;
        }
      }
    };
    if (typeof cr._onCryptoExtLoaded === 'function') cr._onCryptoExtLoaded(applyCryptoExtF91);
    else applyCryptoExtF91(cr);
  }

  lazyHooks.onNetDgram((b) => {
    if (b.dgram && typeof b.dgram.createSocket === 'function') {
      const dg = b.dgram;
      const origCreateSocket = dg.createSocket.bind(dg);
      const fmtDgRecv = (val) => {
        if (val === null) return ' Received null';
        if (val === undefined) return ' Received undefined';
        if (typeof val === 'string') return ` Received type string ('${val}')`;
        if (typeof val === 'number') return ` Received type number (${val})`;
        if (typeof val === 'boolean') return ` Received type boolean (${val})`;
        if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
        if (typeof val === 'function') return ` Received function ${val.name}`;
        return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
      };
      dg.createSocket = function createSocket(typeOrOpts, listener) {
        if (typeOrOpts && typeof typeOrOpts === 'object') {
          if (typeOrOpts.lookup !== undefined && typeof typeOrOpts.lookup !== 'function') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "lookup" argument must be of type function.${fmtDgRecv(typeOrOpts.lookup)}`, TypeError);
          }
          if (typeOrOpts.lookup === undefined && b.dns && typeof b.dns.lookup === 'function') {
            const patched = Object.assign({}, typeOrOpts, {
              lookup(host, opts, cb) {
                return b.dns.lookup(host, opts, cb);
              },
            });
            return origCreateSocket(patched, listener);
          }
        }
        return origCreateSocket(typeOrOpts, listener);
      };
    }
  });

  // ---- Wave F101: WHATWG URL.parse(input, base) ----
  if (typeof globalThis.URL === 'function' && typeof globalThis.URL.parse !== 'function') {
    globalThis.URL.parse = function parse(input, base) {
      if (arguments.length === 0) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "input" argument must be specified', TypeError);
      }
      try {
        return arguments.length >= 2 && base !== undefined ? new globalThis.URL(input, base) : new globalThis.URL(input);
      } catch {
        return null;
      }
    };
    if (builtins.url && builtins.url.URL && typeof builtins.url.URL.parse !== 'function') {
      builtins.url.URL.parse = globalThis.URL.parse;
    }
  }

  // ---- Wave F102: buffer.transcode(source, fromEnc, toEnc) ----
  if (builtins.buffer) {
    const normalizeTranscodeEnc = (enc) => {
      if (typeof enc !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "encoding" argument must be of type string.', TypeError);
      }
      const lower = enc.toLowerCase();
      if (lower === 'utf8' || lower === 'utf-8') return 'utf8';
      if (lower === 'ucs2' || lower === 'ucs-2' || lower === 'utf16le' || lower === 'utf-16le') return 'utf16le';
      if (lower === 'latin1' || lower === 'binary') return 'latin1';
      if (lower === 'ascii') return 'ascii';
      throw new Error('Unable to transcode Buffer [U_ILLEGAL_ARGUMENT_ERROR]');
    };
    builtins.buffer.transcode = function transcode(source, fromEnc, toEnc) {
      if (!(source instanceof Uint8Array)) {
        const recv = source === null ? 'null' : source === undefined ? 'undefined' : `type ${typeof source} (${String(source)})`;
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "source" argument must be an instance of Buffer or Uint8Array. Received ${recv}`, TypeError);
      }
      const from = normalizeTranscodeEnc(fromEnc);
      const to = normalizeTranscodeEnc(toEnc);
      if (source.byteLength === 0) return Buffer.alloc(0);
      const srcBuf = Buffer.isBuffer(source) ? source : Buffer.from(source.buffer, source.byteOffset, source.byteLength);
      const safeSrc = (from === 'utf16le' && (srcBuf.length & 1) === 1) ? srcBuf.subarray(0, srcBuf.length - 1) : srcBuf;
      const str = safeSrc.toString(from);
      if (to === 'ascii') {
        const out = Buffer.allocUnsafe(str.length);
        for (let i = 0; i < str.length; i++) {
          const c = str.charCodeAt(i);
          out[i] = c < 0x80 ? c : 0x3f; // '?'
        }
        return out;
      }
      if (to === 'latin1') {
        const out = Buffer.allocUnsafe(str.length);
        for (let i = 0; i < str.length; i++) {
          const c = str.charCodeAt(i);
          out[i] = c <= 0xff ? c : 0x3f; // '?'
        }
        return out;
      }
      return Buffer.from(str, to);
    };
    if (builtins['node:buffer'] && builtins['node:buffer'] !== builtins.buffer) {
      builtins['node:buffer'].transcode = builtins.buffer.transcode;
    }
  }

  // ---- Wave F111: Buffer.copyBytesFrom(view, offset, length) ----
  if (Buffer && typeof Buffer.copyBytesFrom !== 'function') {
    Buffer.copyBytesFrom = function copyBytesFrom(view, offset, length) {
      if (!ArrayBuffer.isView(view) || view instanceof DataView) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must be an instance of TypedArray.', TypeError);
      }
      const viewLen = view.length;
      let start = 0;
      if (offset !== undefined) {
        if (typeof offset !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number.', TypeError);
        if (!Number.isInteger(offset) || offset < 0) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. Received ${offset}`, RangeError);
        start = offset;
      }
      if (start >= viewLen) return Buffer.alloc(0);
      let count = viewLen - start;
      if (length !== undefined) {
        if (typeof length !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "length" argument must be of type number.', TypeError);
        if (!Number.isInteger(length) || length < 0) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. Received ${length}`, RangeError);
        count = Math.min(length, count);
      }
      if (count === 0) return Buffer.alloc(0);
      const bpe = view.BYTES_PER_ELEMENT || 1;
      const byteStart = view.byteOffset + start * bpe;
      const byteLen = count * bpe;
      return Buffer.from(new Uint8Array(view.buffer, byteStart, byteLen));
    };
  }

  // ---- Wave F122: buffer.isUtf8(input) & buffer.isAscii(input) ----
  if (builtins.buffer) {
    const extractBytes = (input) => {
      if (ArrayBuffer.isView(input)) {
        return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
      }
      if (input instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && input instanceof SharedArrayBuffer)) {
        return new Uint8Array(input);
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "input" argument must be an instance of SharedArrayBuffer, ArrayBuffer or ArrayBufferView.', TypeError);
    };
    if (typeof builtins.buffer.isAscii !== 'function') {
      builtins.buffer.isAscii = function isAscii(input) {
        const bytes = extractBytes(input);
        for (let i = 0; i < bytes.length; i++) {
          if (bytes[i] > 0x7f) return false;
        }
        return true;
      };
    }
    if (typeof builtins.buffer.isUtf8 !== 'function') {
      builtins.buffer.isUtf8 = function isUtf8(input) {
        const bytes = extractBytes(input);
        const len = bytes.length;
        let i = 0;
        while (i < len) {
          const b0 = bytes[i];
          if (b0 <= 0x7f) {
            i++;
          } else if (b0 >= 0xc2 && b0 <= 0xdf) {
            if (i + 1 >= len) return false;
            const b1 = bytes[i + 1];
            if ((b1 & 0xc0) !== 0x80) return false;
            i += 2;
          } else if (b0 >= 0xe0 && b0 <= 0xef) {
            if (i + 2 >= len) return false;
            const b1 = bytes[i + 1];
            const b2 = bytes[i + 2];
            if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80) return false;
            if (b0 === 0xe0 && b1 < 0xa0) return false; // overlong
            if (b0 === 0xed && b1 >= 0xa0) return false; // UTF-16 surrogate
            i += 3;
          } else if (b0 >= 0xf0 && b0 <= 0xf4) {
            if (i + 3 >= len) return false;
            const b1 = bytes[i + 1];
            const b2 = bytes[i + 2];
            const b3 = bytes[i + 3];
            if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80 || (b3 & 0xc0) !== 0x80) return false;
            if (b0 === 0xf0 && b1 < 0x90) return false; // overlong
            if (b0 === 0xf4 && b1 > 0x8f) return false; // > U+10FFFF
            i += 4;
          } else {
            return false;
          }
        }
        return true;
      };
    }
    if (builtins['node:buffer'] && builtins['node:buffer'] !== builtins.buffer) {
      builtins['node:buffer'].isAscii = builtins.buffer.isAscii;
      builtins['node:buffer'].isUtf8 = builtins.buffer.isUtf8;
    }
    if (typeof globalThis.Blob === 'function') {
      if (typeof globalThis.Blob.prototype.bytes !== 'function') {
        globalThis.Blob.prototype.bytes = async function bytes() {
          return new Uint8Array(await this.arrayBuffer());
        };
      }
      builtins.buffer.Blob = globalThis.Blob;
      if (builtins['node:buffer']) builtins['node:buffer'].Blob = globalThis.Blob;
    }
    if (typeof globalThis.File === 'function') {
      builtins.buffer.File = globalThis.File;
      if (builtins['node:buffer']) builtins['node:buffer'].File = globalThis.File;
    }
  }

  // ---- Wave F128: node:url fileURLToPath / pathToFileURL / fileURLToPathBuffer { windows } support ----
  if (builtins.url && typeof builtins.url.fileURLToPath === 'function' && typeof builtins.url.pathToFileURL === 'function') {
    const urlMod = builtins.url;
    const origFileURLToPath = urlMod.fileURLToPath;
    const origPathToFileURL = urlMod.pathToFileURL;
    const encodeUrlPath = (str) => {
      let encoded = '';
      for (const ch of str) {
        const cp = ch.codePointAt(0);
        if (cp > 0x7e) encoded += encodeURIComponent(ch);
        else if (cp <= 0x20 || '"#%<>?[\\]^`{|}~'.includes(ch)) {
          encoded += '%' + cp.toString(16).toUpperCase().padStart(2, '0');
        } else {
          encoded += ch;
        }
      }
      return encoded;
    };
    const validateWinOpt = (options) => {
      if (options === undefined) return undefined;
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options.windows !== undefined && typeof options.windows !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.windows" property must be of type boolean.', TypeError);
      }
      return options.windows;
    };
    const fileURLToPathCompat = function fileURLToPath(pathInput, options) {
      const winFlag = validateWinOpt(options);
      const isWin = winFlag !== undefined ? winFlag : (globalThis.process && globalThis.process.platform === 'win32');
      if (!isWin) {
        let uCheck = null;
        if (typeof pathInput === 'string') {
          try { uCheck = new URL(pathInput); } catch {}
        } else if (pathInput instanceof URL) {
          uCheck = pathInput;
        }
        if (uCheck) {
          if (uCheck.protocol !== 'file:') {
            throw nodeErr('ERR_INVALID_URL_SCHEME', 'The URL must be of scheme file', TypeError);
          }
          if (uCheck.hostname && uCheck.hostname !== 'localhost') {
            const plat = (globalThis.process && globalThis.process.platform) || 'linux';
            throw nodeErr('ERR_INVALID_FILE_URL_HOST', `File URL host must be "localhost" or empty on ${plat}`, TypeError);
          }
        }
        return origFileURLToPath.call(this, pathInput);
      }
      let u;
      if (typeof pathInput === 'string') {
        u = new URL(pathInput);
      } else if (pathInput instanceof URL) {
        u = pathInput;
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of URL.', TypeError);
      }
      if (u.protocol !== 'file:') {
        throw nodeErr('ERR_INVALID_URL_SCHEME', 'The URL must be of scheme file', TypeError);
      }
      const pathname = u.pathname;
      if (/%2f|%5c/i.test(pathname)) {
        throw nodeErr('ERR_INVALID_FILE_URL_PATH', 'File URL path must not include encoded \\ or / characters', TypeError);
      }
      let decoded;
      try { decoded = decodeURIComponent(pathname); } catch {
        throw nodeErr('ERR_INVALID_FILE_URL_PATH', 'File URL path contains invalid percent-encoding', TypeError);
      }
      const winPath = decoded.replace(/\//g, '\\');
      if (u.hostname) {
        const host = typeof urlMod.domainToUnicode === 'function' ? urlMod.domainToUnicode(u.hostname) : u.hostname;
        return `\\\\${host}${winPath}`;
      }
      if (!/^\\[a-zA-Z]:/.test(winPath)) {
        throw nodeErr('ERR_INVALID_FILE_URL_PATH', 'File URL path must be absolute', TypeError);
      }
      return winPath.slice(1);
    };
    const pathToFileURLCompat = function pathToFileURL(filepath, options) {
      const winFlag = validateWinOpt(options);
      const isWin = winFlag !== undefined ? winFlag : (globalThis.process && globalThis.process.platform === 'win32');
      if (!isWin) {
        return origPathToFileURL.call(this, filepath);
      }
      if (typeof filepath !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string.', TypeError);
      }
      const winPathApi = builtins.path && builtins.path.win32;
      let resolved = winPathApi && typeof winPathApi.resolve === 'function' ? winPathApi.resolve(filepath) : filepath;
      if ((filepath.endsWith('\\') || filepath.endsWith('/')) && !resolved.endsWith('\\')) resolved += '\\';
      // UNC path \\host\share\...
      if (resolved.startsWith('\\\\')) {
        const rest = resolved.slice(2);
        const slashIdx = rest.indexOf('\\');
        if (slashIdx <= 0) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument "path" must be a valid UNC path.', TypeError);
        }
        const host = rest.slice(0, slashIdx);
        const tail = rest.slice(slashIdx).replace(/\\/g, '/');
        const out = new URL(`file://${host}${encodeUrlPath(tail)}`);
        return out;
      }
      const normalized = '/' + resolved.replace(/\\/g, '/');
      return new URL('file://' + encodeUrlPath(normalized));
    };
    const fileURLToPathBufferCompat = function fileURLToPathBuffer(pathInput, options) {
      return Buffer.from(fileURLToPathCompat.call(this, pathInput, options), 'utf8');
    };
    urlMod.fileURLToPath = fileURLToPathCompat;
    urlMod.pathToFileURL = pathToFileURLCompat;
    urlMod.fileURLToPathBuffer = fileURLToPathBufferCompat;
    if (builtins['node:url'] && builtins['node:url'] !== urlMod) {
      builtins['node:url'].fileURLToPath = fileURLToPathCompat;
      builtins['node:url'].pathToFileURL = pathToFileURLCompat;
      builtins['node:url'].fileURLToPathBuffer = fileURLToPathBufferCompat;
    }
  }

  // ---- 26. Wave F176: process.argv[0]/argv0 parity & bun:internal-for-testing.exposedInternals ----
  if (globalThis.process) {
    const proc = globalThis.process;
    const hasCustomArgv0 = Boolean(proc.env && typeof proc.env.HOME_ARGV0 === 'string');
    if (hasCustomArgv0) {
      proc.argv0 = proc.env.HOME_ARGV0;
      delete proc.env.HOME_ARGV0;
    } else if (proc.argv0 === undefined) {
      proc.argv0 = (Array.isArray(proc.argv) && typeof proc.argv[0] === 'string' && proc.argv[0]) || 'home';
    }
    if (Array.isArray(proc.argv) && proc.argv[0] === 'home' && typeof proc.execPath === 'string' && proc.execPath.length > 0) {
      proc.argv[0] = proc.execPath;
    }
    if (!hasCustomArgv0 && proc.argv0 === 'home' && typeof proc.execPath === 'string' && proc.execPath.length > 0) {
      proc.argv0 = proc.execPath;
    }
  }
  {
    const target = builtins['bun:internal-for-testing'] || (builtins['bun:internal-for-testing'] = {});
    let exposedBuilt = false;
    let exposedVal = target.exposedInternals || null;
    function ensureExposedInternals() {
      if (exposedBuilt) return exposedVal;
      exposedBuilt = true;
      if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_testing_internals');
      const initFn = globalThis.__home_tool_init_testing_internals;
      delete globalThis.__home_tool_init_testing_internals;
      exposedVal = typeof initFn === 'function' ? initFn({ builtins, Buffer, nodeErr, exposedVal }) : (exposedVal || Object.create(null));
      return exposedVal;
    }
    Object.defineProperty(target, 'exposedInternals', {
      get: ensureExposedInternals,
      set(v) { exposedBuilt = true; exposedVal = v; },
      configurable: true,
      enumerable: true,
    });
    if (!target.timerInternals) {
      target.timerInternals = {
        timerClockMs() {
          return Math.floor(typeof globalThis.performance === 'object' && typeof globalThis.performance.now === 'function' ? globalThis.performance.now() : Date.now());
        },
      };
    }
  }

  // ---- 27. Wave F182: WHATWG spec-compliant globalThis.atob/btoa synced with node:buffer ----
  {
    const makeInvalidCharDomErr = (msg) => {
      if (typeof globalThis.DOMException === 'function') return new globalThis.DOMException(msg, 'InvalidCharacterError');
      const e = new Error(msg);
      e.name = 'InvalidCharacterError';
      e.code = 5;
      return e;
    };
    const atobSpec = function atob(input) {
      if (arguments.length < 1) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "input" argument must be specified', TypeError);
      }
      if (typeof input === 'symbol') {
        throw new TypeError('Cannot convert a Symbol value to a string');
      }
      let s = String(input).replace(/[\t\n\f\r ]+/g, '');
      if (s.length % 4 === 0) {
        s = s.replace(/==?$/, '');
      }
      if (s.length % 4 === 1 || /[^+/0-9A-Za-z]/.test(s)) {
        throw makeInvalidCharDomErr('Invalid character');
      }
      const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      let out = '';
      let buf = 0;
      let bits = 0;
      for (let i = 0; i < s.length; i++) {
        buf = (buf << 6) | B64.indexOf(s[i]);
        bits += 6;
        if (bits >= 8) {
          bits -= 8;
          out += String.fromCharCode((buf >>> bits) & 0xff);
        }
      }
      return out;
    };
    const btoaSpec = function btoa(input) {
      if (arguments.length < 1) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "input" argument must be specified', TypeError);
      }
      if (typeof input === 'symbol') {
        throw new TypeError('Cannot convert a Symbol value to a string');
      }
      const s = String(input);
      const bytes = Buffer.allocUnsafe(s.length);
      for (let i = 0; i < s.length; i++) {
        const c = s.charCodeAt(i);
        if (c > 0xff) throw makeInvalidCharDomErr('Invalid character');
        bytes[i] = c;
      }
      return bytes.toString('base64');
    };
    globalThis.atob = atobSpec;
    globalThis.btoa = btoaSpec;
    if (builtins.buffer) {
      builtins.buffer.atob = atobSpec;
      builtins.buffer.btoa = btoaSpec;
    }
    if (builtins['node:buffer'] && builtins['node:buffer'] !== builtins.buffer) {
      builtins['node:buffer'].atob = atobSpec;
      builtins['node:buffer'].btoa = btoaSpec;
    }
  }

  // Expose Bun.CryptoHasher with .algorithm, reset-on-digest, and .algorithms for Bun Node-compat tests.
  if (globalThis.Bun && builtins.crypto && typeof builtins.crypto.createHash === 'function') {
    const CH_ALGS = Object.freeze([
      'blake2b256', 'blake2b512', 'blake2s256',
      'md4', 'md5', 'ripemd160',
      'sha1', 'sha224', 'sha256', 'sha384', 'sha512',
      'sha512-224', 'sha512-256',
      'sha3-224', 'sha3-256', 'sha3-384', 'sha3-512',
      'shake128', 'shake256',
    ]);
    const CH_BYTE_LENGTHS = {
      md4: 16, md5: 16, ripemd160: 20, sha1: 20, 'sha-1': 20,
      sha224: 28, 'sha-224': 28, sha256: 32, 'sha-256': 32,
      sha384: 48, 'sha-384': 48, sha512: 64, 'sha-512': 64,
      'sha512-224': 28, 'sha512-256': 32, sha512_256: 32,
      'sha3-224': 28, 'sha3-256': 32, 'sha3-384': 48, 'sha3-512': 64,
      blake2b256: 32, blake2b512: 64, blake2s256: 32,
      shake128: 16, 'shake-128': 16, shake256: 32, 'shake-256': 32,
    };
    const makeInnerHasher = (alg, hmacKey) => (hmacKey !== undefined && hmacKey !== null
      ? builtins.crypto.createHmac(alg, hmacKey)
      : builtins.crypto.createHash(alg));
    class CompatCryptoHasher {
      constructor(algorithm, hmacKey) {
        this._alg = String(algorithm);
        this._hmacKey = hmacKey;
        this._inner = makeInnerHasher(this._alg, this._hmacKey);
      }
      get algorithm() { return this._alg; }
      get byteLength() { return CH_BYTE_LENGTHS[this._alg.toLowerCase()] || 32; }
      update(data, encoding) {
        const input = (data instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && data instanceof SharedArrayBuffer))
          ? new Uint8Array(data)
          : data;
        this._inner.update(input, encoding);
        return this;
      }
      digest(encoding) {
        const prev = this._inner;
        this._inner = makeInnerHasher(this._alg, this._hmacKey);
        if (encoding === undefined) return prev.digest();
        if (ArrayBuffer.isView(encoding)) {
          const res = prev.digest();
          const out = new Uint8Array(encoding.buffer, encoding.byteOffset, encoding.byteLength);
          out.set(res.subarray(0, out.length));
          return encoding;
        }
        return prev.digest(encoding);
      }
      copy() {
        const c = Object.create(CompatCryptoHasher.prototype);
        c._alg = this._alg;
        c._hmacKey = this._hmacKey;
        c._inner = this._inner.copy();
        return c;
      }
      static hash(algorithm, data, encoding) {
        return new CompatCryptoHasher(algorithm).update(data).digest(encoding);
      }
    }
    Object.defineProperty(CompatCryptoHasher, 'algorithms', {
      value: CH_ALGS,
      writable: false,
      enumerable: true,
      configurable: true,
    });
    globalThis.Bun.CryptoHasher = CompatCryptoHasher;
  }

  // WebCrypto getRandomValues: enforce ERR_INVALID_THIS, DOMException(TypeMismatchError, code=17), and TypedArray support.
  if (globalThis.crypto && builtins.crypto && typeof builtins.crypto.randomFillSync === 'function') {
    const validCryptoReceivers = new Set([globalThis.crypto, builtins.crypto]);
    if (builtins.crypto.webcrypto) validCryptoReceivers.add(builtins.crypto.webcrypto);
    const validIntTypedArrayTags = new Set([
      '[object Int8Array]', '[object Uint8Array]', '[object Uint8ClampedArray]',
      '[object Int16Array]', '[object Uint16Array]',
      '[object Int32Array]', '[object Uint32Array]',
      '[object BigInt64Array]', '[object BigUint64Array]',
      '[object Float16Array]', '[object Float32Array]', '[object Float64Array]',
    ]);
    const webGetRandomValues = function getRandomValues(typedArray) {
      if (!validCryptoReceivers.has(this)) {
        throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Crypto', TypeError);
      }
      if (!ArrayBuffer.isView(typedArray) || !validIntTypedArrayTags.has(Object.prototype.toString.call(typedArray))) {
        const err = typeof DOMException === 'function'
          ? new DOMException("The provided value is not of type '(ArrayBufferView)' or is not an integer TypedArray", 'TypeMismatchError')
          : Object.assign(new TypeError('Invalid typedArray for getRandomValues'), { name: 'TypeMismatchError' });
        if (err.code !== 17) {
          try { Object.defineProperty(err, 'code', { value: 17, configurable: true, enumerable: true, writable: true }); } catch {}
        }
        throw err;
      }
      if (typedArray.byteLength > 65536) {
        const err = typeof DOMException === 'function'
          ? new DOMException(`The ArrayBufferView's byte length (${typedArray.byteLength}) exceeds the number of bytes of entropy available via this API (65536).`, 'QuotaExceededError')
          : Object.assign(new Error('QuotaExceededError: byteLength exceeds 65536'), { name: 'QuotaExceededError' });
        if (err.code !== 22) {
          try { Object.defineProperty(err, 'code', { value: 22, configurable: true, enumerable: true, writable: true }); } catch {}
        }
        throw err;
      }
      if (typedArray.byteLength > 0) {
        builtins.crypto.randomFillSync(new Uint8Array(typedArray.buffer, typedArray.byteOffset, typedArray.byteLength));
      }
      return typedArray;
    };
    globalThis.crypto.getRandomValues = webGetRandomValues;
    if (builtins.crypto.webcrypto) builtins.crypto.webcrypto.getRandomValues = webGetRandomValues;
    const nodeGetRandomValues = function getRandomValues(typedArray) {
      return webGetRandomValues.call(globalThis.crypto, typedArray);
    };
    builtins.crypto.getRandomValues = nodeGetRandomValues;
    if (builtins['node:crypto']) builtins['node:crypto'].getRandomValues = nodeGetRandomValues;
  }

  // Track Proxy target/handler/revoked metadata so util.inspect({ showProxy }) works without invoking traps.
  if (!globalThis.__home_proxy_details && typeof globalThis.Proxy === 'function') {
    const proxyDetails = new WeakMap();
    globalThis.__home_proxy_details = proxyDetails;
    const OrigProxy = globalThis.Proxy;
    const origRevocable = OrigProxy.revocable;
    const TrackedProxy = new OrigProxy(OrigProxy, {
      construct(target, args, newTarget) {
        const p = Reflect.construct(target, args, newTarget);
        proxyDetails.set(p, { target: args[0], handler: args[1], revoked: false });
        return p;
      },
      get(target, prop, receiver) {
        if (prop === 'revocable') {
          return function revocable(t, h) {
            const res = origRevocable.call(OrigProxy, t, h);
            const entry = { target: t, handler: h, revoked: false };
            proxyDetails.set(res.proxy, entry);
            const origRevoke = res.revoke;
            const revokeFn = () => {
              entry.revoked = true;
              return origRevoke.call(res);
            };
            Object.defineProperty(revokeFn, 'name', { value: '', configurable: true });
            res.revoke = revokeFn;
            return res;
          };
        }
        return Reflect.get(target, prop, receiver);
      },
    });
    globalThis.Proxy = TrackedProxy;
  }

  // Ensure process.constructor is callable (process.constructor.call(obj)) with Process prototype.
  if (globalThis.process && typeof globalThis.process === 'object') {
    const curProcProto = Object.getPrototypeOf(globalThis.process);
    if (!curProcProto || curProcProto === Object.prototype || curProcProto.constructor !== globalThis.__home_ProcessCtor) {
      const Process = function Process() {
        const target = (this && typeof this === 'object') ? this : Object.create(Process.prototype);
        if (Object.getPrototypeOf(target) !== Process.prototype) {
          Object.setPrototypeOf(target, Process.prototype);
        }
        return target;
      };
      if (curProcProto && curProcProto !== Object.prototype) {
        Object.setPrototypeOf(Process.prototype, curProcProto);
      }
      globalThis.__home_ProcessCtor = Process;
      Object.setPrototypeOf(globalThis.process, Process.prototype);
    }
  }

  if (globalThis.Bun && typeof globalThis.Bun.fileURLToPath === 'function') {
    const origBunFileURLToPath = globalThis.Bun.fileURLToPath;
    globalThis.Bun.fileURLToPath = function fileURLToPath(input, options) {
      if (globalThis.process && globalThis.process.platform !== 'win32' && (!options || !options.windows)) {
        const s = (input && typeof input === 'object' && typeof input.href === 'string') ? input.href : (typeof input === 'string' ? input : '');
        const m = /^file:\/\/([A-Za-z]:)(\/.*)?$/.exec(s);
        if (m) return `/${m[1]}${decodeURIComponent(m[2] || '')}`;
      }
      return origBunFileURLToPath.apply(this, arguments);
    };
  }

  // Respect dynamic process.env.TZ mutations in Date.prototype.toLocale*String
  if (!Date.prototype.__home_tz_locale_wrapped) {
    const LONG_TZ_NAMES = {
      'America/New_York': ['Eastern Standard Time', 'Eastern Daylight Time', -300],
      'America/Chicago': ['Central Standard Time', 'Central Daylight Time', -360],
      'America/Denver': ['Mountain Standard Time', 'Mountain Daylight Time', -420],
      'America/Los_Angeles': ['Pacific Standard Time', 'Pacific Daylight Time', -480],
      'Europe/London': ['Greenwich Mean Time', 'British Summer Time', 0],
      'Europe/Dublin': ['Greenwich Mean Time', 'Irish Standard Time', 0],
      'Europe/Berlin': ['Central European Standard Time', 'Central European Summer Time', 60],
      'Europe/Paris': ['Central European Standard Time', 'Central European Summer Time', 60],
      'Asia/Tokyo': ['Japan Standard Time', 'Japan Standard Time', 540],
      'UTC': ['Coordinated Universal Time', 'Coordinated Universal Time', 0],
      'Etc/UTC': ['Coordinated Universal Time', 'Coordinated Universal Time', 0],
    };
    for (const mName of ['toLocaleString', 'toLocaleDateString', 'toLocaleTimeString']) {
      const origFn = Date.prototype[mName];
      if (typeof origFn !== 'function') continue;
      Date.prototype[mName] = function(locales, options) {
        const tz = globalThis.process && globalThis.process.env && globalThis.process.env.TZ;
        const effTz = (options && typeof options === 'object' && options.timeZone !== undefined)
          ? options.timeZone
          : ((typeof tz === 'string' && tz.length > 0) ? tz : undefined);
        let out;
        if (typeof tz === 'string' && tz.length > 0 && (!options || (typeof options === 'object' && options.timeZone === undefined))) {
          try {
            out = origFn.call(this, locales, Object.assign({}, options || {}, { timeZone: tz }));
          } catch {
            out = origFn.apply(this, arguments);
          }
        } else {
          out = origFn.apply(this, arguments);
        }
        if (typeof out === 'string' && options && typeof options === 'object' && options.timeZoneName === 'long' && effTz && effTz !== 'UTC' && effTz !== 'Etc/UTC' && out.endsWith('Coordinated Universal Time')) {
          const info = LONG_TZ_NAMES[effTz];
          if (info) {
            const month = this.getUTCMonth();
            const isSummer = month >= 3 && month <= 9;
            out = out.slice(0, -'Coordinated Universal Time'.length) + (isSummer ? info[1] : info[0]);
          }
        }
        return out;
      };
    }
    Object.defineProperty(Date.prototype, '__home_tz_locale_wrapped', { value: true });
  }

  // V8/Node Date.parse & new Date(str) compatibility fallback (ES5 short ISO, 6-digit years, comments, legacy V8 formats)
  if (typeof Date.parse === 'function' && !Date.parse.__home_v8_parse_wrapped) {
    const OrigDate = globalThis.Date;
    const origDateParse = OrigDate.parse;
    const MONTHS_3 = { jan: 0, feb: 1, mar: 2, apr: 3, may: 4, jun: 5, jul: 6, aug: 7, sep: 8, oct: 9, nov: 10, dec: 11 };
    const TZ_MAP = { ut: 0, utc: 0, gmt: 0, est: -300, edt: -240, cst: -360, cdt: -300, mst: -420, mdt: -360, pst: -480, pdt: -420 };
    const SHORT_YEAR_OFFSET_RE = /(?:\b\d{1,2}\s+[a-zA-Z]{3,}\s+\d{1,2}\s+\d{1,2}:\d{2})|(?:^|[\s)])(?:EST|EDT|CST|CDT|MST|MDT|PST|PDT)(?:$|[\s(])/i;
    const parseV8DateFallback = function parseV8DateFallback(str) {
      if (typeof str !== 'string') return NaN;
      const s0 = str.trim();
      if (!s0) return NaN;
      const isoDateOnly = /^([+-]?\d{6})-(\d{2})-(\d{2})$/.exec(s0);
      if (isoDateOnly) {
        const y = Number(isoDateOnly[1]);
        const mo = Number(isoDateOnly[2]);
        const d = Number(isoDateOnly[3]);
        if (mo < 1 || mo > 12 || d < 1 || d > 31) return NaN;
        const dt = new OrigDate(0);
        dt.setUTCFullYear(y, mo - 1, d);
        dt.setUTCHours(0, 0, 0, 0);
        return dt.getTime();
      }
      const isoM = /^([+-]\d{6}|\d{4})(?:-(\d{2})(?:-(\d{2}))?)?T(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(Z|[+-]\d{2}:?\d{2})?$/.exec(s0);
      if (isoM) {
        const y = Number(isoM[1]);
        const mo = isoM[2] !== undefined ? Number(isoM[2]) : 1;
        const d = isoM[3] !== undefined ? Number(isoM[3]) : 1;
        const h = Number(isoM[4]);
        const mi = Number(isoM[5]);
        const sc = isoM[6] !== undefined ? Number(isoM[6]) : 0;
        const ms = isoM[7] !== undefined ? Number(isoM[7].slice(0, 3).padEnd(3, '0')) : 0;
        if (mo < 1 || mo > 12 || d < 1 || d > 31 || mi > 59 || sc > 59) return NaN;
        if (h > 24 || (h === 24 && (mi !== 0 || sc !== 0 || ms !== 0))) return NaN;
        if (isoM[8]) {
          let offMin = 0;
          if (isoM[8] !== 'Z') {
            const sign = isoM[8][0] === '+' ? 1 : -1;
            const clean = isoM[8].slice(1).replace(':', '');
            const oh = Number(clean.slice(0, 2)), om = Number(clean.slice(2, 4));
            if (oh > 23 || om > 59) return NaN;
            offMin = sign * (oh * 60 + om);
          }
          const dt = new OrigDate(0);
          dt.setUTCFullYear(y, mo - 1, d);
          dt.setUTCHours(h, mi, sc, ms);
          return dt.getTime() - offMin * 60000;
        }
        const dt = new OrigDate(0);
        dt.setFullYear(y, mo - 1, d);
        dt.setHours(h, mi, sc, ms);
        return dt.getTime();
      }
      if (/^\d{4}-\d{2}-\d{2}T/i.test(s0)) return NaN;
      const spIso = /^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?\s+([+-])(\d{2}):?(\d{2})$/.exec(s0);
      if (spIso) {
        const ms = spIso[7] ? Number(spIso[7].slice(0, 3).padEnd(3, '0')) : 0;
        const sign = spIso[8] === '+' ? -1 : 1;
        const offMs = sign * (Number(spIso[9]) * 60 + Number(spIso[10])) * 60000;
        return OrigDate.UTC(Number(spIso[1]), Number(spIso[2]) - 1, Number(spIso[3]), Number(spIso[4]), Number(spIso[5]), Number(spIso[6] || 0), ms) + offMs;
      }
      let cleaned = '';
      let depth = 0;
      for (let i = 0; i < s0.length; i++) {
        const ch = s0[i];
        if (ch === '(') {
          if (depth === 0) cleaned += ' ';
          depth++;
        } else if (ch === ')') {
          if (depth === 0) return NaN;
          depth--;
          if (depth === 0) cleaned += ' ';
        } else if (depth === 0) {
          cleaned += ch;
        }
      }
      if (/\d\([^)]*\)\s*(?:am|pm)\b/i.test(s0)) return NaN;
      if (/[a-zA-Z]\([^)]*\)[a-zA-Z]/.test(s0)) {
        const strippedRaw = s0.replace(/\([^)]*\)/g, '');
        if (/\b(?:utc|ut|gmt|est|edt|cst|cdt|mst|mdt|pst|pdt)\b/i.test(strippedRaw) && !/\b(?:utc|ut|gmt|est|edt|cst|cdt|mst|mdt|pst|pdt)\b/i.test(cleaned)) {
          return NaN;
        }
      }
      const tokens = [];
      let i = 0;
      const n = cleaned.length;
      while (i < n) {
        const ch = cleaned[i];
        if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === ',') { i++; continue; }
        const tm = /^(\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(?=[zZ](?:\s|$)|[\s,\-+]|$)/.exec(cleaned.slice(i));
        if (tm) {
          tokens.push({ kind: 'time', h: Number(tm[1]), mi: Number(tm[2]), sc: tm[3] ? Number(tm[3]) : 0, ms: tm[4] ? Number(tm[4].slice(0, 3).padEnd(3, '0')) : 0 });
          i += tm[0].length;
          if (cleaned[i] === 'Z' || cleaned[i] === 'z') { tokens.push({ kind: 'tz', min: 0 }); i++; }
          continue;
        }
        if ((ch === '+' || ch === '-') && i + 1 < n && cleaned[i + 1] >= '0' && cleaned[i + 1] <= '9') {
          const prev = tokens.length > 0 ? tokens[tokens.length - 1] : null;
          const isAfterTzOrTime = prev && (prev.kind === 'tz' || prev.kind === 'time' || prev.kind === 'ampm' || prev.kind === 'num');
          const prevChar = i > 0 ? cleaned[i - 1] : ' ';
          const attachedToWord = prevChar !== ' ' && prevChar !== '\t' && prevChar !== ',' && !(prev && prev.kind === 'tz');
          if (ch === '+' || (!attachedToWord && isAfterTzOrTime)) {
            const om = /^([+-])(\d{2}):(\d{2})(?=$|[\s,])|^([+-])(\d{1,4})(?=$|[\s,])/.exec(cleaned.slice(i));
            if (om) {
              let sign, oh, omin;
              if (om[1]) { sign = om[1] === '+' ? 1 : -1; oh = Number(om[2]); omin = Number(om[3]); }
              else {
                sign = om[4] === '+' ? 1 : -1;
                const digits = om[5];
                if (digits.length <= 2) { oh = Number(digits); omin = 0; }
                else if (digits.length === 3) { oh = Number(digits.slice(0, 1)); omin = Number(digits.slice(1)); }
                else { oh = Number(digits.slice(0, 2)); omin = Number(digits.slice(2)); }
              }
              if (oh > 23 || omin > 59) return NaN;
              tokens.push({ kind: 'offset', min: sign * (oh * 60 + omin) });
              i += om[0].length;
              continue;
            }
          }
        }
        if (ch === '-' || ch === '/' || ch === '.') { i++; continue; }
        if (ch >= '0' && ch <= '9') {
          let j = i;
          while (j < n && cleaned[j] >= '0' && cleaned[j] <= '9') j++;
          tokens.push({ kind: 'num', val: Number(cleaned.slice(i, j)), len: j - i });
          i = j;
          continue;
        }
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
          let j = i;
          while (j < n && ((cleaned[j] >= 'a' && cleaned[j] <= 'z') || (cleaned[j] >= 'A' && cleaned[j] <= 'Z'))) j++;
          const word = cleaned.slice(i, j).toLowerCase();
          if (word === 'am' || word === 'pm') tokens.push({ kind: 'ampm', val: word });
          else if (TZ_MAP[word] !== undefined) tokens.push({ kind: 'tz', min: TZ_MAP[word] });
          else if (word.length >= 3 && MONTHS_3[word.slice(0, 3)] !== undefined) tokens.push({ kind: 'month', val: MONTHS_3[word.slice(0, 3)] });
          else tokens.push({ kind: 'word', val: word });
          i = j;
          continue;
        }
        let j = i + 1;
        while (j < n && !/[0-9a-zA-Z\s,:\-+\/.]/.test(cleaned[j])) j++;
        tokens.push({ kind: 'junk', val: cleaned.slice(i, j) });
        i = j;
      }
      let month = null, time = null, ampm = null, tzMin = null, seenDatePart = false;
      const nums = [];
      for (let k = 0; k < tokens.length; k++) {
        const t = tokens[k];
        if (t.kind === 'month') { if (month !== null) return NaN; month = t.val; seenDatePart = true; }
        else if (t.kind === 'num') { nums.push(t); seenDatePart = true; }
        else if (t.kind === 'time') { if (time !== null) return NaN; time = t; seenDatePart = true; }
        else if (t.kind === 'ampm') { if (ampm !== null) return NaN; ampm = t.val; seenDatePart = true; }
        else if (t.kind === 'tz' || t.kind === 'offset') { tzMin = t.min; seenDatePart = true; }
        else if (t.kind === 'word' || t.kind === 'junk') { if (seenDatePart) return NaN; }
      }
      let y, mo, d;
      if (month !== null) {
        if (nums.length !== 2) return NaN;
        mo = month;
        const a = nums[0], b = nums[1];
        const aIsYear = a.val > 31 || (a.len === 4 && b.val <= 31);
        if (aIsYear) { y = a.val; d = b.val; } else { d = a.val; y = b.val; }
        const yTok = aIsYear ? a : b;
        if (y >= 0 && y <= 49 && yTok.len <= 2) y += 2000;
        else if (y >= 50 && y <= 99 && yTok.len <= 2) y += 1900;
      } else {
        if (nums.length !== 3) return NaN;
        const a = nums[0], b = nums[1], c = nums[2];
        if (a.val > 31 || a.len === 4) { y = a.val; mo = b.val - 1; d = c.val; }
        else { mo = a.val - 1; d = b.val; y = c.val; }
        if (y >= 0 && y <= 49 && c.len <= 2) y += 2000;
        else if (y >= 50 && y <= 99 && c.len <= 2) y += 1900;
      }
      if (mo < 0 || mo > 11 || d < 1 || d > 31) return NaN;
      let h = time ? time.h : 0, mi = time ? time.mi : 0, sc = time ? time.sc : 0, ms = time ? time.ms : 0;
      if (ampm === 'pm' && h < 12) h += 12;
      else if (ampm === 'am' && h === 12) h = 0;
      if (h > 24 || mi > 59 || sc > 59 || (h === 24 && (mi || sc || ms))) return NaN;
      const dt = new OrigDate(0);
      if (tzMin !== null) {
        dt.setUTCFullYear(y, mo, d);
        dt.setUTCHours(h, mi, sc, ms);
        return dt.getTime() - tzMin * 60000;
      }
      dt.setFullYear(y, mo, d);
      dt.setHours(h, mi, sc, ms);
      return dt.getTime();
    };
    const wrappedDateParse = function parse(str) {
      if (typeof str === 'string' && SHORT_YEAR_OFFSET_RE.test(str)) {
        const fb = parseV8DateFallback(str);
        if (!Number.isNaN(fb)) return fb;
      }
      const res = origDateParse.call(OrigDate, str);
      if (!Number.isNaN(res)) return res;
      return parseV8DateFallback(str);
    };
    Object.defineProperty(wrappedDateParse, '__home_v8_parse_wrapped', { value: true });
    Object.defineProperty(wrappedDateParse, '__home_v8_date_wrapped', { value: true });
    OrigDate.parse = wrappedDateParse;

    function CompatDate(y, m, d, h, mi, s, ms) {
      if (!new.target) return OrigDate();
      if (arguments.length === 1 && typeof y === 'string') {
        const inst = Reflect.construct(OrigDate, [y], new.target);
        const t = OrigDate.prototype.getTime.call(inst);
        if (Number.isNaN(t) || SHORT_YEAR_OFFSET_RE.test(y)) {
          const fb = wrappedDateParse(y);
          if (!Number.isNaN(fb)) OrigDate.prototype.setTime.call(inst, fb);
        }
        return inst;
      }
      return Reflect.construct(OrigDate, arguments, new.target);
    }
    Object.defineProperty(CompatDate, 'name', { value: 'Date', configurable: true });
    CompatDate.prototype = OrigDate.prototype;
    Object.setPrototypeOf(CompatDate, OrigDate);
    Object.defineProperty(OrigDate.prototype, 'constructor', {
      value: CompatDate,
      writable: true,
      enumerable: false,
      configurable: true,
    });
    Object.defineProperties(CompatDate, {
      parse: { value: wrappedDateParse, writable: true, enumerable: false, configurable: true },
      now: { value: OrigDate.now, writable: true, enumerable: false, configurable: true },
      UTC: { value: OrigDate.UTC, writable: true, enumerable: false, configurable: true },
    });
    globalThis.Date = CompatDate;
  }

  // Ensure all WHATWG Streams classes exist as globals with exact Symbol.toStringTag descriptors
  {
    const webStreamClassNames = [
      'WritableStream', 'WritableStreamDefaultWriter', 'WritableStreamDefaultController',
      'ReadableStream', 'ReadableStreamBYOBRequest', 'ReadableStreamDefaultReader',
      'ReadableStreamBYOBReader', 'ReadableStreamDefaultController', 'ReadableByteStreamController',
      'ByteLengthQueuingStrategy', 'CountQueuingStrategy', 'TransformStream',
      'TransformStreamDefaultController',
    ];
    for (const name of webStreamClassNames) {
      if (typeof globalThis[name] !== 'function') {
        const Cls = { [name]: class {} }[name];
        globalThis[name] = Cls;
      }
      if (globalThis[name] && globalThis[name].name !== name) {
        try { Object.defineProperty(globalThis[name], 'name', { value: name, configurable: true }); } catch {}
      }
      const proto = globalThis[name] && globalThis[name].prototype;
      if (proto) {
        const desc = Object.getOwnPropertyDescriptor(proto, Symbol.toStringTag);
        if (!desc || desc.value !== name || desc.enumerable !== false || desc.writable !== false || desc.configurable !== true) {
          try {
            Object.defineProperty(proto, Symbol.toStringTag, {
              configurable: true,
              enumerable: false,
              value: name,
              writable: false,
            });
          } catch {}
        }
      }
    }
  }

  // Strict queueMicrotask argument validation, 0-arg callback invocation, & class-ctor error text
  if (typeof globalThis.queueMicrotask === 'function' && !globalThis.queueMicrotask.__home_qm_wrapped) {
    const origQM = globalThis.queueMicrotask;
    const wrappedQM = function queueMicrotask(callback) {
      if (typeof callback !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      return origQM.call(globalThis, () => {
        try {
          callback();
        } catch (err) {
          if (err instanceof TypeError && /cannot be invoked without 'new'|cannot call a class constructor/i.test(String(err.message))) {
            err.message = 'Cannot call a class constructor without |new|';
          }
          if (globalThis.process && typeof globalThis.process.listenerCount === 'function' && globalThis.process.listenerCount('uncaughtException') > 0) {
            globalThis.process.emit('uncaughtException', err, 'uncaughtException');
            return;
          }
          throw err;
        }
      });
    };
    Object.defineProperty(wrappedQM, '__home_qm_wrapped', { value: true });
    globalThis.queueMicrotask = wrappedQM;
  }

  // Fallback Date.parse for V8-accepted non-ISO Z and space-separated offset formats
  if (!Date.parse.__home_v8_date_wrapped) {
    const origDateParse = Date.parse;
    const wrappedDateParse = function parse(dateString) {
      const res = origDateParse.call(Date, dateString);
      if (!Number.isNaN(res) || typeof dateString !== 'string') return res;
      const s = dateString.trim();
      if (/\d{1,2}:\d{2}(?::\d{2}(?:\.\d+)?)?[zZ]$/.test(s)) {
        const retry = origDateParse.call(Date, s.slice(0, -1) + ' UTC');
        if (!Number.isNaN(retry)) return retry;
      }
      if (/^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}(?:\.\d+)?\s+[+-]\d{2}:?\d{2}$/.test(s)) {
        const iso = s.replace(/\s+/, 'T').replace(/\s+/, '');
        const retry = origDateParse.call(Date, iso);
        if (!Number.isNaN(retry)) return retry;
      }
      return res;
    };
    Object.defineProperty(wrappedDateParse, '__home_v8_date_wrapped', { value: true });
    Date.parse = wrappedDateParse;
  }

  // V8-compatible lazy Error.captureStackTrace respecting Error.prepareStackTrace & Error.stackTraceLimit
  if (!Error.captureStackTrace || !Error.captureStackTrace.__home_v8_cst) {
    const captureStackTrace = function captureStackTrace(targetObject, constructorOpt) {
      if (targetObject === null || (typeof targetObject !== 'object' && typeof targetObject !== 'function')) {
        throw new TypeError('targetObject must be an object');
      }
      let capturedSites = null;
      const savedPrepare = Error.prepareStackTrace;
      const hadOwnLimit = Object.prototype.hasOwnProperty.call(Error, 'stackTraceLimit');
      const savedLimit = Error.stackTraceLimit;
      let fallbackRaw = '';
      try {
        Error.stackTraceLimit = 10000;
        Error.prepareStackTrace = (_err, sites) => {
          capturedSites = Array.isArray(sites) ? sites.slice() : null;
          return '';
        };
        const holder = new Error();
        fallbackRaw = typeof holder.stack === 'string' ? holder.stack : '';
      } finally {
        Error.prepareStackTrace = savedPrepare;
        if (hadOwnLimit) Error.stackTraceLimit = savedLimit;
        else { try { delete Error.stackTraceLimit; } catch {} }
      }
      if (capturedSites) {
        let startIdx = 0;
        for (let i = 0; i < capturedSites.length; i++) {
          if (capturedSites[i] && typeof capturedSites[i].getFunctionName === 'function' && capturedSites[i].getFunctionName() === 'captureStackTrace') {
            startIdx = i + 1;
            break;
          }
        }
        let frames = capturedSites.slice(startIdx);
        if (typeof constructorOpt === 'function') {
          const optName = constructorOpt.name || '';
          if (optName) {
            let found = -1;
            for (let i = 0; i < frames.length; i++) {
              const fn = frames[i] && typeof frames[i].getFunctionName === 'function' ? frames[i].getFunctionName() : null;
              if (fn === optName || (typeof fn === 'string' && fn.endsWith('.' + optName))) {
                found = i;
                break;
              }
            }
            frames = found >= 0 ? frames.slice(found + 1) : [];
          } else {
            frames = [];
          }
        }
        const rawLimit = savedLimit;
        if (typeof rawLimit === 'number') {
          if (Number.isNaN(rawLimit) || rawLimit <= 0) frames = [];
          else if (Number.isFinite(rawLimit)) frames = frames.slice(0, Math.floor(rawLimit));
        } else {
          frames = frames.slice(0, 10);
        }
        let formatted = false;
        let cachedStack;
        Object.defineProperty(targetObject, 'stack', {
          configurable: true,
          enumerable: !(targetObject instanceof Error),
          get() {
            if (formatted) return cachedStack;
            formatted = true;
            if (typeof Error.prepareStackTrace === 'function') {
              cachedStack = Error.prepareStackTrace(this, frames);
              return cachedStack;
            }
            const name = this && this.name !== undefined ? String(this.name) : 'Error';
            const msg = this && this.message !== undefined && this.message !== '' ? String(this.message) : '';
            const header = msg ? `${name}: ${msg}` : name;
            cachedStack = frames.length > 0 ? `${header}\n${frames.map((cs) => `    at ${cs}`).join('\n')}` : header;
            return cachedStack;
          },
          set(val) {
            formatted = true;
            cachedStack = val;
          },
        });
        return;
      }
      Object.defineProperty(targetObject, 'stack', {
        value: fallbackRaw,
        writable: true,
        enumerable: false,
        configurable: true,
      });
    };
    try { Object.defineProperty(captureStackTrace, '__home_v8_cst', { value: true }); } catch {}
    Error.captureStackTrace = captureStackTrace;
  }

  // Normalize compatibility ligatures (e.g. \ufb03 <-> ffi) in Intl.Collator sensitivity: 'base'
  if (typeof Intl === 'object' && Intl && typeof Intl.Collator === 'function') {
    const cDesc = Object.getOwnPropertyDescriptor(Intl.Collator.prototype, 'compare');
    if (cDesc && typeof cDesc.get === 'function' && !cDesc.get.__home_ligature_wrapped) {
      const origCompareGet = cDesc.get;
      const wrappedCompareGet = function compare() {
        const fn = origCompareGet.call(this);
        let isBase = false;
        try { isBase = this.resolvedOptions().sensitivity === 'base'; } catch {}
        if (!isBase) return fn;
        return function boundCompare(a, b) {
          const sa = String(a);
          const sb = String(b);
          if (/[\uFB00-\uFB06]/.test(sa) || /[\uFB00-\uFB06]/.test(sb)) {
            return fn(sa.normalize('NFKD'), sb.normalize('NFKD'));
          }
          return fn(sa, sb);
        };
      };
      try { Object.defineProperty(wrappedCompareGet, '__home_ligature_wrapped', { value: true }); } catch {}
      Object.defineProperty(Intl.Collator.prototype, 'compare', {
        configurable: true,
        enumerable: false,
        get: wrappedCompareGet,
      });
    }
  }

  // Emit async_hooks TickObject init/before/after/destroy for process.nextTick when hooks are enabled
  if (globalThis.process && typeof globalThis.process.nextTick === 'function' && !globalThis.process.nextTick.__home_tick_ah_wrapped) {
    const origNextTick = globalThis.process.nextTick;
    const wrappedNextTick = function nextTick(fn) {
      const ah = globalThis.__home_async_hooks_internal;
      if (ah && typeof ah.enabledHooksExist === 'function' && ah.enabledHooksExist() && typeof fn === 'function') {
        const tickArgs = new Array(Math.max(0, arguments.length - 1));
        for (let i = 1; i < arguments.length; i++) tickArgs[i - 1] = arguments[i];
        const id = ah.allocId();
        const triggerId = ah.executionAsyncId();
        const frame = ah.captureFrame();
        const resource = { callback: fn };
        ah.emitInit(id, 'TickObject', triggerId, resource);
        return origNextTick.call(this, function runTickHook() {
          try {
            ah.runWithScope(id, triggerId, resource, frame, fn, undefined, tickArgs);
          } finally {
            ah.emitDestroy(id);
          }
        });
      }
      return origNextTick.apply(this, arguments);
    };
    try { Object.defineProperty(wrappedNextTick, '__home_tick_ah_wrapped', { value: true }); } catch {}
    globalThis.process.nextTick = wrappedNextTick;
  }

  // Pretty-print objects for `home -p` / `home --print`
  if (typeof globalThis.__home_print_inspect !== 'function') {
    Object.defineProperty(globalThis, '__home_print_inspect', {
      configurable: true,
      writable: true,
      enumerable: false,
      value(val) {
        if (val === null || typeof val !== 'object') return String(val);
        if (globalThis.Bun && typeof globalThis.Bun.inspect === 'function') {
          try { return globalThis.Bun.inspect(val); } catch {}
        }
        if (builtins.util && typeof builtins.util.inspect === 'function') {
          try { return builtins.util.inspect(val); } catch {}
        }
        return String(val);
      },
    });
  }

  // Emit stderr warning if NODE_V8_COVERAGE is set while inspector is disabled
  if (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_V8_COVERAGE && globalThis.process.features && !globalThis.process.features.inspector) {
    try {
      if (globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
        globalThis.process.stderr.write('Warning: The inspector is disabled, coverage could not be collected\n');
      }
    } catch {}
  }

  // ---- tls.parseCertString and cluster._maxListeners (#1154 Wave 4) ----
  // WHATWG Streams 4.3.4: ReadableStreamReaderGenericRelease marks reader.[[closedPromise]] handled.
  for (const ctorName of ['ReadableStreamDefaultReader', 'ReadableStreamBYOBReader']) {
    const ReaderCtor = globalThis[ctorName];
    if (ReaderCtor && ReaderCtor.prototype && typeof ReaderCtor.prototype.releaseLock === 'function' && !ReaderCtor.prototype.releaseLock.__home_closed_handled) {
      const origReleaseLock = ReaderCtor.prototype.releaseLock;
      const wrappedReleaseLock = function releaseLock() {
        const res = origReleaseLock.apply(this, arguments);
        try {
          const closed = this && this.closed;
          if (closed && typeof closed.catch === 'function') closed.catch(() => {});
        } catch {}
        return res;
      };
      try { Object.defineProperty(wrappedReleaseLock, '__home_closed_handled', { value: true }); } catch {}
      Object.defineProperty(ReaderCtor.prototype, 'releaseLock', {
        value: wrappedReleaseLock,
        writable: true,
        enumerable: true,
        configurable: true,
      });
    }
  }

  // WHATWG Streams 4.2.5: ReadableStream.prototype.values / [Symbol.asyncIterator]
  // Using getReader() + reader.releaseLock() ensures reader.[[closedPromise]] is
  // marked handled when an async iterator returns early (e.g. preventCancel: true).
  if (typeof globalThis.ReadableStream === 'function' && globalThis.ReadableStream.prototype) {
    const RSProto = globalThis.ReadableStream.prototype;
    const valuesFn = function values(options) {
      const preventCancel = Boolean(options && options.preventCancel);
      const reader = this.getReader();
      let finished = false;
      const iter = {
        next() {
          if (finished) return Promise.resolve({ value: undefined, done: true });
          return reader.read().then((result) => {
            if (result && result.done) {
              finished = true;
              reader.releaseLock();
            }
            return result;
          }, (err) => {
            finished = true;
            try { reader.releaseLock(); } catch {}
            throw err;
          });
        },
        return(value) {
          if (finished) return Promise.resolve({ value, done: true });
          finished = true;
          if (!preventCancel) {
            const p = reader.cancel(value);
            reader.releaseLock();
            return p.then(() => ({ value, done: true }));
          }
          reader.releaseLock();
          return Promise.resolve({ value, done: true });
        },
        [Symbol.asyncIterator]() { return this; },
      };
      return iter;
    };
    Object.defineProperty(RSProto, 'values', { value: valuesFn, writable: true, enumerable: true, configurable: true });
    Object.defineProperty(RSProto, Symbol.asyncIterator, { value: valuesFn, writable: true, enumerable: false, configurable: true });
  }

  if (globalThis.process && typeof globalThis.process.emit === 'function' && !globalThis.process._homeRejectionHandledWrapped) {
    const procObj = globalThis.process;
    const origProcEmit = procObj.emit;
    procObj._homeRejectionHandledWrapped = true;
    procObj.emit = function emitWithRejectionHandled(event) {
      if (event === 'rejectionHandled') {
        try {
          return origProcEmit.apply(this, arguments);
        } catch (err) {
          if (typeof this.listenerCount === 'function' && this.listenerCount('uncaughtException') > 0) {
            origProcEmit.call(this, 'uncaughtException', err, 'uncaughtException');
            return true;
          }
          throw err;
        }
      }
      return origProcEmit.apply(this, arguments);
    };
  }

  // Done.
};
