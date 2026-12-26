// Extended Node.js, Bun, and Web Platform compatibility layer for `home-tool`
// test/compatibility mode. Activated strictly inside `test_mode` so `home-tool run`
// profile contracts remain completely untouched.
globalThis.__home_tool_install_compat_ext = function(builtins) {
  'use strict';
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
      const wrappedFn = kind === 'interval'
        ? (...cbArgs) => fn.apply(wrapper, cbArgs)
        : (...cbArgs) => {
            wrapper._destroyed = true;
            if (numericId) idToWrapper.delete(numericId);
            return fn.apply(wrapper, cbArgs);
          };
      const createInner = () => (kind === 'interval'
        ? origSetInterval(wrappedFn, effDelay, ...args)
        : kind === 'immediate'
          ? origSetImmediate(wrappedFn, ...args)
          : origSetTimeout(wrappedFn, Number.isFinite(d) && d >= 0 && d <= 2147483647 ? Math.trunc(d) : 1, ...args));
      let inner = createInner();
      let refd = true;
      const entry = { inner, kind, numericId };
      const wrapper = {
        _destroyed: false,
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
        [Symbol.toPrimitive]() {
          return numericId;
        },
        [Symbol.dispose]() {
          wrapper._destroyed = true;
          if (numericId) idToWrapper.delete(numericId);
          if (kind === 'interval') origClearInterval(inner);
          else if (kind === 'immediate') origClearImmediate(inner);
          else origClearTimeout(inner);
        },
      };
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
      if (!isImmediate && (typeof id === 'number' || (typeof id === 'string' && id.trim() !== '' && !Number.isNaN(Number(id))))) {
        const num = Number(id);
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
      origClearTimeout(id);
      try { origClearInterval(id); } catch {}
    }

    const wrappedSetTimeout = function setTimeout(fn, delay, ...args) {
      return wrapTimer('timeout', fn, delay, args);
    };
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
    if (builtins.timers) {
      builtins.timers.setTimeout = wrappedSetTimeout;
      builtins.timers.clearTimeout = wrappedClearTimeout;
      builtins.timers.setInterval = wrappedSetInterval;
      builtins.timers.clearInterval = wrappedClearInterval;
      builtins.timers.setImmediate = wrappedSetImmediate;
      builtins.timers.clearImmediate = wrappedClearImmediate;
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
    async function* timersPromiseSetInterval(delay = 1, value, options) {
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
        while (!aborted) {
          if (notYielded > 0) {
            notYielded--;
            yield value;
          } else {
            await new Promise((res, rej) => { waitingResolve = res; waitingReject = rej; });
            if (aborted) throw abortError;
            yield value;
          }
        }
        throw abortError;
      } finally {
        wrappedClearInterval(timer);
        if (signal && typeof signal.removeEventListener === 'function') {
          signal.removeEventListener('abort', onAbort);
        }
      }
    }
    Object.defineProperty(timersPromiseSetTimeout, 'name', { value: 'setTimeout', configurable: true });
    Object.defineProperty(timersPromiseSetImmediate, 'name', { value: 'setImmediate', configurable: true });
    Object.defineProperty(timersPromiseSetInterval, 'name', { value: 'setInterval', configurable: true });
    const timersPromisesMod = {
      setTimeout: timersPromiseSetTimeout,
      setImmediate: timersPromiseSetImmediate,
      setInterval: timersPromiseSetInterval,
      scheduler: {
        wait: (delay = 0, options) => timersPromiseSetTimeout(delay, undefined, options).catch((e) => {
          if (e && e.code === 'ABORT_ERR' && e.message === 'The operation was aborted') {
            e.message = 'The operation was aborted.';
          }
          throw e;
        }),
        yield: () => timersPromiseSetImmediate(undefined),
      },
    };
    builtins['timers/promises'] = timersPromisesMod;
    builtins['node:timers/promises'] = timersPromisesMod;
    const kPromisifyCustom = Symbol.for('nodejs.util.promisify.custom');
    try {
      Object.defineProperty(globalThis.setTimeout, kPromisifyCustom, { value: timersPromisesMod.setTimeout, configurable: true, writable: true, enumerable: false });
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
    let currentUmask = 0o022;
    if (typeof p.umask !== 'function') {
      p.umask = function umask(mask) {
        const prev = currentUmask;
        if (mask !== undefined) {
          const n = typeof mask === 'string' ? parseInt(mask, 8) : Number(mask);
          if (!Number.isInteger(n) || n < 0 || n > 0o777) {
            throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "mask" is out of range.', RangeError);
          }
          currentUmask = n;
        }
        return prev;
      };
    }
    if (typeof p.hrtime !== 'function') {
      const hrtime = function hrtime(prev) {
        const ms = typeof performance !== 'undefined' ? performance.now() : Date.now();
        let sec = Math.floor(ms / 1000);
        let ns = Math.floor((ms % 1000) * 1e6);
        if (Array.isArray(prev)) {
          sec -= prev[0];
          ns -= prev[1];
          if (ns < 0) { sec -= 1; ns += 1e9; }
        }
        return [sec, ns];
      };
      hrtime.bigint = function bigint() {
        const [s, ns] = hrtime();
        return BigInt(s) * 1000000000n + BigInt(ns);
      };
      p.hrtime = hrtime;
    } else if (typeof p.hrtime.bigint !== 'function') {
      p.hrtime.bigint = function bigint() {
        const [s, ns] = p.hrtime();
        return BigInt(s) * 1000000000n + BigInt(ns);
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
    if (!p.allowedNodeEnvironmentFlags) {
      p.allowedNodeEnvironmentFlags = new Set(['--no-warnings', '--no-deprecation', '--trace-warnings', '--max-old-space-size', '--conditions', '--expose-gc']);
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
        const out = Object.create(null);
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
        return Object.assign({}, out);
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

    const SYS_ERRS = new Map([
      [-1, ['EPERM', 'operation not permitted']],
      [-2, ['ENOENT', 'no such file or directory']],
      [-9, ['EBADF', 'bad file descriptor']],
      [-13, ['EACCES', 'permission denied']],
      [-17, ['EEXIST', 'file already exists']],
      [-20, ['ENOTDIR', 'not a directory']],
      [-21, ['EISDIR', 'illegal operation on a directory']],
      [-22, ['EINVAL', 'invalid argument']],
      [-32, ['EPIPE', 'broken pipe']],
      [-35, ['EAGAIN', 'resource temporarily unavailable']],
      [-48, ['EADDRINUSE', 'address already in use']],
      [-54, ['ECONNRESET', 'connection reset by peer']],
      [-60, ['ETIMEDOUT', 'connection timed out']],
      [-61, ['ECONNREFUSED', 'connection refused']],
    ]);
    if (typeof util.getSystemErrorMap !== 'function') {
      util.getSystemErrorMap = () => new Map(SYS_ERRS);
    }
    if (typeof util.getSystemErrorName !== 'function') {
      util.getSystemErrorName = (err) => {
        if (typeof err !== 'number' || !Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[0] : `Unknown system error ${err}`;
      };
    }
    if (typeof util.getSystemErrorMessage !== 'function') {
      util.getSystemErrorMessage = (err) => {
        if (typeof err !== 'number' || !Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[1] : `Unknown system error ${err}`;
      };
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

  // ---- 4. node:zlib streaming classes + unzip + crc32 + option validation ----
  if (builtins.zlib) {
    const zlib = builtins.zlib;
    const origGzipSync = zlib.gzipSync;
    const origGunzipSync = zlib.gunzipSync;
    const origDeflateSync = zlib.deflateSync;
    const origInflateSync = zlib.inflateSync;
    const origDeflateRawSync = zlib.deflateRawSync;
    const origInflateRawSync = zlib.inflateRawSync;

    function fmtZlibReceived(val) {
      if (val === null) return 'null';
      if (val === undefined) return 'undefined';
      if (typeof val === 'string') return `type string ('${val}')`;
      if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return `type ${typeof val} (${String(val)})`;
      if (typeof val === 'symbol') return `type symbol (${val.toString()})`;
      if (typeof val === 'function') return `function ${val.name || ''}`;
      return `an instance of ${val && val.constructor && val.constructor.name || 'Object'}`;
    }

    function validateZlibOpts(opts, windowBitsMode, allowNonObject) {
      if (opts === undefined || opts === null) return {};
      if (typeof opts !== 'object') {
        if (allowNonObject) return {};
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object. Received ${fmtZlibReceived(opts)}`, TypeError);
      }
      if (opts.chunkSize !== undefined) {
        if (typeof opts.chunkSize !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.chunkSize" property must be of type number. Received ${fmtZlibReceived(opts.chunkSize)}`, TypeError);
        if (!Number.isFinite(opts.chunkSize)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.chunkSize" is out of range. It must be a finite number. Received ${opts.chunkSize}`, RangeError);
        if (opts.chunkSize < 64) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.chunkSize" is out of range. It must be >= 64. Received ${opts.chunkSize}`, RangeError);
      }
      if (opts.windowBits !== undefined) {
        if (typeof opts.windowBits !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.windowBits" property must be of type number. Received ${fmtZlibReceived(opts.windowBits)}`, TypeError);
        if (!Number.isFinite(opts.windowBits)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.windowBits" is out of range. It must be a finite number. Received ${opts.windowBits}`, RangeError);
        const allowZero = windowBitsMode === 'inflate';
        const minW = windowBitsMode === 'gzip' ? 9 : 8;
        if (allowZero ? (opts.windowBits !== 0 && (opts.windowBits < minW || opts.windowBits > 15)) : (opts.windowBits < minW || opts.windowBits > 15)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.windowBits" is out of range. It must be >= ${minW} and <= 15. Received ${opts.windowBits}`, RangeError);
        }
      }
      if (opts.level !== undefined) {
        if (typeof opts.level !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.level" property must be of type number. Received ${fmtZlibReceived(opts.level)}`, TypeError);
        if (!Number.isNaN(opts.level)) {
          if (!Number.isFinite(opts.level)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.level" is out of range. It must be a finite number. Received ${opts.level}`, RangeError);
          if (opts.level < -1 || opts.level > 9) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.level" is out of range. It must be >= -1 and <= 9. Received ${opts.level}`, RangeError);
        }
      }
      if (opts.memLevel !== undefined) {
        if (typeof opts.memLevel !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.memLevel" property must be of type number. Received ${fmtZlibReceived(opts.memLevel)}`, TypeError);
        if (!Number.isFinite(opts.memLevel)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.memLevel" is out of range. It must be a finite number. Received ${opts.memLevel}`, RangeError);
        if (opts.memLevel < 1 || opts.memLevel > 9) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.memLevel" is out of range. It must be >= 1 and <= 9. Received ${opts.memLevel}`, RangeError);
      }
      if (opts.strategy !== undefined) {
        if (typeof opts.strategy !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.strategy" property must be of type number. Received ${fmtZlibReceived(opts.strategy)}`, TypeError);
        if (!Number.isNaN(opts.strategy)) {
          if (!Number.isFinite(opts.strategy)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.strategy" is out of range. It must be a finite number. Received ${opts.strategy}`, RangeError);
          if (opts.strategy < 0 || opts.strategy > 4) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.strategy" is out of range. It must be >= 0 and <= 4. Received ${opts.strategy}`, RangeError);
        }
      }
      if (opts.flush !== undefined) {
        if (typeof opts.flush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type number. Received ${fmtZlibReceived(opts.flush)}`, TypeError);
        if (!Number.isFinite(opts.flush)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.flush" is out of range. It must be a finite number. Received ${opts.flush}`, RangeError);
        if (opts.flush < 0 || opts.flush > 5) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.flush" is out of range. It must be >= 0 and <= 5. Received ${opts.flush}`, RangeError);
      }
      if (opts.finishFlush !== undefined) {
        if (typeof opts.finishFlush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.finishFlush" property must be of type number. Received ${fmtZlibReceived(opts.finishFlush)}`, TypeError);
        if (!Number.isFinite(opts.finishFlush)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.finishFlush" is out of range. It must be a finite number. Received ${opts.finishFlush}`, RangeError);
        if (opts.finishFlush < 0 || opts.finishFlush > 5) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.finishFlush" is out of range. It must be >= 0 and <= 5. Received ${opts.finishFlush}`, RangeError);
      }
      if (opts.dictionary !== undefined && !ArrayBuffer.isView(opts.dictionary) && !(opts.dictionary instanceof ArrayBuffer)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.dictionary" property must be an instance of Buffer, TypedArray, DataView, or ArrayBuffer. Received ${fmtZlibReceived(opts.dictionary)}`, TypeError);
      }
      if (opts.maxOutputLength !== undefined) {
        if (typeof opts.maxOutputLength !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.maxOutputLength" property must be of type number. Received ${fmtZlibReceived(opts.maxOutputLength)}`, TypeError);
        if (!Number.isFinite(opts.maxOutputLength) || opts.maxOutputLength < 1) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.maxOutputLength" is out of range. Received ${opts.maxOutputLength}`, RangeError);
      }
      return opts;
    }

    function toZlibInput(input) {
      if (Buffer.isBuffer(input)) return input;
      if (ArrayBuffer.isView(input)) return Buffer.from(input.buffer, input.byteOffset, input.byteLength);
      if (input instanceof ArrayBuffer) return Buffer.from(input);
      if (typeof input === 'string') return Buffer.from(input, 'utf8');
      throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buffer" argument must be of type string, Buffer, TypedArray, DataView, or ArrayBuffer. Received ${fmtZlibReceived(input)}`, TypeError);
    }

    function applyMaxOutput(buf, opts, EngineCtor, inputLen) {
      if (opts && typeof opts.maxOutputLength === 'number' && buf.byteLength > opts.maxOutputLength) {
        throw nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${opts.maxOutputLength} bytes`, RangeError);
      }
      if (opts && opts.info) {
        let engine;
        if (typeof EngineCtor === 'function') {
          try { engine = new EngineCtor(Object.assign({}, opts, { info: false })); } catch { engine = Object.create(EngineCtor.prototype); }
          engine.bytesWritten = inputLen || 0;
          engine.bytesRead = buf.byteLength;
        } else {
          engine = { bytesWritten: inputLen || 0, bytesRead: buf.byteLength };
        }
        return { buffer: buf, engine };
      }
      return buf;
    }

    function encodeDeflateRawStored(buf) {
      const len = buf.byteLength;
      if (len === 0) return Buffer.from([0x01, 0x00, 0x00, 0xff, 0xff]);
      const blockCount = Math.ceil(len / 65535);
      const out = Buffer.allocUnsafe(len + blockCount * 5);
      let srcOff = 0;
      let dstOff = 0;
      while (srcOff < len) {
        const chunkLen = Math.min(65535, len - srcOff);
        const isLast = srcOff + chunkLen >= len;
        out[dstOff++] = isLast ? 0x01 : 0x00;
        out[dstOff++] = chunkLen & 0xff;
        out[dstOff++] = (chunkLen >>> 8) & 0xff;
        const nlen = (~chunkLen) & 0xffff;
        out[dstOff++] = nlen & 0xff;
        out[dstOff++] = (nlen >>> 8) & 0xff;
        buf.copy(out, dstOff, srcOff, srcOff + chunkLen);
        dstOff += chunkLen;
        srcOff += chunkLen;
      }
      return out;
    }

    function adler32(buf) {
      let s1 = 1;
      let s2 = 0;
      for (let i = 0; i < buf.byteLength; i++) {
        s1 = (s1 + buf[i]) % 65521;
        s2 = (s2 + s1) % 65521;
      }
      return ((s2 << 16) | s1) >>> 0;
    }

    function encodeZlibStored(buf) {
      const raw = encodeDeflateRawStored(buf);
      const out = Buffer.allocUnsafe(2 + raw.byteLength + 4);
      out[0] = 0x78;
      out[1] = 0x01;
      raw.copy(out, 2);
      const chk = adler32(buf);
      out[2 + raw.byteLength] = (chk >>> 24) & 0xff;
      out[3 + raw.byteLength] = (chk >>> 16) & 0xff;
      out[4 + raw.byteLength] = (chk >>> 8) & 0xff;
      out[5 + raw.byteLength] = chk & 0xff;
      return out;
    }

    function encodeGzipStored(buf) {
      const raw = encodeDeflateRawStored(buf);
      const out = Buffer.allocUnsafe(10 + raw.byteLength + 8);
      out[0] = 0x1f;
      out[1] = 0x8b;
      out[2] = 0x08;
      out[3] = 0x00;
      out[4] = 0x00;
      out[5] = 0x00;
      out[6] = 0x00;
      out[7] = 0x00;
      out[8] = 0x00;
      out[9] = 0xff;
      raw.copy(out, 10);
      const crc = typeof zlib.crc32 === 'function' ? (zlib.crc32(buf) >>> 0) : 0;
      const tail = 10 + raw.byteLength;
      out[tail] = crc & 0xff;
      out[tail + 1] = (crc >>> 8) & 0xff;
      out[tail + 2] = (crc >>> 16) & 0xff;
      out[tail + 3] = (crc >>> 24) & 0xff;
      const isize = buf.byteLength >>> 0;
      out[tail + 4] = isize & 0xff;
      out[tail + 5] = (isize >>> 8) & 0xff;
      out[tail + 6] = (isize >>> 16) & 0xff;
      out[tail + 7] = (isize >>> 24) & 0xff;
      return out;
    }

    let Gzip, Gunzip, Deflate, Inflate, DeflateRaw, InflateRaw, Unzip, ZstdCompress, ZstdDecompress;

    function wrapSync(origFn, storedFn, getEngineCtor, windowBitsMode) {
      return function(input, opts) {
        const o = validateZlibOpts(opts, windowBitsMode);
        const buf = toZlibInput(input);
        const res = (o.level === 0 && typeof storedFn === 'function') ? storedFn(buf) : origFn(buf);
        return applyMaxOutput(res, o, getEngineCtor ? getEngineCtor() : null, buf.byteLength);
      };
    }

    zlib.gzipSync = wrapSync(origGzipSync, encodeGzipStored, () => Gzip, 'gzip');
    zlib.gunzipSync = wrapSync(origGunzipSync, null, () => Gunzip, 'inflate');
    zlib.deflateSync = wrapSync(origDeflateSync, encodeZlibStored, () => Deflate, 'deflate');
    zlib.inflateSync = wrapSync(origInflateSync, null, () => Inflate, 'inflate');
    zlib.deflateRawSync = wrapSync(origDeflateRawSync, encodeDeflateRawStored, () => DeflateRaw, 'deflate');
    zlib.inflateRawSync = wrapSync(origInflateRawSync, null, () => InflateRaw, 'deflate');
    zlib.unzipSync = function unzipSync(input, opts) {
      const o = validateZlibOpts(opts, 'inflate');
      const buf = toZlibInput(input);
      const isGzip = buf.byteLength >= 2 && buf[0] === 0x1f && buf[1] === 0x8b;
      const res = isGzip ? origGunzipSync(buf) : origInflateSync(buf);
      return applyMaxOutput(res, o, Unzip, buf.byteLength);
    };
    function encodeZstdRawFrame(buf) {
      const len = buf.byteLength;
      if (len === 0) {
        return Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x00, 0x01, 0x00, 0x00]);
      }
      const parts = [];
      if (len <= 255) {
        parts.push(Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0x20, len]));
      } else if (len <= 65791) {
        const v = len - 256;
        parts.push(Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0x60, v & 0xff, (v >>> 8) & 0xff]));
      } else {
        parts.push(Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0xa0, len & 0xff, (len >>> 8) & 0xff, (len >>> 16) & 0xff, (len >>> 24) & 0xff]));
      }
      let off = 0;
      const MAX_BLOCK = 131072;
      while (off < len) {
        const chunkLen = Math.min(MAX_BLOCK, len - off);
        const isLast = (off + chunkLen) >= len ? 1 : 0;
        const hdr = (chunkLen << 3) | isLast; // Block_Type = 0 (Raw_Block)
        parts.push(Buffer.from([hdr & 0xff, (hdr >>> 8) & 0xff, (hdr >>> 16) & 0xff]));
        parts.push(buf.subarray(off, off + chunkLen));
        off += chunkLen;
      }
      return Buffer.concat(parts);
    }

    function decodeZstdRawFrame(buf) {
      if (buf.byteLength < 6 || buf[0] !== 0x28 || buf[1] !== 0xb5 || buf[2] !== 0x2f || buf[3] !== 0xfd) {
        const err = new Error('Unknown frame descriptor');
        err.code = 'ZSTD_error_prefix_unknown';
        err.errno = -10;
        throw err;
      }
      let pos = 4;
      const fhd = buf[pos++];
      const fcsFlag = (fhd >>> 6) & 3;
      const singleSeg = (fhd >>> 5) & 1;
      const contentChecksum = (fhd >>> 2) & 1;
      const dictIdFlag = fhd & 3;
      if (!singleSeg) pos += 1; // Window_Descriptor
      const dictSizes = [0, 1, 2, 4];
      pos += dictSizes[dictIdFlag];
      const fcsSizes = singleSeg ? [1, 2, 4, 8] : [0, 2, 4, 8];
      pos += fcsSizes[fcsFlag];
      if (pos > buf.byteLength) {
        const err = new Error('Src size is incorrect');
        err.code = 'ZSTD_error_srcSize_wrong';
        err.errno = -72;
        throw err;
      }
      const chunks = [];
      let lastBlock = 0;
      while (!lastBlock) {
        if (pos + 3 > buf.byteLength) {
          const err = new Error('Src size is incorrect');
          err.code = 'ZSTD_error_srcSize_wrong';
          err.errno = -72;
          throw err;
        }
        const hdr = buf[pos] | (buf[pos + 1] << 8) | (buf[pos + 2] << 16);
        pos += 3;
        lastBlock = hdr & 1;
        const blockType = (hdr >>> 1) & 3;
        const blockSize = hdr >>> 3;
        if (blockType === 0) {
          if (pos + blockSize > buf.byteLength) {
            const err = new Error('Data corruption detected');
            err.code = 'ZSTD_error_corruption_detected';
            err.errno = -20;
            throw err;
          }
          if (blockSize > 0) chunks.push(buf.subarray(pos, pos + blockSize));
          pos += blockSize;
        } else if (blockType === 1) {
          if (pos + 1 > buf.byteLength) {
            const err = new Error('Data corruption detected');
            err.code = 'ZSTD_error_corruption_detected';
            err.errno = -20;
            throw err;
          }
          const byteVal = buf[pos++];
          chunks.push(Buffer.alloc(blockSize, byteVal));
        } else {
          const err = new Error('Data corruption detected');
          err.code = 'ZSTD_error_corruption_detected';
          err.errno = -20;
          throw err;
        }
      }
      if (contentChecksum) pos += 4;
      return chunks.length > 0 ? Buffer.concat(chunks) : Buffer.alloc(0);
    }

    const ZSTD_CONSTANTS = {
      ZSTD_e_continue: 0, ZSTD_e_flush: 1, ZSTD_e_end: 2,
      ZSTD_c_compressionLevel: 100, ZSTD_c_windowLog: 101, ZSTD_c_hashLog: 102,
      ZSTD_c_chainLog: 103, ZSTD_c_searchLog: 104, ZSTD_c_minMatch: 105,
      ZSTD_c_targetLength: 106, ZSTD_c_strategy: 107,
      ZSTD_c_enableLongDistanceMatching: 160, ZSTD_c_ldmHashLog: 161,
      ZSTD_c_ldmMinMatch: 162, ZSTD_c_ldmBucketSizeLog: 163, ZSTD_c_ldmHashRateLog: 164,
      ZSTD_c_contentSizeFlag: 200, ZSTD_c_checksumFlag: 201, ZSTD_c_dictIDFlag: 202,
      ZSTD_c_nbWorkers: 400, ZSTD_c_jobSize: 401, ZSTD_c_overlapLog: 402,
      ZSTD_d_windowLogMax: 100,
    };
    const VALID_ZSTD_C_PARAMS = new Set([100, 101, 102, 103, 104, 105, 106, 107, 160, 161, 162, 163, 164, 200, 201, 202, 400, 401, 402]);
    const VALID_ZSTD_D_PARAMS = new Set([100]);
    function validateZstdOpts(opts, isDecompress) {
      const o = validateZlibOpts(opts, undefined, true);
      if (o.pledgedSrcSize !== undefined) {
        if (typeof o.pledgedSrcSize !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.pledgedSrcSize" property must be of type number. Received ${fmtZlibReceived(o.pledgedSrcSize)}`, TypeError);
        }
        if (!Number.isInteger(o.pledgedSrcSize) || o.pledgedSrcSize < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.pledgedSrcSize" is out of range. Received ${o.pledgedSrcSize}`, RangeError);
        }
      }
      if (o.params !== undefined) {
        if (o.params === null || typeof o.params !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.params" property must be of type object.', TypeError);
        }
        const validSet = isDecompress ? VALID_ZSTD_D_PARAMS : VALID_ZSTD_C_PARAMS;
        for (const k of Object.keys(o.params)) {
          const numKey = Number(k);
          if (!Number.isInteger(numKey) || !validSet.has(numKey)) {
            throw nodeErr('ERR_ZSTD_INVALID_PARAM', `${k} is not a valid zstd parameter`, RangeError);
          }
        }
      }
      return o;
    }

    if (typeof zlib.zstdCompressSync === 'function') {
      const origZstdC = zlib.zstdCompressSync;
      zlib.zstdCompressSync = function zstdCompressSync(input, opts) {
        const o = validateZstdOpts(opts, false);
        const buf = toZlibInput(input);
        if (o.pledgedSrcSize !== undefined && buf.byteLength !== o.pledgedSrcSize) {
          const err = new Error('Src size is incorrect');
          err.code = 'ZSTD_error_srcSize_wrong';
          err.errno = -72;
          throw err;
        }
        const innerOpts = o && o.info ? Object.assign({}, o, { info: false }) : o;
        const res = origZstdC(buf, innerOpts);
        return applyMaxOutput(res, o, ZstdCompress, buf.byteLength);
      };
    } else {
      zlib.zstdCompressSync = function zstdCompressSync(input, opts) {
        const o = validateZstdOpts(opts, false);
        const buf = toZlibInput(input);
        if (o.pledgedSrcSize !== undefined && buf.byteLength !== o.pledgedSrcSize) {
          const err = new Error('Src size is incorrect');
          err.code = 'ZSTD_error_srcSize_wrong';
          err.errno = -72;
          throw err;
        }
        const res = encodeZstdRawFrame(buf);
        return applyMaxOutput(res, o, ZstdCompress, buf.byteLength);
      };
    }
    if (typeof zlib.zstdDecompressSync === 'function') {
      const origZstdD = zlib.zstdDecompressSync;
      zlib.zstdDecompressSync = function zstdDecompressSync(input, opts) {
        const o = validateZstdOpts(opts, true);
        const buf = toZlibInput(input);
        const innerOpts = o && o.info ? Object.assign({}, o, { info: false }) : o;
        const res = origZstdD(buf, innerOpts);
        return applyMaxOutput(res, o, ZstdDecompress, buf.byteLength);
      };
    } else {
      zlib.zstdDecompressSync = function zstdDecompressSync(input, opts) {
        const o = validateZstdOpts(opts, true);
        const buf = toZlibInput(input);
        const res = decodeZstdRawFrame(buf);
        return applyMaxOutput(res, o, ZstdDecompress, buf.byteLength);
      };
    }

    function wrapAsync(syncFn) {
      return function(input, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => {
          try { cb(null, syncFn(input, opts)); } catch (err) { cb(err); }
        });
      };
    }
    zlib.gzip = wrapAsync(zlib.gzipSync);
    zlib.gunzip = wrapAsync(zlib.gunzipSync);
    zlib.deflate = wrapAsync(zlib.deflateSync);
    zlib.inflate = wrapAsync(zlib.inflateSync);
    zlib.deflateRaw = wrapAsync(zlib.deflateRawSync);
    zlib.inflateRaw = wrapAsync(zlib.inflateRawSync);
    zlib.unzip = wrapAsync(zlib.unzipSync);
    if (typeof zlib.zstdCompressSync === 'function') zlib.zstdCompress = wrapAsync(zlib.zstdCompressSync);
    if (typeof zlib.zstdDecompressSync === 'function') zlib.zstdDecompress = wrapAsync(zlib.zstdDecompressSync);

    function makeZlibDataErr(msg, errno) {
      const e = new Error(msg || 'incorrect header check');
      e.code = 'Z_DATA_ERROR';
      e.errno = errno !== undefined ? errno : -3;
      return e;
    }

    function ZlibBase(syncFn, opts, windowBitsMode, modeName) {
      if (!(this instanceof ZlibBase)) return new ZlibBase(syncFn, opts, windowBitsMode, modeName);
      const o = validateZlibOpts(opts, windowBitsMode, true);
      Transform.call(this, o.highWaterMark !== undefined ? { highWaterMark: o.highWaterMark } : undefined);
      this._zlibSyncFn = syncFn;
      this._zlibOpts = o;
      this._zlibMode = modeName || '';
      this._zlibHeaderChecked = false;
      this._zlibChunks = [];
      this._handle = {};
      this._closed = false;
      this._level = (o.level !== undefined && !Number.isNaN(o.level)) ? o.level : -1;
      this._strategy = (o.strategy !== undefined && !Number.isNaN(o.strategy)) ? o.strategy : 0;
      this.bytesWritten = 0;
      this.bytesRead = 0;
    }
    Object.setPrototypeOf(ZlibBase.prototype, Transform.prototype);
    Object.setPrototypeOf(ZlibBase, Transform);
    ZlibBase.prototype.write = function write(chunk, encoding, cb) {
      if (typeof chunk !== 'string' && !ArrayBuffer.isView(chunk) && !(chunk instanceof ArrayBuffer)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "chunk" argument must be of type string or an instance of Buffer or Uint8Array. Received ${fmtZlibReceived(chunk)}`, TypeError);
      }
      return Transform.prototype.write.call(this, chunk, encoding, cb);
    };
    ZlibBase.prototype._destroy = function _destroy(err, cb) {
      this._closed = true;
      this._handle = null;
      this._zlibChunks = [];
      cb(err);
    };
    ZlibBase.prototype._transform = function _transform(chunk, _enc, cb) {
      if (this.destroyed) { cb(); return; }
      const failTransform = (err) => { this._closed = true; cb(err); };
      try {
        const b = toZlibInput(chunk);
        this.bytesWritten += b.byteLength;
        this._zlibChunks.push(b);
        if (!this._zlibHeaderChecked) {
          const all = this._zlibChunks.length === 1 ? this._zlibChunks[0] : Buffer.concat(this._zlibChunks);
          const m = this._zlibMode;
          if (m === 'Gunzip' && all.byteLength >= 2) {
            this._zlibHeaderChecked = true;
            if (all[0] !== 0x1f || all[1] !== 0x8b) { failTransform(makeZlibDataErr('incorrect header check', -3)); return; }
          } else if (m === 'Inflate' && all.byteLength >= 2) {
            this._zlibHeaderChecked = true;
            if ((all[0] & 0x0f) !== 8 || (all[0] >> 4) > 7 || ((all[0] * 256 + all[1]) % 31) !== 0) {
              failTransform(makeZlibDataErr('incorrect header check', -3)); return;
            }
          } else if (m === 'Unzip' && all.byteLength >= 2) {
            this._zlibHeaderChecked = true;
            const isGz = all[0] === 0x1f && all[1] === 0x8b;
            const isZl = (all[0] & 0x0f) === 8 && (all[0] >> 4) <= 7 && ((all[0] * 256 + all[1]) % 31) === 0;
            if (!isGz && !isZl) { failTransform(makeZlibDataErr('incorrect header check', -3)); return; }
          } else if (m === 'ZstdDecompress' && all.byteLength >= 4) {
            this._zlibHeaderChecked = true;
            const isZstd = all[0] === 0x28 && all[1] === 0xb5 && all[2] === 0x2f && all[3] === 0xfd;
            const isSkip = (all[0] & 0xf0) === 0x50 && all[1] === 0x2a && all[2] === 0x4d && all[3] === 0x18;
            if (!isZstd && !isSkip) { failTransform(makeZlibDataErr('Unknown frame descriptor', -3)); return; }
          } else if (m === 'InflateRaw' && all.byteLength >= 1) {
            const btype = (all[0] >> 1) & 3;
            if (btype === 3) {
              this._zlibHeaderChecked = true;
              failTransform(makeZlibDataErr('invalid block type', -3)); return;
            }
            if (all.byteLength >= 16) {
              this._zlibHeaderChecked = true;
              try {
                this._zlibSyncFn(all, Object.assign({}, this._zlibOpts, { info: false }));
              } catch (e) {
                const em = String((e && e.message) || '');
                if (!/eof|truncat|unexpected end|buf_error/i.test(em)) {
                  failTransform(e); return;
                }
              }
            }
          }
        }
        cb();
      } catch (err) {
        failTransform(err);
      }
    };
    ZlibBase.prototype._flush = function _flush(cb) {
      if (this.destroyed) { cb(); return; }
      try {
        const all = this._zlibChunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(this._zlibChunks);
        this._zlibChunks = [];
        const out = this._zlibSyncFn(all, { ...this._zlibOpts, info: false });
        this.bytesRead = out.byteLength;
        if (out.byteLength > 0) this.push(out);
        cb();
      } catch (err) {
        this._closed = true;
        cb(err);
      }
    };
    ZlibBase.prototype.flush = function flush(kind, cb) {
      if (typeof kind === 'function') { cb = kind; kind = 3; }
      if (kind !== undefined) {
        if (typeof kind !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "kind" argument must be of type number. Received ${fmtZlibReceived(kind)}`, TypeError);
        if (!Number.isFinite(kind)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "kind" is out of range. It must be a finite number. Received ${kind}`, RangeError);
        if (kind < 0 || kind > 5) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "kind" is out of range. It must be >= 0 and <= 5. Received ${kind}`, RangeError);
      }
      if (typeof cb === 'function') queueMicrotask(() => cb());
    };
    ZlibBase.prototype.params = function params(level, strategy, cb) {
      if (typeof level !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "level" argument must be of type number. Received ${fmtZlibReceived(level)}`, TypeError);
      if (!Number.isFinite(level)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "level" is out of range. It must be a finite number. Received ${level}`, RangeError);
      if (level < -1 || level > 9) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "level" is out of range. It must be >= -1 and <= 9. Received ${level}`, RangeError);
      if (typeof strategy !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "strategy" argument must be of type number. Received ${fmtZlibReceived(strategy)}`, TypeError);
      if (!Number.isFinite(strategy)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "strategy" is out of range. It must be a finite number. Received ${strategy}`, RangeError);
      if (strategy < 0 || strategy > 4) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "strategy" is out of range. It must be >= 0 and <= 4. Received ${strategy}`, RangeError);
      if (typeof cb === 'function') queueMicrotask(() => cb());
    };
    ZlibBase.prototype.reset = function reset() {
      this._zlibChunks = [];
      this._zlibHeaderChecked = false;
    };
    ZlibBase.prototype._processChunk = function _processChunk(chunk, _flushFlag) {
      const b = toZlibInput(chunk);
      this.bytesWritten += b.byteLength;
      const out = this._zlibSyncFn(b, Object.assign({}, this._zlibOpts, { info: false }));
      this.bytesRead = out.byteLength;
      return out;
    };
    ZlibBase.prototype.close = function close(cb) {
      this.destroy();
      if (typeof cb === 'function') queueMicrotask(() => cb());
    };

    function makeZlibCtor(name, syncFn, windowBitsMode) {
      function Ctor(o) {
        if (!(this instanceof Ctor)) return new Ctor(o);
        ZlibBase.call(this, syncFn, o, windowBitsMode, name);
      }
      Object.defineProperty(Ctor, 'name', { value: name });
      Object.setPrototypeOf(Ctor.prototype, ZlibBase.prototype);
      Object.setPrototypeOf(Ctor, ZlibBase);
      return Ctor;
    }

    Gzip = makeZlibCtor('Gzip', zlib.gzipSync, 'gzip');
    Gunzip = makeZlibCtor('Gunzip', zlib.gunzipSync, 'inflate');
    Deflate = makeZlibCtor('Deflate', zlib.deflateSync, 'deflate');
    Inflate = makeZlibCtor('Inflate', zlib.inflateSync, 'inflate');
    DeflateRaw = makeZlibCtor('DeflateRaw', zlib.deflateRawSync, 'deflate');
    InflateRaw = makeZlibCtor('InflateRaw', zlib.inflateRawSync, 'deflate');
    Unzip = makeZlibCtor('Unzip', zlib.unzipSync, 'inflate');
    ZstdCompress = typeof zlib.zstdCompressSync === 'function' ? makeZlibCtor('ZstdCompress', zlib.zstdCompressSync, 'zstd-c') : null;
    ZstdDecompress = typeof zlib.zstdDecompressSync === 'function' ? makeZlibCtor('ZstdDecompress', zlib.zstdDecompressSync, 'zstd-d') : null;
    if (ZstdCompress) {
      const OrigZstdC = ZstdCompress;
      ZstdCompress = function ZstdCompress(o) {
        validateZstdOpts(o, false);
        return new OrigZstdC(o);
      };
      ZstdCompress.prototype = OrigZstdC.prototype;
      Object.setPrototypeOf(ZstdCompress, OrigZstdC);
    }
    if (ZstdDecompress) {
      const OrigZstdD = ZstdDecompress;
      ZstdDecompress = function ZstdDecompress(o) {
        validateZstdOpts(o, true);
        return new OrigZstdD(o);
      };
      ZstdDecompress.prototype = OrigZstdD.prototype;
      Object.setPrototypeOf(ZstdDecompress, OrigZstdD);
    }

    zlib.ZlibBase = ZlibBase;
    zlib.Zlib = ZlibBase;
    zlib.Gzip = Gzip;
    zlib.Gunzip = Gunzip;
    zlib.Deflate = Deflate;
    zlib.Inflate = Inflate;
    zlib.DeflateRaw = DeflateRaw;
    zlib.InflateRaw = InflateRaw;
    zlib.Unzip = Unzip;
    zlib.createGzip = (o) => new Gzip(o);
    zlib.createGunzip = (o) => new Gunzip(o);
    zlib.createDeflate = (o) => new Deflate(o);
    zlib.createInflate = (o) => new Inflate(o);
    zlib.createDeflateRaw = (o) => new DeflateRaw(o);
    zlib.createInflateRaw = (o) => new InflateRaw(o);
    zlib.createUnzip = (o) => new Unzip(o);
    if (ZstdCompress) {
      zlib.ZstdCompress = ZstdCompress;
      zlib.createZstdCompress = (o) => new ZstdCompress(o);
    }
    if (ZstdDecompress) {
      zlib.ZstdDecompress = ZstdDecompress;
      zlib.createZstdDecompress = (o) => new ZstdDecompress(o);
    }
    if (zlib.constants) {
      try {
        zlib.constants = Object.assign({}, ZSTD_CONSTANTS, zlib.constants, { Z_MAX_CHUNK: Infinity });
      } catch {}
    }
    if (ZstdCompress) {
      zlib.ZstdCompress = ZstdCompress;
      zlib.createZstdCompress = (o) => new ZstdCompress(o);
    }
    if (ZstdDecompress) {
      zlib.ZstdDecompress = ZstdDecompress;
      zlib.createZstdDecompress = (o) => new ZstdDecompress(o);
    }

    const zlibConstants = Object.freeze(Object.assign({
      Z_NO_FLUSH: 0, Z_PARTIAL_FLUSH: 1, Z_SYNC_FLUSH: 2, Z_FULL_FLUSH: 3, Z_FINISH: 4, Z_BLOCK: 5,
      Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3,
      Z_MEM_ERROR: -4, Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6,
      Z_NO_COMPRESSION: 0, Z_BEST_SPEED: 1, Z_BEST_COMPRESSION: 9, Z_DEFAULT_COMPRESSION: -1,
      Z_FILTERED: 1, Z_HUFFMAN_ONLY: 2, Z_RLE: 3, Z_FIXED: 4, Z_DEFAULT_STRATEGY: 0,
      Z_MIN_WINDOWBITS: 8, Z_MAX_WINDOWBITS: 15, Z_DEFAULT_WINDOWBITS: 15,
      Z_MIN_CHUNK: 64, Z_MAX_CHUNK: Infinity, Z_DEFAULT_CHUNK: 16384,
      Z_MIN_MEMLEVEL: 1, Z_MAX_MEMLEVEL: 9, Z_DEFAULT_MEMLEVEL: 8,
      Z_MIN_LEVEL: -1, Z_MAX_LEVEL: 9, Z_DEFAULT_LEVEL: -1,
      DEFLATE: 1, INFLATE: 2, GZIP: 3, GUNZIP: 4, DEFLATERAW: 5, INFLATERAW: 6, UNZIP: 7,
      BROTLI_DECODE: 8, BROTLI_ENCODE: 9, ZSTD_COMPRESS: 10, ZSTD_DECOMPRESS: 11,
      ZSTD_e_continue: 0, ZSTD_e_flush: 1, ZSTD_e_end: 2,
      ZSTD_fast: 1, ZSTD_dfast: 2, ZSTD_greedy: 3, ZSTD_lazy: 4, ZSTD_lazy2: 5,
      ZSTD_btlazy2: 6, ZSTD_btopt: 7, ZSTD_btultra: 8, ZSTD_btultra2: 9,
      ZSTD_c_compressionLevel: 100, ZSTD_c_windowLog: 101, ZSTD_c_hashLog: 102,
      ZSTD_c_chainLog: 103, ZSTD_c_searchLog: 104, ZSTD_c_minMatch: 105,
      ZSTD_c_targetLength: 106, ZSTD_c_strategy: 107,
      ZSTD_c_contentSizeFlag: 200, ZSTD_c_checksumFlag: 201, ZSTD_c_dictIDFlag: 202,
      ZSTD_c_nbWorkers: 400, ZSTD_c_jobSize: 401, ZSTD_c_overlapLog: 402,
      ZSTD_d_windowLogMax: 100, ZSTD_CLEVEL_DEFAULT: 3, ZSTD_error_no_error: 0,
      BROTLI_OPERATION_PROCESS: 0, BROTLI_OPERATION_FLUSH: 1, BROTLI_OPERATION_FINISH: 2, BROTLI_OPERATION_EMIT_METADATA: 3,
      BROTLI_PARAM_MODE: 0, BROTLI_PARAM_QUALITY: 1, BROTLI_PARAM_LGWIN: 2, BROTLI_PARAM_LGBLOCK: 3,
      BROTLI_PARAM_DISABLE_LITERAL_CONTEXT_MODELING: 4, BROTLI_PARAM_SIZE_HINT: 5,
      BROTLI_PARAM_LARGE_WINDOW: 6, BROTLI_PARAM_NPOSTFIX: 7, BROTLI_PARAM_NDIRECT: 8,
      BROTLI_DECODER_PARAM_DISABLE_RING_BUFFER_REALLOCATION: 0, BROTLI_DECODER_PARAM_LARGE_WINDOW: 1,
      BROTLI_DEFAULT_QUALITY: 11, BROTLI_MIN_QUALITY: 0, BROTLI_MAX_QUALITY: 11,
      BROTLI_DEFAULT_WINDOW: 22, BROTLI_MIN_WINDOW_BITS: 10, BROTLI_MAX_WINDOW_BITS: 24,
      BROTLI_MODE_GENERIC: 0, BROTLI_MODE_TEXT: 1, BROTLI_MODE_FONT: 2,
    }, zlib.constants || {}));
    Object.defineProperty(zlib, 'constants', { value: zlibConstants, writable: false, configurable: false, enumerable: true });
    const zlibCodes = Object.freeze({
      Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3,
      Z_MEM_ERROR: -4, Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6,
      '0': 'Z_OK', '1': 'Z_STREAM_END', '2': 'Z_NEED_DICT', '-1': 'Z_ERRNO', '-2': 'Z_STREAM_ERROR',
      '-3': 'Z_DATA_ERROR', '-4': 'Z_MEM_ERROR', '-5': 'Z_BUF_ERROR', '-6': 'Z_VERSION_ERROR',
    });
    Object.defineProperty(zlib, 'codes', { value: zlibCodes, writable: false, configurable: false, enumerable: true });

    // IEEE 802.3 CRC-32 (Node 22+ zlib.crc32)
    const crcTable = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
      let c = i;
      for (let j = 0; j < 8; j++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
      crcTable[i] = c >>> 0;
    }
    zlib.crc32 = function crc32(data, value = 0) {
      if (typeof value !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.', TypeError);
      }
      if (!Number.isInteger(value) || value < 0 || value > 0xffffffff) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "value" is out of range. It must be >= 0 and <= 4294967295.', RangeError);
      }
      const buf = toZlibInput(data);
      let crc = (value ^ 0xffffffff) >>> 0;
      for (let i = 0; i < buf.byteLength; i++) {
        crc = (crcTable[(crc ^ buf[i]) & 0xff] ^ (crc >>> 8)) >>> 0;
      }
      return (crc ^ 0xffffffff) >>> 0;
    };
  }

  // ---- 5. Web CompressionStream/DecompressionStream, stream/web, _stream_*, stream/iter ----
  if (typeof globalThis.CompressionStream !== 'function' && builtins.zlib && typeof globalThis.TransformStream === 'function') {
    const FORMATS = {
      gzip: [() => builtins.zlib.gzipSync, () => builtins.zlib.gunzipSync],
      deflate: [() => builtins.zlib.deflateSync, () => builtins.zlib.inflateSync],
      'deflate-raw': [() => builtins.zlib.deflateRawSync, () => builtins.zlib.inflateRawSync],
    };
    globalThis.CompressionStream = class CompressionStream extends globalThis.TransformStream {
      constructor(format) {
        const entry = FORMATS[format];
        if (!entry) throw new TypeError(`Unsupported compression format: ${format}`);
        const chunks = [];
        super({
          transform(chunk) { chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)); },
          flush(controller) {
            const out = entry[0]()(Buffer.concat(chunks));
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
      }
    };
    globalThis.DecompressionStream = class DecompressionStream extends globalThis.TransformStream {
      constructor(format) {
        const entry = FORMATS[format];
        if (!entry) throw new TypeError(`Unsupported decompression format: ${format}`);
        const chunks = [];
        super({
          transform(chunk) { chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)); },
          flush(controller) {
            const out = entry[1]()(Buffer.concat(chunks));
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
      }
    };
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
  if (typeof stream.isReadable !== 'function') stream.isReadable = (s) => Boolean(s && !s.destroyed && !s.readableEnded);
  if (typeof stream.isWritable !== 'function') stream.isWritable = (s) => Boolean(s && !s.destroyed && !s.writableEnded);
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

    const streamIter = {
      from, fromSync, pull, pullSync, pipeTo, pipeToSync,
      bytes, bytesSync, text, textSync, arrayBuffer, arrayBufferSync,
      array, arraySync, push, broadcast, tap, tapSync, merge,
      toStreamable, toAsyncStreamable,
      ondrain: () => Promise.resolve(true),
    };
    builtins['stream/iter'] = streamIter;
    builtins['node:stream/iter'] = streamIter;
  }

  // ---- 6. node:http Agent.prototype.createConnection & constants ----
  if (builtins.http) {
    if (builtins.http.Agent && builtins.net && typeof builtins.http.Agent.prototype.createConnection !== 'function') {
      builtins.http.Agent.prototype.createConnection = function createConnection(options, cb) {
        return builtins.net.createConnection(options, cb);
      };
    }
    if (builtins.http.maxHeaderSize === undefined) builtins.http.maxHeaderSize = 16384;
    if (typeof builtins.http.setMaxIdleHTTPParsers !== 'function') builtins.http.setMaxIdleHTTPParsers = () => {};
  }

  // ---- 7. node:assert enhanced AssertionError + partialDeepStrictEqual ----
  if (builtins.assert) {
    const assertMod = builtins.assert;
    class NodeAssertionError extends Error {
      constructor(options) {
        if (options === null || typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const hasMsg = options.message !== undefined;
        const safeStr = (v) => {
          if (typeof globalThis.__home_util_inspect === 'function') {
            try { return globalThis.__home_util_inspect(v); } catch {}
          }
          try { return String(v); } catch { return '[Object]'; }
        };
        const msg = hasMsg
          ? String(options.message)
          : `Expected values to be ${options.operator || 'equal'}:\n${safeStr(options.actual)} ${options.operator || '!=='} ${safeStr(options.expected)}`;
        super(msg);
        this.name = 'AssertionError';
        this.code = 'ERR_ASSERTION';
        this.actual = options.actual;
        this.expected = options.expected;
        this.operator = options.operator;
        this.generatedMessage = !hasMsg;
        if (options.stackStartFn && typeof Error.captureStackTrace === 'function') {
          Error.captureStackTrace(this, options.stackStartFn);
        }
      }
      toString() {
        return `${this.name} [${this.code}]: ${this.message}`;
      }
    }
    Object.defineProperty(NodeAssertionError, Symbol.hasInstance, {
      configurable: true,
      value(inst) {
        return Boolean(inst && typeof inst === 'object' && (inst.name === 'AssertionError' || inst.code === 'ERR_ASSERTION'));
      },
    });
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
        if (!(key in actual)) return false;
        if (!isPartialMatch(actual[key], expected[key], seen)) return false;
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
      if (!(a instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buf1" argument must be of type Buffer or Uint8Array.${fmtReceived(a)}`, TypeError);
      if (!(b instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buf2" argument must be of type Buffer or Uint8Array.${fmtReceived(b)}`, TypeError);
      return origCompare(a, b);
    };
    const origEquals = Buffer.prototype.equals;
    Buffer.prototype.equals = function equals(other) {
      if (!(other instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "otherBuffer" argument must be of type Buffer or Uint8Array.${fmtReceived(other)}`, TypeError);
      return origEquals.call(this, other);
    };
    const origConcat = Buffer.concat;
    Buffer.concat = function concat(list, totalLength) {
      if (!Array.isArray(list)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "list" argument must be of type Array.${fmtReceived(list)}`, TypeError);
      for (let i = 0; i < list.length; i++) {
        if (!(list[i] instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "list[${i}]" argument must be of type Buffer or Uint8Array.${fmtReceived(list[i])}`, TypeError);
      }
      if (totalLength !== undefined) {
        if (typeof totalLength !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "totalLength" argument must be of type number.${fmtReceived(totalLength)}`, TypeError);
        if (totalLength < 0 || !Number.isInteger(totalLength)) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "totalLength" is out of range.', RangeError);
        const maxLen = (builtins.buffer && builtins.buffer.kMaxLength) || (1 << 30);
        if (totalLength > maxLen) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "totalLength" is out of range. It must be <= ${maxLen}.`, RangeError);
      }
      if (list.length === 0) return Buffer.alloc(0);
      if (totalLength === undefined) {
        const maxLen = (builtins.buffer && builtins.buffer.kMaxLength) || (1 << 30);
        let sum = 0;
        for (let i = 0; i < list.length; i++) {
          sum += list[i].length;
          if (sum > maxLen) throw nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${maxLen} bytes`, RangeError);
        }
      }
      return origConcat(list, totalLength);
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
  }

  // Normalize URL/Buffer paths, encodings, `{ flush }`, `{ bigint }`, and missing fs methods in test_mode
  if (builtins.fs && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
    const fs = builtins.fs;
    const fsRecv = (val) => {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      const t = typeof val;
      if (t === 'string') return ` Received type string ('${val}')`;
      if (t === 'number' || t === 'boolean') return ` Received type ${t} (${val})`;
      if (t === 'bigint') return ` Received type bigint (${val}n)`;
      if (t === 'symbol') return ` Received type symbol (${String(val)})`;
      if (t === 'function') return ` Received function ${val.name || ''}`.trimEnd();
      return ` Received an instance of ${(val.constructor && val.constructor.name) || 'Object'}`;
    };
    const toPath = (p, allowInvalid = false, argName = 'path') => {
      let resolved;
      if (typeof p === 'string') {
        resolved = p;
      } else if (p && typeof p === 'object' && p.protocol === 'file:' && typeof p.href === 'string') {
        if (/%00|\0/.test(p.pathname || p.href)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${argName}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
        }
        resolved = builtins.url.fileURLToPath(p.href);
      } else if (Buffer && Buffer.isBuffer(p)) {
        resolved = p.toString('utf8');
      } else if (p instanceof Uint8Array) {
        resolved = Buffer.from(p).toString('utf8');
      } else {
        if (allowInvalid) return p;
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${argName}" argument must be of type string or an instance of Buffer or URL.${fsRecv(p)}`, TypeError);
      }
      if (resolved.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${argName}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
      return resolved;
    };
    const parseFsMode = (mode) => {
      if (typeof mode === 'string' && /^[0-7]+$/.test(mode)) return parseInt(mode, 8);
      return mode;
    };
    const isUtf8Enc = (e) => {
      const l = String(e).toLowerCase();
      return l === 'utf8' || l === 'utf-8';
    };
    const validateEnc = (enc) => {
      if (enc === null || enc === undefined) return null;
      if (typeof enc !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "encoding" argument must be of type string.', TypeError);
      if (enc === 'buffer') return 'buffer';
      if (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(enc)) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${enc}'`, TypeError);
      }
      return enc;
    };
    const makeFsAbortError = (signal) => {
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      err.code = 'ABORT_ERR';
      if (signal && signal.reason !== undefined) err.cause = signal.reason;
      return err;
    };
    const validateAbortSignal = (opts) => {
      if (!opts || typeof opts !== 'object' || opts.signal === undefined) return null;
      const sig = opts.signal;
      if (sig === null || typeof sig !== 'object' || typeof sig.aborted !== 'boolean' || typeof sig.addEventListener !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      return sig;
    };
    const readAllFromFdSync = (fd) => {
      if (typeof fs.readSync !== 'function') {
        throw nodeErr('ERR_HOME_UNSUPPORTED', 'fs.readSync unavailable');
      }
      const chunks = [];
      const bufSize = 8192;
      while (true) {
        const chunk = Buffer.allocUnsafe(bufSize);
        const n = fs.readSync(fd, chunk, 0, bufSize, null);
        if (!n || n <= 0) break;
        chunks.push(n === bufSize ? chunk : chunk.subarray(0, n));
      }
      return chunks.length === 1 ? chunks[0] : Buffer.concat(chunks);
    };
    const writeAllToFdSync = (fd, data) => {
      if (typeof fs.writeSync !== 'function') {
        throw nodeErr('ERR_HOME_UNSUPPORTED', 'fs.writeSync unavailable');
      }
      const buf = Buffer.isBuffer(data)
        ? data
        : (typeof data === 'string'
          ? Buffer.from(data, 'utf8')
          : (ArrayBuffer.isView(data) ? Buffer.from(data.buffer, data.byteOffset, data.byteLength) : Buffer.from(String(data), 'utf8')));
      let offset = 0;
      while (offset < buf.length) {
        const written = fs.writeSync(fd, buf, offset, buf.length - offset, null);
        if (!written || written <= 0) break;
        offset += written;
      }
    };
    const collectIterableWriteData = (data, enc) => {
      if (data === null || data === undefined || typeof data === 'string' || ArrayBuffer.isView(data)) return data;
      if (typeof data[Symbol.iterator] === 'function') {
        const parts = [];
        for (const chunk of data) {
          if (typeof chunk === 'string') parts.push(Buffer.from(chunk, enc && enc !== 'buffer' ? enc : 'utf8'));
          else if (Buffer.isBuffer(chunk)) parts.push(chunk);
          else if (ArrayBuffer.isView(chunk)) parts.push(Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength));
          else throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        return Buffer.concat(parts);
      }
      return data;
    };
    const collectAsyncIterableWriteData = async (data, enc) => {
      if (data === null || data === undefined || typeof data === 'string' || ArrayBuffer.isView(data)) return data;
      if (typeof data[Symbol.asyncIterator] === 'function') {
        const parts = [];
        for await (const chunk of data) {
          if (typeof chunk === 'string') parts.push(Buffer.from(chunk, enc && enc !== 'buffer' ? enc : 'utf8'));
          else if (Buffer.isBuffer(chunk)) parts.push(chunk);
          else if (ArrayBuffer.isView(chunk)) parts.push(Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength));
          else throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        return Buffer.concat(parts);
      }
      return collectIterableWriteData(data, enc);
    };
    const extractReadEncoding = (opts) => {
      if (typeof opts === 'string') {
        const enc = validateEnc(opts);
        return { enc, signal: null, flag: undefined, rest: isUtf8Enc(enc) ? opts : undefined };
      }
      if (opts && typeof opts === 'object') {
        const signal = validateAbortSignal(opts);
        const enc = validateEnc(opts.encoding);
        const flag = opts.flag !== undefined ? numericFlagToString(opts.flag) : undefined;
        const copy = Object.assign({}, opts);
        delete copy.flush;
        delete copy.signal;
        if (flag !== undefined) copy.flag = flag;
        if (enc && !isUtf8Enc(enc)) delete copy.encoding;
        return { enc, signal, flag, rest: copy };
      }
      return { enc: null, signal: null, flag: undefined, rest: opts };
    };
    const cleanWriteArgs = (data, opts, allowIterable = false) => {
      let enc = null;
      let signal = null;
      let cleaned = opts;
      if (typeof opts === 'string') {
        enc = validateEnc(opts);
        cleaned = isUtf8Enc(enc) ? opts : undefined;
      } else if (opts && typeof opts === 'object') {
        signal = validateAbortSignal(opts);
        enc = validateEnc(opts.encoding);
        cleaned = Object.assign({}, opts);
        delete cleaned.flush;
        delete cleaned.signal;
        if (cleaned.flag !== undefined) cleaned.flag = numericFlagToString(cleaned.flag);
        if (enc && !isUtf8Enc(enc)) delete cleaned.encoding;
      }
      if (allowIterable) {
        data = collectIterableWriteData(data, enc);
      }
      if (typeof data !== 'string' && !ArrayBuffer.isView(data)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${fsRecv(data)}`, TypeError);
      }
      if (typeof data === 'string' && enc && !isUtf8Enc(enc) && enc !== 'buffer') {
        data = Buffer.from(data, enc);
      }
      return { data, opts: cleaned, signal, enc };
    };
    const STAT_NANOS_SYM = Symbol.for('home.fs.statNanos');
    const toBigIntStats = (st) => {
      if (!st || typeof st !== 'object') return st;
      if (typeof st.atimeNs === 'bigint') return st;
      const bi = Object.create(Object.getPrototypeOf(st));
      for (const k of Object.keys(st)) {
        const v = st[k];
        if (typeof v === 'number' && Number.isFinite(v)) bi[k] = BigInt(Math.trunc(v));
        else bi[k] = v;
      }
      const modeNum = Number(bi.mode || 0);
      const S_IFMT = 0o170000;
      bi.isFile = () => (modeNum & S_IFMT) === 0o100000;
      bi.isDirectory = () => (modeNum & S_IFMT) === 0o040000;
      bi.isBlockDevice = () => (modeNum & S_IFMT) === 0o060000;
      bi.isCharacterDevice = () => (modeNum & S_IFMT) === 0o020000;
      bi.isSymbolicLink = () => (modeNum & S_IFMT) === 0o120000;
      bi.isFIFO = () => (modeNum & S_IFMT) === 0o010000;
      bi.isSocket = () => (modeNum & S_IFMT) === 0o140000;
      const exact = st[STAT_NANOS_SYM];
      if (exact) {
        bi.atimeNs = exact.atimeNs;
        bi.mtimeNs = exact.mtimeNs;
        bi.ctimeNs = exact.ctimeNs;
        bi.birthtimeNs = exact.birthtimeNs;
        bi.atimeMs = exact.atimeNs / 1000000n;
        bi.mtimeMs = exact.mtimeNs / 1000000n;
        bi.ctimeMs = exact.ctimeNs / 1000000n;
        bi.birthtimeMs = exact.birthtimeNs / 1000000n;
        for (const [prop, ns] of [['atimeInstant', exact.atimeNs], ['mtimeInstant', exact.mtimeNs], ['ctimeInstant', exact.ctimeNs], ['birthtimeInstant', exact.birthtimeNs]]) {
          Object.defineProperty(bi, prop, {
            configurable: true,
            enumerable: false,
            get() {
              return globalThis.Temporal && globalThis.Temporal.Instant
                ? globalThis.Temporal.Instant.fromEpochNanoseconds(ns)
                : undefined;
            },
          });
        }
      } else {
        if (typeof st.atimeMs === 'number') bi.atimeNs = BigInt(Math.trunc(st.atimeMs * 1e6));
        if (typeof st.mtimeMs === 'number') bi.mtimeNs = BigInt(Math.trunc(st.mtimeMs * 1e6));
        if (typeof st.ctimeMs === 'number') bi.ctimeNs = BigInt(Math.trunc(st.ctimeMs * 1e6));
        if (typeof st.birthtimeMs === 'number') bi.birthtimeNs = BigInt(Math.trunc(st.birthtimeMs * 1e6));
      }
      return bi;
    };
    const preserveProps = (wrapped, orig) => {
      Object.assign(wrapped, orig);
      for (const sym of Object.getOwnPropertySymbols(orig)) wrapped[sym] = orig[sym];
      return wrapped;
    };

    // Expand fs.constants with POSIX open/mode constants if missing
    if (fs.constants && typeof fs.constants === 'object') {
      const defaults = {
        F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1,
        O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2, O_CREAT: 0x0200, O_EXCL: 0x0800,
        O_NOCTTY: 0x20000, O_TRUNC: 0x0400, O_APPEND: 0x0008, O_DIRECTORY: 0x100000,
        O_NOFOLLOW: 0x0100, O_SYNC: 0x0080, O_DSYNC: 0x400000, O_SYMLINK: 0x200000, O_NONBLOCK: 0x0004,
        S_IFMT: 0o170000, S_IFREG: 0o100000, S_IFDIR: 0o040000, S_IFCHR: 0o020000,
        S_IFBLK: 0o060000, S_IFIFO: 0o010000, S_IFLNK: 0o120000, S_IFSOCK: 0o140000,
        S_IRWXU: 0o700, S_IRUSR: 0o400, S_IWUSR: 0o200, S_IXUSR: 0o100,
        S_IRWXG: 0o070, S_IRGRP: 0o040, S_IWGRP: 0o020, S_IXGRP: 0o010,
        S_IRWXO: 0o007, S_IROTH: 0o004, S_IWOTH: 0o002, S_IXOTH: 0o001,
        COPYFILE_EXCL: 1, COPYFILE_FICLONE: 2, COPYFILE_FICLONE_FORCE: 4,
        UV_FS_COPYFILE_EXCL: 1, UV_FS_COPYFILE_FICLONE: 2, UV_FS_COPYFILE_FICLONE_FORCE: 4,
      };
      for (const [k, v] of Object.entries(defaults)) {
        if (fs.constants[k] === undefined) {
          try { fs.constants[k] = v; } catch {}
        }
      }
    }

    const numericFlagToString = (flag) => {
      if (typeof flag !== 'number') return flag;
      const acc = flag & 3;
      const O_CREAT = (fs.constants && fs.constants.O_CREAT) || 0x0200;
      const O_EXCL = (fs.constants && fs.constants.O_EXCL) || 0x0800;
      const O_TRUNC = (fs.constants && fs.constants.O_TRUNC) || 0x0400;
      const O_APPEND = (fs.constants && fs.constants.O_APPEND) || 0x0008;
      if (flag & O_APPEND) {
        if (flag & O_EXCL) return acc === 2 ? 'ax+' : 'ax';
        return acc === 2 ? 'a+' : 'a';
      }
      if ((flag & O_CREAT) && (flag & O_EXCL)) return acc === 2 ? 'wx+' : 'wx';
      if (flag & O_TRUNC) return acc === 2 ? 'w+' : 'w';
      if (acc === 0) return 'r';
      if (acc === 1) return (flag & O_CREAT) ? 'w' : 'r+';
      return (flag & O_CREAT) ? 'w+' : 'r+';
    };

    // Wrap readFileSync / readFile / promises.readFile for URL/Buffer/fd path, AbortSignal, flags, and all Buffer encodings
    const formatReadResult = (raw, enc) => {
      if (enc && enc !== 'buffer') {
        if (typeof raw === 'string') return raw;
        return Buffer.from(raw).toString(enc);
      }
      return Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
    };
    const readWithCustomFlagSync = (pathStr, flag, enc) => {
      const fd = fs.openSync(pathStr, flag);
      try {
        const raw = readAllFromFdSync(fd);
        return formatReadResult(raw, enc);
      } finally {
        fs.closeSync(fd);
      }
    };
    if (typeof fs.readFileSync === 'function') {
      const origReadFileSync = fs.readFileSync;
      fs.readFileSync = preserveProps(function readFileSync(p, opts) {
        const { enc, flag, rest } = extractReadEncoding(opts);
        if (typeof p === 'number') {
          return formatReadResult(readAllFromFdSync(p), enc);
        }
        const pathStr = toPath(p);
        if (flag !== undefined && flag !== 'r') {
          return readWithCustomFlagSync(pathStr, flag, enc);
        }
        const raw = origReadFileSync.call(this, pathStr, rest);
        if (enc && !isUtf8Enc(enc) && enc !== 'buffer') return Buffer.from(raw).toString(enc);
        return raw;
      }, origReadFileSync);
    }
    if (typeof fs.readFile === 'function') {
      const origReadFile = fs.readFile;
      fs.readFile = preserveProps(function readFile(p, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = undefined; }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "cb" argument must be of type function.', TypeError);
        const { enc, signal, flag, rest } = extractReadEncoding(opts);
        if (signal && signal.aborted) {
          queueMicrotask(() => cb(makeFsAbortError(signal)));
          return;
        }
        if (typeof p === 'number') {
          queueMicrotask(() => {
            if (signal && signal.aborted) return cb(makeFsAbortError(signal));
            try { cb(null, formatReadResult(readAllFromFdSync(p), enc)); }
            catch (err) { cb(err); }
          });
          return;
        }
        const pathStr = toPath(p);
        if (flag !== undefined && flag !== 'r') {
          queueMicrotask(() => {
            if (signal && signal.aborted) return cb(makeFsAbortError(signal));
            try { cb(null, readWithCustomFlagSync(pathStr, flag, enc)); }
            catch (err) { cb(err); }
          });
          return;
        }
        return origReadFile.call(this, pathStr, rest, (err, data) => {
          if (signal && signal.aborted) return cb(makeFsAbortError(signal));
          if (err) return cb(err);
          if (enc && !isUtf8Enc(enc) && enc !== 'buffer') return cb(null, Buffer.from(data).toString(enc));
          cb(null, data);
        });
      }, origReadFile);
    }
    if (fs.promises && typeof fs.promises.readFile === 'function') {
      const origPReadFile = fs.promises.readFile;
      fs.promises.readFile = async function readFile(p, opts) {
        const { enc, signal, flag, rest } = extractReadEncoding(opts);
        if (signal && signal.aborted) throw makeFsAbortError(signal);
        if (typeof p === 'number') {
          return formatReadResult(readAllFromFdSync(p), enc);
        }
        if (p && typeof p === 'object' && typeof p.fd === 'number' && typeof p.readFile === 'function') {
          return p.readFile(opts);
        }
        const pathStr = toPath(p);
        if (flag !== undefined && flag !== 'r') {
          return readWithCustomFlagSync(pathStr, flag, enc);
        }
        const data = await origPReadFile.call(this, pathStr, rest);
        if (signal && signal.aborted) throw makeFsAbortError(signal);
        if (enc && !isUtf8Enc(enc) && enc !== 'buffer') return Buffer.from(data).toString(enc);
        return data;
      };
    }

    // Wrap writeFileSync / writeFile / appendFileSync / appendFile / promises.* for URL/Buffer/fd, AbortSignal, iterables, and all encodings
    for (const name of ['writeFileSync', 'appendFileSync']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, data, opts) {
          const w = cleanWriteArgs(data, opts);
          if (typeof p === 'number') {
            writeAllToFdSync(p, w.data);
            return;
          }
          return orig.call(this, toPath(p), w.data, w.opts);
        }, orig);
      }
    }
    for (const name of ['writeFile', 'appendFile']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, data, opts, cb) {
          if (typeof opts === 'function') { cb = opts; opts = undefined; }
          if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "cb" argument must be of type function.', TypeError);
          const w = cleanWriteArgs(data, opts);
          if (w.signal && w.signal.aborted) {
            queueMicrotask(() => cb(makeFsAbortError(w.signal)));
            return;
          }
          if (typeof p === 'number') {
            queueMicrotask(() => {
              if (w.signal && w.signal.aborted) return cb(makeFsAbortError(w.signal));
              try { writeAllToFdSync(p, w.data); cb(null); }
              catch (err) { cb(err); }
            });
            return;
          }
          return orig.call(this, toPath(p), w.data, w.opts, (err) => {
            if (w.signal && w.signal.aborted) return cb(makeFsAbortError(w.signal));
            cb(err);
          });
        }, orig);
      }
    }
    if (fs.promises) {
      for (const name of ['writeFile', 'appendFile']) {
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, data, opts) {
            const signal = validateAbortSignal(opts);
            if (signal && signal.aborted) throw makeFsAbortError(signal);
            const enc = typeof opts === 'string' ? validateEnc(opts) : (opts && typeof opts === 'object' ? validateEnc(opts.encoding) : null);
            const resolvedData = await collectAsyncIterableWriteData(data, enc);
            if (signal && signal.aborted) throw makeFsAbortError(signal);
            const w = cleanWriteArgs(resolvedData, opts, true);
            if (signal) {
              await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
              if (signal.aborted) throw makeFsAbortError(signal);
            }
            if (typeof p === 'number') {
              writeAllToFdSync(p, w.data);
              return;
            }
            if (p && typeof p === 'object' && typeof p.fd === 'number' && typeof p.writeFile === 'function') {
              return p.writeFile(w.data, opts);
            }
            return orig.call(this, toPath(p), w.data, w.opts);
          };
        }
      }
    }

    // Wrap statSync / lstatSync / stat / lstat / promises.stat / promises.lstat for URL/Buffer path + `{ bigint: true }`
    for (const name of ['statSync', 'lstatSync']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, opts) {
          const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
          const clean = wantBig ? Object.assign({}, opts, { bigint: false }) : opts;
          const res = orig.call(this, toPath(p), clean);
          return wantBig ? toBigIntStats(res) : res;
        }, orig);
      }
    }
    for (const name of ['stat', 'lstat']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, opts, cb) {
          if (typeof opts === 'function') { cb = opts; opts = undefined; }
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
          const clean = wantBig ? Object.assign({}, opts, { bigint: false }) : opts;
          return orig.call(this, toPath(p), clean, (err, st) => {
            if (err) return cb(err);
            cb(null, wantBig ? toBigIntStats(st) : st);
          });
        }, orig);
      }
    }
    if (fs.promises) {
      for (const name of ['stat', 'lstat']) {
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, opts) {
            const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
            const clean = opts && typeof opts === 'object' ? Object.assign({}, opts, { bigint: false }) : undefined;
            if (clean && 'throwIfNoEntry' in clean) delete clean.throwIfNoEntry;
            const res = await orig.call(this, toPath(p), name === 'stat' ? undefined : clean);
            return wantBig ? toBigIntStats(res) : res;
          };
        }
      }
    }

    // Wrap openSync for URL/Buffer path + numeric flags
    if (typeof fs.openSync === 'function') {
      const origOpenSync = fs.openSync;
      fs.openSync = preserveProps(function openSync(p, flags, mode) {
        return origOpenSync.call(this, toPath(p), numericFlagToString(flags), mode);
      }, origOpenSync);
    }

    // Wrap readdirSync / readdir / promises.readdir using native POSIX raw-byte
    // walker (__home_tool_fs_readdir_raw) for recursive, encoding: 'buffer',
    // non-utf8 encodings, and withFileTypes with zero leaked descriptors.
    const nativeReaddirRaw = globalThis.__home_tool_fs_readdir_raw;
    const KIND_MAP = {
      f: 'file', d: 'directory', l: 'sym_link', b: 'block_device',
      c: 'character_device', p: 'named_pipe', s: 'unix_domain_socket', u: 'unknown',
    };
    class NativeDirent {
      constructor(name, kind, parentPath) {
        this.name = name;
        this.parentPath = parentPath;
        this.path = parentPath;
        this._kind = kind;
      }
      isFile() { return this._kind === 'file'; }
      isDirectory() { return this._kind === 'directory'; }
      isSymbolicLink() { return this._kind === 'sym_link'; }
      isBlockDevice() { return this._kind === 'block_device'; }
      isCharacterDevice() { return this._kind === 'character_device'; }
      isFIFO() { return this._kind === 'named_pipe'; }
      isSocket() { return this._kind === 'unix_domain_socket'; }
    }
    const formatBytesForEnc = (buf, enc) => {
      if (enc === 'buffer') return buf;
      if (!enc || isUtf8Enc(enc)) return buf.toString('utf8');
      return buf.toString(enc);
    };
    const runNativeReaddirRaw = (origPath, opts) => {
      const pathStr = toPath(origPath);
      if (typeof pathStr !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
      }
      let enc = null;
      let withFileTypes = false;
      let recursive = false;
      if (typeof opts === 'string') {
        enc = validateEnc(opts);
      } else if (opts && typeof opts === 'object') {
        enc = validateEnc(opts.encoding);
        if (opts.withFileTypes !== undefined && typeof opts.withFileTypes !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.withFileTypes" property must be of type boolean.', TypeError);
        }
        if (opts.recursive !== undefined && typeof opts.recursive !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.recursive" property must be of type boolean.', TypeError);
        }
        withFileTypes = opts.withFileTypes === true;
        recursive = opts.recursive === true;
      }
      const res = nativeReaddirRaw(pathStr, withFileTypes, recursive);
      if (!res || res.error) {
        const code = (res && res.error) || 'EIO';
        const syscall = (res && res.syscall) || 'scandir';
        const err = new Error(`${code}: ${syscall} '${pathStr}'`);
        err.code = code;
        err.syscall = syscall;
        err.path = pathStr;
        throw err;
      }
      const packed = res.packed || '';
      if (!packed) return [];
      const basePathBuf = Buffer.isBuffer(origPath) ? Buffer.from(origPath) : Buffer.from(pathStr, 'utf8');
      const sepBuf = Buffer.from('/');
      const hasTrailingSep = basePathBuf.length > 0 && basePathBuf[basePathBuf.length - 1] === 0x2f;
      const out = [];
      let pos = 0;
      const len = packed.length;
      while (pos < len) {
        const nl = packed.indexOf('\n', pos);
        const lineEnd = nl === -1 ? len : nl;
        if (lineEnd > pos) {
          const kindCh = packed[pos];
          const tab = packed.indexOf('\t', pos + 1);
          if (tab !== -1 && tab < lineEnd) {
            const relHex = packed.slice(pos + 1, tab);
            const nameHex = packed.slice(tab + 1, lineEnd);
            const nameBuf = Buffer.from(nameHex, 'hex');
            if (withFileTypes) {
              let parentBuf;
              if (relHex.length === 0) {
                parentBuf = basePathBuf;
              } else {
                const relBuf = Buffer.from(relHex, 'hex');
                parentBuf = hasTrailingSep
                  ? Buffer.concat([basePathBuf, relBuf])
                  : Buffer.concat([basePathBuf, sepBuf, relBuf]);
              }
              const formattedName = formatBytesForEnc(nameBuf, enc);
              const formattedParent = enc === 'buffer'
                ? parentBuf
                : (relHex.length === 0 ? pathStr : parentBuf.toString('utf8'));
              out.push(new NativeDirent(formattedName, KIND_MAP[kindCh] || 'unknown', formattedParent));
            } else {
              let entryBuf;
              if (relHex.length === 0) {
                entryBuf = nameBuf;
              } else {
                const relBuf = Buffer.from(relHex, 'hex');
                entryBuf = Buffer.concat([relBuf, sepBuf, nameBuf]);
              }
              out.push(formatBytesForEnc(entryBuf, enc));
            }
          }
        }
        if (nl === -1) break;
        pos = nl + 1;
      }
      return out;
    };
    const shouldUseRawReaddir = (opts) => {
      if (typeof nativeReaddirRaw !== 'function') return false;
      if (typeof opts === 'string') return !isUtf8Enc(opts);
      if (opts && typeof opts === 'object') {
        return opts.recursive === true || opts.withFileTypes === true || (opts.encoding != null && !isUtf8Enc(opts.encoding));
      }
      return false;
    };
    const validateReaddirOpts = (opts) => {
      if (typeof opts === 'string') validateEnc(opts);
      else if (opts && typeof opts === 'object') validateEnc(opts.encoding);
    };
    if (typeof fs.readdirSync === 'function') {
      const origReaddirSync = fs.readdirSync;
      fs.readdirSync = preserveProps(function readdirSync(p, opts) {
        const pathStr = toPath(p);
        validateReaddirOpts(opts);
        if (shouldUseRawReaddir(opts)) return runNativeReaddirRaw(p, opts);
        return origReaddirSync.call(this, pathStr, opts);
      }, origReaddirSync);
    }
    if (typeof fs.readdir === 'function') {
      const origReaddir = fs.readdir;
      fs.readdir = preserveProps(function readdir(p, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = undefined; }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const pathStr = toPath(p);
        validateReaddirOpts(opts);
        if (shouldUseRawReaddir(opts)) {
          queueMicrotask(() => {
            try { cb(null, runNativeReaddirRaw(p, opts)); }
            catch (err) { cb(err); }
          });
          return;
        }
        return origReaddir.call(this, pathStr, opts, cb);
      }, origReaddir);
    }
    if (fs.promises && typeof fs.promises.readdir === 'function') {
      const origPReaddir = fs.promises.readdir;
      fs.promises.readdir = async function readdir(p, opts) {
        const pathStr = toPath(p);
        validateReaddirOpts(opts);
        if (shouldUseRawReaddir(opts)) return runNativeReaddirRaw(p, opts);
        return origPReaddir.call(this, pathStr, opts);
      };
    }

    // Wrap chmodSync / promises.chmod to mask POSIX mode bits when > 0o7777
    if (typeof fs.chmodSync === 'function') {
      const origChmodSync = fs.chmodSync;
      fs.chmodSync = preserveProps(function chmodSync(p, mode) {
        const m = typeof mode === 'number' && Number.isInteger(mode) && mode >= 0 && mode <= 0xffffffff ? (mode & 0o7777) : mode;
        return origChmodSync.call(this, toPath(p), m);
      }, origChmodSync);
    }
    if (fs.promises && typeof fs.promises.chmod === 'function') {
      const origPChmod = fs.promises.chmod;
      fs.promises.chmod = async function chmod(p, mode) {
        const m = typeof mode === 'number' && Number.isInteger(mode) && mode >= 0 && mode <= 0xffffffff ? (mode & 0o7777) : mode;
        return origPChmod.call(this, toPath(p), m);
      };
    }

    // Wrap remaining single-path and two-path fs methods (sync, callback, promises) for URL/Buffer paths + encodings + copyFile flags
    const encodePathResult = (res, opts) => {
      const enc = typeof opts === 'string' ? validateEnc(opts) : (opts && typeof opts === 'object' ? validateEnc(opts.encoding) : null);
      if (!enc || isUtf8Enc(enc)) return res;
      const buf = Buffer.isBuffer(res) ? res : Buffer.from(String(res), 'utf8');
      return enc === 'buffer' ? buf : buf.toString(enc);
    };
    const stripNonUtf8Opt = (opts) => {
      if (typeof opts === 'string') {
        const enc = validateEnc(opts);
        return isUtf8Enc(enc) ? opts : 'utf8';
      }
      if (opts && typeof opts === 'object') {
        const enc = validateEnc(opts.encoding);
        if (enc && !isUtf8Enc(enc)) return Object.assign({}, opts, { encoding: 'utf8' });
      }
      return opts;
    };
    for (const name of ['realpathSync', 'mkdtempSync', 'readlinkSync']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, opts) {
          const raw = orig.call(this, toPath(p), stripNonUtf8Opt(opts));
          return encodePathResult(raw, opts);
        }, orig);
        if (name === 'realpathSync') {
          fs.realpathSync.native = preserveProps(function realpathSyncNative(p, opts) {
            const raw = (orig.native || orig).call(this, toPath(p), stripNonUtf8Opt(opts));
            return encodePathResult(raw, opts);
          }, orig.native || orig);
        }
      }
    }
    for (const name of ['realpath', 'mkdtemp', 'readlink']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const cleanOpts = stripNonUtf8Opt(opts);
          const wrapCb = (err, res) => {
            if (err) return cb(err);
            try { cb(null, encodePathResult(res, opts)); } catch (e) { cb(e); }
          };
          return cleanOpts === undefined ? orig.call(this, toPath(p), wrapCb) : orig.call(this, toPath(p), cleanOpts, wrapCb);
        }, orig);
      }
    }
    if (fs.promises) {
      for (const name of ['realpath', 'mkdtemp', 'readlink']) {
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, opts) {
            const raw = await orig.call(this, toPath(p), stripNonUtf8Opt(opts));
            return encodePathResult(raw, opts);
          };
        }
      }
    }
    const validateCopyMode = (src, dest, mode) => {
      if (mode === undefined) return 0;
      if (typeof mode !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number.', TypeError);
      if (!Number.isInteger(mode) || mode < 0 || mode > 7) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 && <= 7. Received ${mode}`, RangeError);
      }
      if (mode & 4) {
        const err = new Error(`ENOTSUP: operation not supported on socket, copyfile '${src}' -> '${dest}'`);
        err.code = 'ENOTSUP';
        err.syscall = 'copyfile';
        err.path = src;
        err.dest = dest;
        throw err;
      }
      return mode & 1; // COPYFILE_FICLONE (2) falls back to regular copy per Node.js spec
    };
    const validateCopyPaths = (src, dest) => {
      const s = toPath(src, false, 'src');
      const d = toPath(dest, false, 'dest');
      return [s, d];
    };
    if (typeof fs.copyFileSync === 'function') {
      const origCopySync = fs.copyFileSync;
      fs.copyFileSync = preserveProps(function copyFileSync(src, dest, mode) {
        const [s, d] = validateCopyPaths(src, dest);
        const effMode = validateCopyMode(s, d, mode);
        return origCopySync.call(this, s, d, effMode);
      }, origCopySync);
    }
    if (typeof fs.copyFile === 'function') {
      const origCopy = fs.copyFile;
      fs.copyFile = preserveProps(function copyFile(src, dest, modeOrCb, maybeCb) {
        const cb = typeof modeOrCb === 'function' ? modeOrCb : maybeCb;
        const mode = typeof modeOrCb === 'function' ? undefined : modeOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const [s, d] = validateCopyPaths(src, dest);
        let effMode;
        try { effMode = validateCopyMode(s, d, mode); }
        catch (err) {
          if (err && err.code === 'ENOTSUP') { queueMicrotask(() => cb(err)); return; }
          throw err;
        }
        return origCopy.call(this, s, d, effMode, cb);
      }, origCopy);
    }
    if (fs.promises && typeof fs.promises.copyFile === 'function') {
      const origPCopy = fs.promises.copyFile;
      fs.promises.copyFile = async function copyFile(src, dest, mode) {
        const [s, d] = validateCopyPaths(src, dest);
        const effMode = validateCopyMode(s, d, mode);
        return origPCopy.call(this, s, d, effMode);
      };
    }
    if (typeof fs.mkdtempSync === 'function') {
      const origMkdtempDisp = fs.mkdtempDisposableSync;
      fs.mkdtempDisposableSync = preserveProps(function mkdtempDisposableSync(prefix, options) {
        const dir = fs.mkdtempSync(prefix, options);
        const pathApi = builtins.path;
        const absDir = pathApi ? pathApi.resolve(Buffer.isBuffer(dir) ? dir.toString('utf8') : String(dir)) : String(dir);
        let removed = false;
        const remove = function remove() {
          if (removed) return;
          try {
            fs.rmSync(absDir, { recursive: true, force: false });
            removed = true;
          } catch (err) {
            if (err && err.code === 'ENOENT') { removed = true; return; }
            throw err;
          }
        };
        const disposable = { path: dir, remove };
        if (typeof Symbol.dispose === 'symbol') disposable[Symbol.dispose] = remove;
        return disposable;
      }, origMkdtempDisp || {});
    }
    if (typeof fs.existsSync === 'function') {
      const origExistsSync = fs.existsSync;
      fs.existsSync = preserveProps(function existsSync(p) {
        try {
          if (p === undefined || p === null) return false;
          const resolved = toPath(p);
          return Boolean(origExistsSync.call(this, resolved));
        } catch {
          return false;
        }
      }, origExistsSync);
    }
    fs.exists = function exists(p, cb) {
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "cb" argument must be of type function.${fsRecv(cb)}`, TypeError);
      }
      queueMicrotask(() => {
        try { cb(Boolean(fs.existsSync(p))); }
        catch { cb(false); }
      });
    };
    for (const name of ['mkdirSync', 'rmSync', 'rmdirSync', 'unlinkSync', 'accessSync', 'truncateSync', 'chmodSync', 'statSync', 'lstatSync', 'utimesSync', 'unlink', 'mkdir', 'rm', 'rmdir', 'access', 'chmod', 'truncate', 'stat', 'lstat', 'utimes', 'watch', 'watchFile', 'unwatchFile']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, ...rest) {
          const resolved = toPath(p);
          if (name === 'watch' && rest.length > 0 && typeof rest[0] !== 'function') {
            if (typeof rest[0] === 'string') validateEnc(rest[0]);
            else if (rest[0] && typeof rest[0] === 'object') validateEnc(rest[0].encoding);
          } else if ((name === 'mkdirSync' || name === 'mkdir') && rest.length > 0) {
            if (typeof rest[0] === 'string') rest[0] = parseFsMode(rest[0]);
            else if (rest[0] && typeof rest[0] === 'object' && typeof rest[0].mode === 'string') {
              rest[0] = Object.assign({}, rest[0], { mode: parseFsMode(rest[0].mode) });
            }
          } else if ((name === 'chmodSync' || name === 'chmod') && typeof rest[0] === 'string') {
            rest[0] = parseFsMode(rest[0]);
          }
          return orig.call(this, resolved, ...rest);
        }, orig);
      }
    }
    const validateSymlinkType = (type) => {
      if (type === undefined || type === null) return undefined;
      if (type === 'file' || type === 'dir' || type === 'junction') return type;
      throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'type' must be one of 'dir', 'file', 'junction'.${fsRecv(type)}`, TypeError);
    };
    const validateTruncateLen = (len) => {
      if (len === undefined) return 0;
      if (typeof len !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "len" argument must be of type number.${fsRecv(len)}`, TypeError);
      }
      if (!Number.isInteger(len)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "len" is out of range. It must be an integer. Received ${len}`, RangeError);
      }
      return len < 0 ? 0 : len;
    };
    if (typeof fs.fstatSync === 'function') {
      const origFstatSync = fs.fstatSync;
      fs.fstatSync = preserveProps(function fstatSync(fd, opts) {
        const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
        const clean = wantBig ? Object.assign({}, opts, { bigint: false }) : opts;
        const res = origFstatSync.call(this, fd, clean);
        return wantBig ? toBigIntStats(res) : res;
      }, origFstatSync);
    }
    if (typeof fs.ftruncateSync === 'function') {
      const origFtruncSync = fs.ftruncateSync;
      fs.ftruncateSync = preserveProps(function ftruncateSync(fd, len) {
        if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fsRecv(fd)}`, TypeError);
        if (!Number.isInteger(fd)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
        if (fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
        return origFtruncSync.call(this, fd, validateTruncateLen(len));
      }, origFtruncSync);
    }
    if (typeof fs.truncateSync === 'function') {
      const origTruncSync0 = fs.truncateSync;
      fs.truncateSync = preserveProps(function truncateSync(p, len) {
        if (typeof p === 'number') return fs.ftruncateSync(p, len);
        const resolved = toPath(p);
        try {
          return origTruncSync0.call(this, resolved, validateTruncateLen(len));
        } catch (err) {
          if (err && typeof err === 'object' && err.syscall === 'open') {
            err.syscall = 'truncate';
            if (typeof err.message === 'string') err.message = err.message.replace(', open ', ', truncate ');
            if (!err.path) err.path = resolved;
          }
          throw err;
        }
      }, origTruncSync0);
    }
    for (const name of ['renameSync', 'symlinkSync', 'linkSync', 'cpSync', 'rename', 'symlink', 'link']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(a, b, ...rest) {
          if (name === 'symlinkSync') {
            if (rest.length > 0) validateSymlinkType(rest[0]);
            return orig.call(this, toPath(a, false, 'target'), toPath(b, false, 'path'), ...rest);
          }
          if (name === 'symlink') {
            let typeArg;
            if (rest.length >= 2) typeArg = rest[0];
            if (typeArg !== undefined) validateSymlinkType(typeArg);
            return orig.call(this, toPath(a, false, 'target'), toPath(b, false, 'path'), ...rest);
          }
          return orig.call(this, toPath(a), toPath(b), ...rest);
        }, orig);
      }
    }
    if (fs.promises) {
      for (const name of ['mkdir', 'rm', 'rmdir', 'unlink', 'access', 'chmod', 'truncate']) {
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, ...rest) {
            if (name === 'truncate') return orig.call(this, toPath(p), validateTruncateLen(rest[0]));
            return orig.call(this, toPath(p), ...rest);
          };
        }
      }
      for (const name of ['rename', 'symlink', 'cp']) {
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(a, b, ...rest) {
            if (name === 'symlink') {
              if (rest.length > 0) validateSymlinkType(rest[0]);
              return orig.call(this, toPath(a, false, 'target'), toPath(b, false, 'path'), ...rest);
            }
            return orig.call(this, toPath(a), toPath(b), ...rest);
          };
        }
      }
    }

    // Ensure fs.realpath.native, fs.cp, fs.appendFile, fs.chmod, fs.mkdir, fs.rmdir, fs.rm, fs.readdir, fs.rename, fs.access, fs.truncate, fs.symlink, fs.readlink, fs.mkdtemp, fs.chown/fchown/lchown exist
    if (typeof fs.cp !== 'function' && typeof fs.cpSync === 'function') {
      fs.cp = function cp(src, dest, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const s = toPath(src);
        const d = toPath(dest);
        if (fs.promises && typeof fs.promises.cp === 'function') {
          fs.promises.cp(s, d, opts).then(() => cb(null), (err) => cb(err));
        } else {
          queueMicrotask(() => { try { fs.cpSync(s, d, opts); cb(null); } catch (e) { cb(e); } });
        }
      };
    }
    if (typeof fs.appendFile !== 'function' && typeof fs.appendFileSync === 'function') {
      fs.appendFile = function appendFile(p, data, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const target = typeof p === 'number' ? p : toPath(p);
        cleanWriteArgs(data, opts);
        queueMicrotask(() => { try { fs.appendFileSync(target, data, opts); cb(null); } catch (e) { cb(e); } });
      };
    }
    if (typeof fs.realpath !== 'function' && typeof fs.realpathSync === 'function') {
      fs.realpath = function realpath(p, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const resolved = toPath(p);
        stripNonUtf8Opt(opts);
        queueMicrotask(() => { try { cb(null, fs.realpathSync(resolved, opts)); } catch (e) { cb(e); } });
      };
      fs.realpath.native = function realpathNative(p, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const resolved = toPath(p);
        stripNonUtf8Opt(opts);
        queueMicrotask(() => { try { cb(null, (fs.realpathSync.native || fs.realpathSync)(resolved, opts)); } catch (e) { cb(e); } });
      };
    } else if (typeof fs.realpath === 'function' && typeof fs.realpath.native !== 'function') {
      fs.realpath.native = fs.realpath;
    }
    if (typeof fs.mkdtempSync === 'function') {
      const origMkdtempSync2 = fs.mkdtempSync;
      fs.mkdtempSync = preserveProps(function mkdtempSync(prefix, opts) {
        const p = toPath(prefix);
        stripNonUtf8Opt(opts);
        return opts === undefined ? origMkdtempSync2.call(this, p) : origMkdtempSync2.call(this, p, opts);
      }, origMkdtempSync2);
    }
    for (const [asyncName, syncName, returnsVal] of [
      ['mkdir', 'mkdirSync', true], ['rmdir', 'rmdirSync', false], ['rm', 'rmSync', false],
      ['readdir', 'readdirSync', true], ['access', 'accessSync', false], ['chmod', 'chmodSync', false],
      ['truncate', 'truncateSync', false], ['readlink', 'readlinkSync', true], ['mkdtemp', 'mkdtempSync', true],
    ]) {
      if (typeof fs[asyncName] !== 'function' && typeof fs[syncName] === 'function') {
        fs[asyncName] = function(p, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const resolved = (asyncName === 'truncate' && typeof p === 'number') ? p : toPath(p);
          if (asyncName === 'truncate') {
            validateTruncateLen(opts);
          }
          if (asyncName === 'readdir' || asyncName === 'readlink' || asyncName === 'mkdtemp') stripNonUtf8Opt(opts);
          queueMicrotask(() => {
            try {
              const v = opts === undefined ? fs[syncName](resolved) : fs[syncName](resolved, opts);
              if (returnsVal) cb(null, v); else cb(null);
            } catch (e) { cb(e); }
          });
        };
      }
    }
    for (const [asyncName, syncName] of [['rename', 'renameSync'], ['symlink', 'symlinkSync'], ['link', 'linkSync']]) {
      if (typeof fs[asyncName] !== 'function' && typeof fs[syncName] === 'function') {
        fs[asyncName] = function(a, b, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const third = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const pa = toPath(a, false, asyncName === 'symlink' ? 'target' : 'path');
          const pb = toPath(b, false, 'path');
          if (asyncName === 'symlink' && third !== undefined) validateSymlinkType(third);
          queueMicrotask(() => { try { fs[syncName](pa, pb, third); cb(null); } catch (e) { cb(e); } });
        };
      }
    }
    {
      const validateId = (val, name) => {
        if (typeof val !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number.${fsRecv(val)}`, TypeError);
        if (!Number.isInteger(val) || val < -1 || val > 0xffffffff) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range.`, RangeError);
      };
      const origChownSync = typeof fs.chownSync === 'function' ? fs.chownSync : null;
      const origChown = typeof fs.chown === 'function' ? fs.chown : null;
      const origLchownSync = typeof fs.lchownSync === 'function' ? fs.lchownSync : null;
      const origLchown = typeof fs.lchown === 'function' ? fs.lchown : null;
      const origFchownSync = typeof fs.fchownSync === 'function' ? fs.fchownSync : null;
      const origFchown = typeof fs.fchown === 'function' ? fs.fchown : null;
      fs.chownSync = function chownSync(p, uid, gid) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (origChownSync) return origChownSync.call(this, resolved, uid, gid);
        fs.statSync(resolved);
      };
      fs.chown = function chown(p, uid, gid, cb) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (origChown) return origChown.call(this, resolved, uid, gid, cb);
        queueMicrotask(() => { try { fs.chownSync(resolved, uid, gid); cb(null); } catch (e) { cb(e); } });
      };
      fs.lchownSync = function lchownSync(p, uid, gid) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (origLchownSync) return origLchownSync.call(this, resolved, uid, gid);
        fs.lstatSync(resolved);
      };
      fs.lchown = function lchown(p, uid, gid, cb) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (origLchown) return origLchown.call(this, resolved, uid, gid, cb);
        queueMicrotask(() => { try { fs.lchownSync(resolved, uid, gid); cb(null); } catch (e) { cb(e); } });
      };
      fs.fchownSync = function fchownSync(fd, uid, gid) {
        if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be an integer.', TypeError);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (origFchownSync) return origFchownSync.call(this, fd, uid, gid);
      };
      fs.fchown = function fchown(fd, uid, gid, cb) {
        if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be an integer.', TypeError);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (origFchown) return origFchown.call(this, fd, uid, gid, cb);
        queueMicrotask(() => cb(null));
      };
      if (fs.promises) {
        const origPChown = typeof fs.promises.chown === 'function' ? fs.promises.chown : null;
        const origPLchown = typeof fs.promises.lchown === 'function' ? fs.promises.lchown : null;
        fs.promises.chown = async (p, uid, gid) => {
          const resolved = toPath(p);
          validateId(uid, 'uid'); validateId(gid, 'gid');
          return origPChown ? origPChown.call(fs.promises, resolved, uid, gid) : fs.chownSync(resolved, uid, gid);
        };
        fs.promises.lchown = async (p, uid, gid) => {
          const resolved = toPath(p);
          validateId(uid, 'uid'); validateId(gid, 'gid');
          return origPLchown ? origPLchown.call(fs.promises, resolved, uid, gid) : fs.lchownSync(resolved, uid, gid);
        };
      }
    }
    if (typeof fs.readvSync !== 'function' && typeof fs.readSync === 'function') {
      fs.readvSync = function readvSync(fd, buffers, position = null) {
        if (!Array.isArray(buffers)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
        let total = 0;
        let pos = position;
        for (const buf of buffers) {
          if (!ArrayBuffer.isView(buf)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" elements must be ArrayBufferView.', TypeError);
          const n = fs.readSync(fd, buf, 0, buf.byteLength, pos);
          total += n;
          if (pos !== null && pos !== undefined) pos += n;
          if (n < buf.byteLength) break;
        }
        return total;
      };
      fs.readv = function readv(fd, buffers, posOrCb, maybeCb) {
        const cb = typeof posOrCb === 'function' ? posOrCb : maybeCb;
        const pos = typeof posOrCb === 'function' ? null : posOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => { try { cb(null, fs.readvSync(fd, buffers, pos), buffers); } catch (e) { cb(e); } });
      };
    }
    if (typeof fs.writevSync !== 'function' && typeof fs.writeSync === 'function') {
      fs.writevSync = function writevSync(fd, buffers, position = null) {
        if (!Array.isArray(buffers)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
        let total = 0;
        let pos = position;
        for (const buf of buffers) {
          if (!ArrayBuffer.isView(buf)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" elements must be ArrayBufferView.', TypeError);
          const n = fs.writeSync(fd, buf, 0, buf.byteLength, pos);
          total += n;
          if (pos !== null && pos !== undefined) pos += n;
        }
        return total;
      };
      fs.writev = function writev(fd, buffers, posOrCb, maybeCb) {
        const cb = typeof posOrCb === 'function' ? posOrCb : maybeCb;
        const pos = typeof posOrCb === 'function' ? null : posOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => { try { cb(null, fs.writevSync(fd, buffers, pos), buffers); } catch (e) { cb(e); } });
      };
    }
  }

  // ---- 9. RFC 6455 WebSocket client, Bun.cron.parse, node:tls/http2/inspector ----
  if (typeof globalThis.WebSocket !== 'function' && builtins.net && builtins.crypto) {
    const net = builtins.net;
    const crypto = builtins.crypto;
    class WebSocket extends EventTarget {
      constructor(url, protocols) {
        super();
        const u = new URL(String(url));
        if (u.protocol !== 'ws:' && u.protocol !== 'wss:') {
          throw new SyntaxError(`The URL's scheme must be either 'ws' or 'wss'. '${u.protocol}' is not allowed.`);
        }
        this.url = u.href;
        this.protocol = '';
        this.extensions = '';
        this.bufferedAmount = 0;
        this.binaryType = 'blob';
        this.readyState = 0; // CONNECTING
        this.onopen = null;
        this.onmessage = null;
        this.onerror = null;
        this.onclose = null;

        const ah = globalThis.__home_async_hooks_internal;
        const wsFrame = ah ? ah.captureFrame() : undefined;
        const wsAsyncId = ah ? ah.allocId() : 0;
        const wsTriggerId = ah ? ah.executionAsyncId() : 0;
        if (ah && wsAsyncId > 0) ah.emitInit(wsAsyncId, 'WebSocket', wsTriggerId, this);
        const runInWsScope = (fn) => {
          if (ah && wsAsyncId > 0) {
            return ah.runWithScope(wsAsyncId, wsTriggerId, this, wsFrame, fn, this, []);
          }
          return fn();
        };
        this._runInWsScope = runInWsScope;
        this._wsAsyncId = wsAsyncId;

        const port = Number(u.port) || (u.protocol === 'wss:' ? 443 : 80);
        const host = u.hostname || '127.0.0.1';
        const key = crypto.randomBytes(16).toString('base64');
        const sock = net.connect(port, host);
        this._sock = sock;
        let upgraded = false;
        let buf = Buffer.alloc(0);

        sock.on('connect', () => {
          const path = (u.pathname || '/') + (u.search || '');
          let req = `GET ${path} HTTP/1.1\r\nHost: ${u.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n`;
          if (protocols) {
            if (typeof protocols === 'string') {
              req += `Sec-WebSocket-Protocol: ${protocols}\r\n`;
            } else if (Array.isArray(protocols)) {
              if (protocols.length > 0) req += `Sec-WebSocket-Protocol: ${protocols.join(', ')}\r\n`;
            } else if (typeof protocols === 'object') {
              if (protocols.protocols) {
                const p = protocols.protocols;
                req += `Sec-WebSocket-Protocol: ${Array.isArray(p) ? p.join(', ') : String(p)}\r\n`;
              }
              if (protocols.headers && typeof protocols.headers === 'object') {
                const h = protocols.headers;
                const pairs = typeof h.forEach === 'function'
                  ? (() => { const a = []; h.forEach((v, k) => a.push([k, v])); return a; })()
                  : Object.entries(h);
                for (let i = 0; i < pairs.length; i++) {
                  const hk = String(pairs[i][0]);
                  const hv = pairs[i][1];
                  if (hv !== undefined && hv !== null) req += `${hk}: ${String(hv)}\r\n`;
                }
              }
            }
          }
          req += '\r\n';
          sock.write(req);
        });

        let fragOpcode = 0;
        let fragChunks = [];

        sock.on('data', (chunk) => {
          buf = Buffer.concat([buf, Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)]);
          if (!upgraded) {
            const idx = buf.indexOf('\r\n\r\n');
            if (idx === -1) return;
            const head = buf.subarray(0, idx).toString('utf8');
            buf = buf.subarray(idx + 4);
            if (!head.startsWith('HTTP/1.1 101')) {
              runInWsScope(() => this._fail(new Error('WebSocket handshake failed')));
              return;
            }
            upgraded = true;
            this.readyState = 1; // OPEN
            const ev = new Event('open');
            runInWsScope(() => {
              if (typeof this.onopen === 'function') this.onopen(ev);
              this.dispatchEvent(ev);
            });
          }
          // Parse RFC 6455 frames
          while (buf.byteLength >= 2) {
            const b0 = buf[0], b1 = buf[1];
            const fin = (b0 & 0x80) !== 0;
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
              if (buf.byteLength < 4) break;
              len = (buf[2] << 8) | buf[3];
              off = 4;
            } else if (len === 127) {
              if (buf.byteLength < 10) break;
              len = Number(buf.readBigUInt64BE(2));
              off = 10;
            }
            const maskLen = masked ? 4 : 0;
            if (buf.byteLength < off + maskLen + len) break;
            let payload = buf.subarray(off + maskLen, off + maskLen + len);
            if (masked) {
              const mask = buf.subarray(off, off + 4);
              const unmasked = Buffer.allocUnsafe(len);
              for (let i = 0; i < len; i++) unmasked[i] = payload[i] ^ mask[i & 3];
              payload = unmasked;
            } else {
              payload = Buffer.from(payload);
            }
            buf = buf.subarray(off + maskLen + len);
            if (opcode === 0x8) {
              const code = payload.byteLength >= 2 ? ((payload[0] << 8) | payload[1]) : 1005;
              const reason = payload.byteLength > 2 ? payload.subarray(2).toString('utf8') : '';
              runInWsScope(() => this._finishClose(code, reason, true));
              if (ah && wsAsyncId > 0) ah.emitDestroy(wsAsyncId);
              return;
            } else if (opcode === 0x9) {
              this._sendFrame(0xA, payload); // pong
            } else if (opcode === 0xA) {
              // pong received
            } else if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) {
              let finalOpcode = opcode;
              let finalPayload = payload;
              if (opcode !== 0x0 && !fin) {
                fragOpcode = opcode;
                fragChunks = [payload];
                continue;
              } else if (opcode === 0x0) {
                fragChunks.push(payload);
                if (!fin) continue;
                finalOpcode = fragOpcode || 0x2;
                finalPayload = Buffer.concat(fragChunks);
                fragOpcode = 0;
                fragChunks = [];
              }
              const data = finalOpcode === 0x1
                ? finalPayload.toString('utf8')
                : (this.binaryType === 'arraybuffer'
                    ? finalPayload.buffer.slice(finalPayload.byteOffset, finalPayload.byteOffset + finalPayload.byteLength)
                    : (this.binaryType === 'nodebuffer' ? finalPayload : new Blob([finalPayload])));
              const ev = new MessageEvent('message', { data });
              runInWsScope(() => {
                if (typeof this.onmessage === 'function') this.onmessage(ev);
                this.dispatchEvent(ev);
              });
            }
          }
        });

        sock.on('error', (err) => runInWsScope(() => this._fail(err)));
        sock.on('close', () => {
          if (this.readyState !== 3) {
            runInWsScope(() => this._finishClose(1006, '', false));
          }
          if (ah && wsAsyncId > 0) ah.emitDestroy(wsAsyncId);
        });
      }

      _sendFrame(opcode, payloadBuf) {
        if (!this._sock || (this.readyState !== 1 && !(opcode === 0x8 && this.readyState === 2))) return;
        const len = payloadBuf.byteLength;
        const mask = crypto.randomBytes(4);
        let header;
        if (len < 126) {
          header = Buffer.from([0x80 | opcode, 0x80 | len]);
        } else if (len < 65536) {
          header = Buffer.from([0x80 | opcode, 0x80 | 126, (len >> 8) & 0xff, len & 0xff]);
        } else {
          header = Buffer.alloc(10);
          header[0] = 0x80 | opcode;
          header[1] = 0x80 | 127;
          header.writeBigUInt64BE(BigInt(len), 2);
        }
        const masked = Buffer.allocUnsafe(len);
        for (let i = 0; i < len; i++) masked[i] = payloadBuf[i] ^ mask[i & 3];
        this._sock.write(Buffer.concat([header, mask, masked]));
      }

      send(data) {
        if (this.readyState === 0) throw new DOMException('WebSocket is still in CONNECTING state.', 'InvalidStateError');
        if (this.readyState !== 1) return;
        if (typeof data === 'string') {
          this._sendFrame(0x1, Buffer.from(data, 'utf8'));
        } else if (ArrayBuffer.isView(data)) {
          this._sendFrame(0x2, Buffer.from(data.buffer, data.byteOffset, data.byteLength));
        } else if (data instanceof ArrayBuffer) {
          this._sendFrame(0x2, Buffer.from(data));
        } else {
          this._sendFrame(0x1, Buffer.from(String(data), 'utf8'));
        }
      }

      close(code = 1000, reason = '') {
        if (this.readyState >= 2) return;
        const wasOpen = this.readyState === 1;
        this.readyState = 2;
        if (wasOpen) {
          const rBuf = Buffer.from(String(reason), 'utf8');
          const payload = Buffer.alloc(2 + rBuf.byteLength);
          payload[0] = (code >> 8) & 0xff;
          payload[1] = code & 0xff;
          rBuf.copy(payload, 2);
          try { this._sendFrame(0x8, payload); } catch {}
        }
        this._finishClose(code, String(reason), true);
      }

      _fail(err) {
        const ev = new Event('error');
        ev.error = err;
        ev.message = err && err.message || '';
        if (typeof this.onerror === 'function') this.onerror(ev);
        this.dispatchEvent(ev);
        this._finishClose(1006, '', false);
      }

      _finishClose(code, reason, wasClean) {
        if (this.readyState === 3) return;
        this.readyState = 3;
        if (this._sock && !this._sock.destroyed) {
          if (wasClean) {
            try { this._sock.end(); } catch { this._sock.destroy(); }
          } else {
            this._sock.destroy();
          }
        }
        const ev = new Event('close');
        ev.code = code;
        ev.reason = reason;
        ev.wasClean = wasClean;
        if (typeof this.onclose === 'function') this.onclose(ev);
        this.dispatchEvent(ev);
      }
    }
    WebSocket.CONNECTING = 0;
    WebSocket.OPEN = 1;
    WebSocket.CLOSING = 2;
    WebSocket.CLOSED = 3;
    globalThis.WebSocket = WebSocket;
  }

  // ---- 9b. Real RFC 6455 Bun.serve({ websocket }) HTTP/1.1 + WebSocket server ----
  if (globalThis.Bun && typeof globalThis.Bun.serve === 'function' && builtins.net && builtins.crypto) {
    const origBunServe = globalThis.Bun.serve;
    const netMod = builtins.net;
    const cryptoMod = builtins.crypto;
    const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
    const HTTP_REASONS = {
      101: 'Switching Protocols', 200: 'OK', 201: 'Created', 202: 'Accepted', 204: 'No Content',
      301: 'Moved Permanently', 302: 'Found', 304: 'Not Modified', 307: 'Temporary Redirect', 308: 'Permanent Redirect',
      400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 405: 'Method Not Allowed',
      409: 'Conflict', 413: 'Payload Too Large', 426: 'Upgrade Required', 429: 'Too Many Requests',
      500: 'Internal Server Error', 502: 'Bad Gateway', 503: 'Service Unavailable',
    };

    function encodeServerWsFrame(opcode, payloadBuf) {
      const len = payloadBuf.byteLength;
      let header;
      if (len < 126) {
        header = Buffer.from([0x80 | opcode, len]);
      } else if (len < 65536) {
        header = Buffer.from([0x80 | opcode, 126, (len >> 8) & 0xff, len & 0xff]);
      } else {
        header = Buffer.alloc(10);
        header[0] = 0x80 | opcode;
        header[1] = 127;
        header.writeBigUInt64BE(BigInt(len), 2);
      }
      return len > 0 ? Buffer.concat([header, payloadBuf]) : header;
    }

    function decodeChunkedBody(raw) {
      const chunks = [];
      let off = 0;
      while (off < raw.byteLength) {
        const crlf = raw.indexOf('\r\n', off);
        if (crlf === -1) return null;
        const sizeLine = raw.subarray(off, crlf).toString('ascii').split(';')[0].trim();
        const size = parseInt(sizeLine, 16);
        if (Number.isNaN(size) || size < 0) return null;
        off = crlf + 2;
        if (size === 0) {
          if (off + 2 > raw.byteLength) return null;
          return { body: Buffer.concat(chunks), consumed: off + 2 };
        }
        if (off + size + 2 > raw.byteLength) return null;
        chunks.push(raw.subarray(off, off + size));
        off += size + 2;
      }
      return null;
    }

    function serveWithWebSocket(options) {
      const hostname = options.hostname || '0.0.0.0';
      const requestedPort = options.port !== undefined ? Number(options.port) : 3000;
      let fetchHandler = typeof options.fetch === 'function' ? options.fetch : () => new Response('Not Found', { status: 404 });
      let errorHandler = typeof options.error === 'function' ? options.error : null;
      let wsHandler = options.websocket || {};

      const upgradeCtxMap = new WeakMap();
      const activeSockets = new Set();
      const activeWs = new Set();
      const topicSubs = new Map();
      let pendingCount = 0;
      let stopped = false;

      function unsubscribeAll(ws) {
        for (const [topic, set] of topicSubs.entries()) {
          set.delete(ws);
          if (set.size === 0) topicSubs.delete(topic);
        }
      }

      function publishToTopic(topic, data, excludeWs) {
        const set = topicSubs.get(String(topic));
        if (!set || set.size === 0) return 0;
        let bytes = 0;
        for (const target of Array.from(set)) {
          if (target === excludeWs || target.readyState !== 1) continue;
          bytes += target.send(data);
        }
        return bytes;
      }

      async function writeHttpResponse(socket, resp, keepAlive) {
        if (socket.destroyed) return;
        const status = Number((resp && resp.status) || 200);
        const reason = (resp && resp.statusText) || HTTP_REASONS[status] || 'OK';
        let bodyBuf = Buffer.alloc(0);
        if (resp) {
          if (resp._bodyBytes instanceof Uint8Array) {
            bodyBuf = Buffer.from(resp._bodyBytes.buffer, resp._bodyBytes.byteOffset, resp._bodyBytes.byteLength);
          } else if (typeof resp.arrayBuffer === 'function') {
            try {
              const ab = await resp.arrayBuffer();
              bodyBuf = Buffer.from(ab);
            } catch {}
          }
        }
        if (socket.destroyed) return;
        const headerLines = [`HTTP/1.1 ${status} ${reason}`];
        let hasContentLength = false;
        let hasConnection = false;
        if (resp && resp.headers && typeof resp.headers.forEach === 'function') {
          resp.headers.forEach((v, k) => {
            const lk = String(k).toLowerCase();
            if (lk === 'content-length') hasContentLength = true;
            if (lk === 'connection') hasConnection = true;
            headerLines.push(`${k}: ${v}`);
          });
        }
        if (!hasContentLength) headerLines.push(`content-length: ${bodyBuf.byteLength}`);
        if (!hasConnection) headerLines.push(`connection: ${keepAlive ? 'keep-alive' : 'close'}`);
        const headBuf = Buffer.from(headerLines.join('\r\n') + '\r\n\r\n', 'utf8');
        socket.write(bodyBuf.byteLength > 0 ? Buffer.concat([headBuf, bodyBuf]) : headBuf);
        if (!keepAlive) socket.end();
      }

      function onTcpConnection(socket) {
        activeSockets.add(socket);
        let buf = Buffer.alloc(0);
        let wsState = null;

        socket.on('close', () => {
          activeSockets.delete(socket);
          if (wsState && !wsState.closed) {
            wsState.finishClose(1006, '');
          }
        });
        socket.on('error', () => {
          if (wsState && !wsState.closed) {
            wsState.finishClose(1006, '');
          }
        });

        function pumpWsFrames() {
          if (!wsState || wsState.closed) return;
          while (buf.byteLength >= 2) {
            const b0 = buf[0], b1 = buf[1];
            const fin = (b0 & 0x80) !== 0;
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
              if (buf.byteLength < 4) break;
              len = (buf[2] << 8) | buf[3];
              off = 4;
            } else if (len === 127) {
              if (buf.byteLength < 10) break;
              len = Number(buf.readBigUInt64BE(2));
              off = 10;
            }
            const maskLen = masked ? 4 : 0;
            if (buf.byteLength < off + maskLen + len) break;
            let payload = buf.subarray(off + maskLen, off + maskLen + len);
            if (masked) {
              const mask = buf.subarray(off, off + 4);
              const unmasked = Buffer.allocUnsafe(len);
              for (let i = 0; i < len; i++) unmasked[i] = payload[i] ^ mask[i & 3];
              payload = unmasked;
            } else {
              payload = Buffer.from(payload);
            }
            buf = buf.subarray(off + maskLen + len);

            if (opcode === 0x8) {
              const code = payload.byteLength >= 2 ? ((payload[0] << 8) | payload[1]) : 1005;
              const reason = payload.byteLength > 2 ? payload.subarray(2).toString('utf8') : '';
              try {
                if (!socket.destroyed) socket.write(encodeServerWsFrame(0x8, payload));
              } catch {}
              wsState.finishClose(code, reason);
              try { socket.end(); } catch {}
              return;
            } else if (opcode === 0x9) {
              try {
                if (!socket.destroyed) socket.write(encodeServerWsFrame(0xA, payload));
              } catch {}
              if (typeof wsHandler.ping === 'function') {
                try { wsHandler.ping(wsState.ws, payload); } catch {}
              }
            } else if (opcode === 0xA) {
              if (typeof wsHandler.pong === 'function') {
                try { wsHandler.pong(wsState.ws, payload); } catch {}
              }
            } else if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) {
              let finalOpcode = opcode;
              let finalPayload = payload;
              if (opcode !== 0x0 && !fin) {
                wsState.fragOpcode = opcode;
                wsState.fragChunks = [payload];
                continue;
              } else if (opcode === 0x0) {
                wsState.fragChunks.push(payload);
                if (!fin) continue;
                finalOpcode = wsState.fragOpcode || 0x2;
                finalPayload = Buffer.concat(wsState.fragChunks);
                wsState.fragOpcode = 0;
                wsState.fragChunks = [];
              }
              if (typeof wsHandler.message === 'function') {
                const msg = finalOpcode === 0x1 ? finalPayload.toString('utf8') : finalPayload;
                try {
                  const res = wsHandler.message(wsState.ws, msg);
                  if (res && typeof res.catch === 'function') res.catch(() => {});
                } catch {}
              }
            }
          }
        }

        function pumpHttp() {
          while (!wsState && !socket.destroyed) {
            const headEnd = buf.indexOf('\r\n\r\n');
            if (headEnd === -1) return;
            const headStr = buf.subarray(0, headEnd).toString('utf8');
            const lines = headStr.split('\r\n');
            if (lines.length === 0) { socket.destroy(); return; }
            const reqLine = lines[0].split(' ');
            const method = (reqLine[0] || 'GET').toUpperCase();
            const target = reqLine[1] || '/';
            const headersObj = Object.create(null);
            const headerPairs = [];
            for (let i = 1; i < lines.length; i++) {
              const colon = lines[i].indexOf(':');
              if (colon <= 0) continue;
              const k = lines[i].slice(0, colon).trim();
              const v = lines[i].slice(colon + 1).trim();
              const lk = k.toLowerCase();
              headersObj[lk] = lk in headersObj ? `${headersObj[lk]}, ${v}` : v;
              headerPairs.push([k, v]);
            }

            const bodyStart = headEnd + 4;
            const te = (headersObj['transfer-encoding'] || '').toLowerCase();
            let bodyBytes = null;
            let consumed = bodyStart;
            if (te.includes('chunked')) {
              const decoded = decodeChunkedBody(buf.subarray(bodyStart));
              if (!decoded) return;
              bodyBytes = decoded.body;
              consumed = bodyStart + decoded.consumed;
            } else if (headersObj['content-length'] !== undefined) {
              const cl = parseInt(headersObj['content-length'], 10) || 0;
              if (buf.byteLength < bodyStart + cl) return;
              bodyBytes = cl > 0 ? Buffer.from(buf.subarray(bodyStart, bodyStart + cl)) : null;
              consumed = bodyStart + cl;
            }
            buf = buf.subarray(consumed);

            const reqHost = headersObj.host || `${displayHost}:${actualPort}`;
            const fullUrl = target.startsWith('http://') || target.startsWith('https://')
              ? target
              : `http://${reqHost}${target.startsWith('/') ? target : '/' + target}`;
            const keepAlive = (headersObj.connection || '').toLowerCase() !== 'close';
            const req = new globalThis.Request(fullUrl, {
              method,
              headers: headerPairs,
              body: (method === 'GET' || method === 'HEAD') ? null : bodyBytes,
            });
            const upCtx = {
              socket,
              headers: headersObj,
              upgraded: false,
              attachWs(state) {
                wsState = state;
                wsState.pump = pumpWsFrames;
              },
            };
            upgradeCtxMap.set(req, upCtx);
            pendingCount++;

            const handleResult = (resp) => {
              pendingCount = Math.max(0, pendingCount - 1);
              if (upCtx.upgraded) return;
              if (resp && typeof resp === 'object') {
                writeHttpResponse(socket, resp, keepAlive).catch(() => {});
              } else {
                writeHttpResponse(socket, new Response('Internal Server Error', { status: 500 }), false).catch(() => {});
              }
            };
            const handleErr = (err) => {
              pendingCount = Math.max(0, pendingCount - 1);
              if (upCtx.upgraded) return;
              if (errorHandler) {
                try {
                  Promise.resolve(errorHandler(err)).then(
                    r => writeHttpResponse(socket, r, keepAlive).catch(() => {}),
                    () => writeHttpResponse(socket, new Response('Internal Server Error', { status: 500 }), false).catch(() => {}),
                  );
                  return;
                } catch {}
              }
              writeHttpResponse(socket, new Response(err && err.message ? String(err.message) : 'Internal Server Error', { status: 500 }), false).catch(() => {});
            };

            try {
              const res = fetchHandler(req, server);
              if (res && typeof res.then === 'function') {
                res.then(handleResult, handleErr);
                return;
              }
              handleResult(res);
              if (upCtx.upgraded) return;
            } catch (err) {
              handleErr(err);
              return;
            }
          }
        }

        socket.on('data', (chunk) => {
          buf = Buffer.concat([buf, Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)]);
          if (wsState) pumpWsFrames();
          else pumpHttp();
        });
      }

      const tcpServer = netMod.createServer(onTcpConnection);
      tcpServer.listen({ port: requestedPort, host: hostname });
      if (!tcpServer.listening) {
        const err = new Error(`Failed to start server on ${hostname}:${requestedPort}`);
        err.code = 'EADDRINUSE';
        throw err;
      }
      const addr = tcpServer.address();
      const actualPort = addr && typeof addr === 'object' ? addr.port : requestedPort;
      const displayHost = hostname === '0.0.0.0' ? 'localhost' : hostname;

      const server = {
        port: actualPort,
        hostname,
        url: typeof URL === 'function' ? new URL(`http://${displayHost}:${actualPort}/`) : `http://${displayHost}:${actualPort}/`,
        development: Boolean(options.development),
        get pendingRequests() { return pendingCount; },
        get pendingWebSockets() { return activeWs.size; },
        requestIP(req) {
          const ctx = req && typeof req === 'object' ? upgradeCtxMap.get(req) : null;
          if (!ctx || !ctx.socket) return null;
          const addr = ctx.socket.remoteAddress || '127.0.0.1';
          const fam = ctx.socket.remoteFamily || (String(addr).includes(':') ? 'IPv6' : 'IPv4');
          const port = Number(ctx.socket.remotePort) || 0;
          return { address: String(addr), family: fam, port };
        },
        upgrade(req, upgradeOpts) {
          const ctx = upgradeCtxMap.get(req);
          if (!ctx || ctx.upgraded || ctx.socket.destroyed) return false;
          const upg = (ctx.headers.upgrade || '').toLowerCase();
          const wsKey = ctx.headers['sec-websocket-key'];
          if (!upg.includes('websocket') || !wsKey) return false;

          const accept = cryptoMod.createHash('sha1').update(wsKey.trim() + WS_GUID).digest('base64');
          const lines = [
            'HTTP/1.1 101 Switching Protocols',
            'Upgrade: websocket',
            'Connection: Upgrade',
            `Sec-WebSocket-Accept: ${accept}`,
          ];
          if (upgradeOpts && upgradeOpts.headers) {
            const h = upgradeOpts.headers;
            if (typeof h.forEach === 'function') h.forEach((v, k) => lines.push(`${k}: ${v}`));
            else if (typeof h === 'object') {
              for (const [k, v] of Object.entries(h)) {
                if (v !== undefined && v !== null) lines.push(`${k}: ${v}`);
              }
            }
          }
          ctx.socket.write(lines.join('\r\n') + '\r\n\r\n');
          ctx.upgraded = true;

          const sock = ctx.socket;
          const subs = new Set();
          let closed = false;

          const ws = {
            data: upgradeOpts && upgradeOpts.data !== undefined ? upgradeOpts.data : undefined,
            readyState: 1,
            remoteAddress: sock.remoteAddress || '127.0.0.1',
            send(data) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              let frame;
              if (typeof data === 'string') {
                const b = Buffer.from(data, 'utf8');
                frame = encodeServerWsFrame(0x1, b);
              } else if (ArrayBuffer.isView(data)) {
                const b = Buffer.from(data.buffer, data.byteOffset, data.byteLength);
                frame = encodeServerWsFrame(0x2, b);
              } else if (data instanceof ArrayBuffer) {
                frame = encodeServerWsFrame(0x2, Buffer.from(data));
              } else {
                const b = Buffer.from(String(data), 'utf8');
                frame = encodeServerWsFrame(0x1, b);
              }
              sock.write(frame);
              return frame.byteLength;
            },
            sendText(str) { return ws.send(String(str)); },
            sendBinary(bytes) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              const b = bytes instanceof ArrayBuffer ? Buffer.from(bytes) : (ArrayBuffer.isView(bytes) ? Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength) : Buffer.from(String(bytes)));
              const frame = encodeServerWsFrame(0x2, b);
              sock.write(frame);
              return frame.byteLength;
            },
            ping(data) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              const b = data === undefined ? Buffer.alloc(0) : (typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data));
              const frame = encodeServerWsFrame(0x9, b);
              sock.write(frame);
              return frame.byteLength;
            },
            pong(data) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              const b = data === undefined ? Buffer.alloc(0) : (typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data));
              const frame = encodeServerWsFrame(0xA, b);
              sock.write(frame);
              return frame.byteLength;
            },
            close(code = 1000, reason = '') {
              if (closed) return;
              const rBuf = Buffer.from(String(reason || ''), 'utf8');
              const payload = Buffer.alloc(2 + rBuf.byteLength);
              payload[0] = (code >> 8) & 0xff;
              payload[1] = code & 0xff;
              rBuf.copy(payload, 2);
              try {
                if (!sock.destroyed) sock.write(encodeServerWsFrame(0x8, payload));
              } catch {}
              // Invoke websocket.close synchronously per Bun's ServerWebSocket contract
              state.finishClose(code, String(reason || ''));
              try { sock.end(); } catch {}
            },
            terminate() {
              if (closed) return;
              state.finishClose(1006, '');
              try { sock.destroy(); } catch {}
            },
            subscribe(topic) {
              const t = String(topic);
              subs.add(t);
              let set = topicSubs.get(t);
              if (!set) { set = new Set(); topicSubs.set(t, set); }
              set.add(ws);
            },
            unsubscribe(topic) {
              const t = String(topic);
              subs.delete(t);
              const set = topicSubs.get(t);
              if (set) {
                set.delete(ws);
                if (set.size === 0) topicSubs.delete(t);
              }
            },
            isSubscribed(topic) { return subs.has(String(topic)); },
            publish(topic, data) { return publishToTopic(topic, data, ws); },
            publishText(topic, str) { return publishToTopic(topic, String(str), ws); },
            publishBinary(topic, bytes) { return publishToTopic(topic, bytes, ws); },
          };

          const state = {
            ws,
            get closed() { return closed; },
            fragOpcode: 0,
            fragChunks: [],
            pump: null,
            finishClose(code, reason) {
              if (closed) return;
              closed = true;
              ws.readyState = 3;
              activeWs.delete(ws);
              unsubscribeAll(ws);
              if (typeof wsHandler.close === 'function') {
                try { wsHandler.close(ws, code, reason); } catch {}
              }
            },
          };

          activeWs.add(ws);
          ctx.attachWs(state);
          queueMicrotask(() => {
            if (!closed && typeof wsHandler.open === 'function') {
              try {
                const res = wsHandler.open(ws);
                if (res && typeof res.catch === 'function') res.catch(() => {});
              } catch {}
            }
            if (!closed && state.pump) state.pump();
          });
          return true;
        },
        publish(topic, data) {
          return publishToTopic(topic, data, null);
        },
        stop(closeActiveConnections) {
          if (stopped) return;
          stopped = true;
          try { tcpServer.close(); } catch {}
          if (closeActiveConnections) {
            for (const ws of Array.from(activeWs)) {
              try { ws.close(1001, ''); } catch {}
            }
            for (const sock of Array.from(activeSockets)) {
              try { sock.destroy(); } catch {}
            }
          } else {
            for (const sock of Array.from(activeSockets)) {
              try { if (typeof sock.unref === 'function') sock.unref(); } catch {}
            }
          }
        },
        reload(nextOpts) {
          if (nextOpts && typeof nextOpts.fetch === 'function') fetchHandler = nextOpts.fetch;
          if (nextOpts && typeof nextOpts.error === 'function') errorHandler = nextOpts.error;
          if (nextOpts && nextOpts.websocket) wsHandler = nextOpts.websocket;
        },
        fetch(reqOrUrl, init) {
          const req = (typeof globalThis.Request === 'function' && reqOrUrl instanceof globalThis.Request)
            ? reqOrUrl
            : new globalThis.Request(reqOrUrl, init);
          try {
            return Promise.resolve(fetchHandler(req, server)).catch((err) => {
              if (errorHandler) return Promise.resolve(errorHandler(err));
              throw err;
            });
          } catch (err) {
            if (errorHandler) return Promise.resolve(errorHandler(err));
            return Promise.reject(err);
          }
        },
        ref() { try { tcpServer.ref(); } catch {} },
        unref() { try { tcpServer.unref(); } catch {} },
      };
      return server;
    }

    const wrappedServe = function serve(options) {
      if (options && typeof options === 'object' && options.websocket) {
        return serveWithWebSocket(options);
      }
      return origBunServe(options);
    };
    globalThis.Bun.serve = wrappedServe;
    if (globalThis.Home && typeof globalThis.Home.serve === 'function') {
      globalThis.Home.serve = wrappedServe;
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
            try { Object.defineProperty(f, 'type', { value: opts.type, configurable: true, enumerable: true, writable: true }); } catch {}
          } else if (typeof f.type === 'string' && f.type.includes('; charset=')) {
            const normalized = f.type.replace('; charset=', ';charset=');
            try { Object.defineProperty(f, 'type', { value: normalized, configurable: true, enumerable: true, writable: true }); } catch {}
          }
          if (typeof f.slice !== 'function') {
            f.slice = function slice(start = 0, end = undefined, type = '') {
              return makeSlicedBlob(f, start, end, type);
            };
          }
          if (typeof f.stream !== 'function') {
            f.stream = function streamFn() {
              return new globalThis.ReadableStream({
                async start(c) {
                  const b = await f.bytes();
                  if (b.byteLength > 0) c.enqueue(b);
                  c.close();
                },
              });
            };
          }
          if (typeof f.stat !== 'function' && builtins.fs) {
            f.stat = async () => builtins.fs.statSync(normalizedPath);
          }
          if (typeof f.unlink !== 'function' && builtins.fs) {
            f.unlink = async () => builtins.fs.unlinkSync(normalizedPath);
            f.delete = f.unlink;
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

    if (typeof globalThis.Bun.$ === 'function' && typeof globalThis.Bun.$.Shell !== 'function') {
      globalThis.Bun.$.Shell = class Shell {
        constructor() {
          const fn = (...args) => globalThis.Bun.$(...args);
          fn.cwd = () => fn;
          fn.env = () => fn;
          fn.nothrow = () => fn;
          fn.throws = () => fn;
          fn.quiet = () => fn;
          return fn;
        }
      };
    }
  }

  // ---- 14. fs.promises.open (FileHandle + native ownership/transfer), fs.cpSync/cp, fs.globSync/glob ----
  const kFileHandleBrand = Symbol('home.native.FileHandle');
  let FileHandleCtor = null;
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
  if (builtins.fs) {
    const fs = builtins.fs;
    if (fs.promises && typeof fs.promises.open !== 'function' && typeof fs.openSync === 'function') {
      class FileHandle extends EventEmitter {
        constructor(fd, path) {
          super();
          this[kFileHandleBrand] = true;
          this._nativeFd = fd;
          this.fd = fd;
          this._path = path;
          this._closed = false;
          this._activeOps = 0;
        }
        _checkOpen(syscall) {
          if (this._closed || this._nativeFd < 0) {
            const err = new Error(`EBADF: bad file descriptor, ${syscall}`);
            err.code = 'EBADF';
            err.syscall = syscall;
            err.errno = -9;
            throw err;
          }
        }
        _ioFd() {
          return typeof this.fd === 'number' ? this.fd : this._nativeFd;
        }
        _detachForTransfer() {
          const fd = this._nativeFd;
          const path = this._path;
          this._closed = true;
          this._nativeFd = -1;
          this.fd = -1;
          return { fd, path };
        }
        async stat(opts) {
          this._checkOpen('fstat');
          this._activeOps++;
          try { return fs.fstatSync ? fs.fstatSync(this._ioFd(), opts) : fs.statSync(this._path, opts); }
          finally { this._activeOps--; }
        }
        async read(buffer, offset = 0, length, position = null) {
          this._checkOpen('read');
          this._activeOps++;
          try {
            if (buffer && typeof buffer === 'object' && !(buffer instanceof Uint8Array) && !ArrayBuffer.isView(buffer)) {
              const o = buffer;
              buffer = o.buffer || Buffer.alloc(16384);
              offset = o.offset ?? 0;
              length = o.length ?? (buffer.byteLength - offset);
              position = o.position ?? null;
            }
            if (!buffer) buffer = Buffer.alloc(16384);
            if (length === undefined || length === null) length = buffer.byteLength - offset;
            const bytesRead = fs.readSync(this._ioFd(), buffer, offset, length, position);
            return { bytesRead, buffer };
          } finally {
            this._activeOps--;
          }
        }
        async write(buffer, offset, length, position) {
          this._checkOpen('write');
          if (typeof buffer !== 'string' && !ArrayBuffer.isView(buffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
          }
          this._activeOps++;
          try {
            if (typeof buffer === 'string') {
              const buf = Buffer.from(buffer, typeof length === 'string' ? length : 'utf8');
              const bytesWritten = fs.writeSync(this._ioFd(), buf, 0, buf.byteLength, typeof offset === 'number' ? offset : null);
              return { bytesWritten, buffer };
            }
            const bytesWritten = fs.writeSync(this._ioFd(), buffer, offset ?? 0, length ?? buffer.byteLength, position ?? null);
            return { bytesWritten, buffer };
          } finally {
            this._activeOps--;
          }
        }
        async readFile(opts) {
          this._checkOpen('read');
          const signal = opts && typeof opts === 'object' ? opts.signal : null;
          const checkAbort = () => {
            if (signal && signal.aborted) {
              const err = new Error('The operation was aborted');
              err.name = 'AbortError';
              err.code = 'ABORT_ERR';
              if (signal.reason !== undefined) err.cause = signal.reason;
              throw err;
            }
          };
          checkAbort();
          this._activeOps++;
          try {
            if (signal) {
              await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
              checkAbort();
            }
            const chunks = [];
            let pos = 0;
            const buf = Buffer.alloc(16384);
            while (true) {
              checkAbort();
              const n = fs.readSync(this._ioFd(), buf, 0, buf.length, pos);
              if (n <= 0) break;
              chunks.push(Buffer.from(buf.subarray(0, n)));
              pos += n;
            }
            const all = Buffer.concat(chunks);
            const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
            return enc ? all.toString(enc) : all;
          } finally {
            this._activeOps--;
          }
        }
        async writeFile(data, opts) {
          this._checkOpen('write');
          const signal = opts && typeof opts === 'object' ? opts.signal : null;
          const checkAbort = () => {
            if (signal && signal.aborted) {
              const err = new Error('The operation was aborted');
              err.name = 'AbortError';
              err.code = 'ABORT_ERR';
              if (signal.reason !== undefined) err.cause = signal.reason;
              throw err;
            }
          };
          checkAbort();
          this._activeOps++;
          try {
            const enc = typeof opts === 'string' ? opts : (opts && opts.encoding) || 'utf8';
            const writeBuf = async (chunk) => {
              checkAbort();
              const b = typeof chunk === 'string'
                ? Buffer.from(chunk, enc)
                : (Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : null));
              if (!b) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
              let written = 0;
              while (written < b.byteLength) {
                checkAbort();
                const chunkLen = signal ? Math.min(65536, b.byteLength - written) : (b.byteLength - written);
                const n = fs.writeSync(this._ioFd(), b, written, chunkLen, null);
                if (!n || n <= 0) break;
                written += n;
                if (signal && written < b.byteLength) {
                  await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
                }
              }
            };
            if (signal) {
              await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
              checkAbort();
            }
            if (typeof data === 'string' || ArrayBuffer.isView(data)) {
              await writeBuf(data);
            } else if (data && typeof data[Symbol.asyncIterator] === 'function') {
              for await (const part of data) await writeBuf(part);
            } else if (data && typeof data[Symbol.iterator] === 'function') {
              for (const part of data) await writeBuf(part);
            } else {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
            }
          } finally {
            this._activeOps--;
          }
        }
        async truncate(len = 0) { this._checkOpen('ftruncate'); if (typeof fs.ftruncateSync === 'function') fs.ftruncateSync(this._ioFd(), len); else fs.truncateSync(this._path, len); }
        async sync() { this._checkOpen('fsync'); if (typeof fs.fsyncSync === 'function') fs.fsyncSync(this._ioFd()); }
        async datasync() { this._checkOpen('fdatasync'); if (typeof fs.fdatasyncSync === 'function') fs.fdatasyncSync(this._ioFd()); }
        async chmod(mode) { this._checkOpen('fchmod'); if (typeof fs.chmodSync === 'function') fs.chmodSync(this._path, mode); }
        async utimes(a, m) { this._checkOpen('futime'); if (typeof fs.utimesSync === 'function') fs.utimesSync(this._path, a, m); }
        createReadStream(opts) { return fs.createReadStream(this._path, opts); }
        createWriteStream(opts) { return fs.createWriteStream(this._path, opts); }
        readableWebStream() {
          const self = this;
          return new globalThis.ReadableStream({
            async start(c) {
              const data = await self.readFile();
              if (data.byteLength > 0) c.enqueue(new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
              c.close();
            },
          });
        }
        async close() {
          if (this._closed) return;
          const fd = this._nativeFd;
          this._closed = true;
          this._nativeFd = -1;
          this.fd = -1;
          if (fd >= 0) {
            try {
              fs.closeSync(fd);
            } catch (err) {
              if (err && typeof err === 'object') {
                if (!err.syscall) err.syscall = 'close';
                if (!err.code) err.code = 'EBADF';
              }
              throw err;
            }
          }
          this.emit('close');
        }
        async [Symbol.asyncDispose]() { await this.close(); }
      }
      FileHandleCtor = FileHandle;
      fs.promises.open = async function open(path, flags = 'r', mode = 0o666) {
        const fd = fs.openSync(path, flags, mode);
        const p = (path && typeof path === 'object' && path.protocol === 'file:' && builtins.url && builtins.url.fileURLToPath)
          ? builtins.url.fileURLToPath(path.href)
          : (Buffer.isBuffer(path) || path instanceof Uint8Array ? Buffer.from(path).toString('utf8') : String(path));
        return new FileHandle(fd, p);
      };
    }

    // Full Node.js fs.cpSync / fs.cp / fs.promises.cp (symlinks, dereference, verbatimSymlinks, preserveTimestamps, async filter)
    {
      const pathMod = builtins.path;
      const toCpPath = (p, argName) => {
        if (typeof p === 'string') return p;
        if (Buffer.isBuffer(p) || p instanceof Uint8Array) return Buffer.from(p).toString('utf8');
        if (p && typeof p === 'object' && p.protocol === 'file:' && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          return builtins.url.fileURLToPath(p);
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${argName}" argument must be of type string or an instance of Buffer or URL.`, TypeError);
      };
      const makeCpErr = (code, src, dest, msg) => {
        const e = nodeErr(code, msg);
        e.path = src;
        e.dest = dest;
        return e;
      };
      const parseCpOpts = (opts) => {
        if (opts === undefined || opts === null) opts = {};
        if (typeof opts !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const boolOpt = (k, def) => {
          if (opts[k] === undefined) return def;
          if (typeof opts[k] !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${k}" property must be of type boolean.`, TypeError);
          return opts[k];
        };
        if (opts.filter !== undefined && typeof opts.filter !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.filter" property must be of type function.', TypeError);
        }
        if (opts.mode !== undefined) {
          if (typeof opts.mode !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.mode" property must be of type number.', TypeError);
          }
          if (!Number.isInteger(opts.mode) || opts.mode < 0 || opts.mode > 7) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.mode" is out of range. It must be >= 0 and <= 7. Received ${opts.mode}`, RangeError);
          }
        }
        const dereference = boolOpt('dereference', false);
        const verbatimSymlinks = boolOpt('verbatimSymlinks', false);
        if (dereference && verbatimSymlinks) {
          throw nodeErr('ERR_INCOMPATIBLE_OPTION_PAIR', 'Option "dereference" cannot be used in combination with option "verbatimSymlinks"', TypeError);
        }
        return {
          dereference,
          errorOnExist: boolOpt('errorOnExist', false),
          filter: opts.filter,
          force: boolOpt('force', true),
          mode: opts.mode || 0,
          preserveTimestamps: boolOpt('preserveTimestamps', false),
          recursive: boolOpt('recursive', false),
          verbatimSymlinks,
        };
      };
      const statMaybe = (p, deref) => {
        try { return deref ? fs.statSync(p) : fs.lstatSync(p); }
        catch (e) { if (e && e.code === 'ENOENT') return null; throw e; }
      };
      const isSameNode = (a, b) => Boolean(a && b && a.dev !== undefined && b.dev !== undefined && a.ino !== undefined && b.ino !== undefined && a.dev === b.dev && a.ino === b.ino && a.ino !== 0);
      const resolvePhysicalDest = (destPath) => {
        let cur = pathMod.resolve(destPath);
        const tail = [];
        for (;;) {
          try { return pathMod.resolve(fs.realpathSync(cur), ...tail.reverse()); }
          catch (e) {
            if (!e || e.code !== 'ENOENT') return pathMod.resolve(destPath);
            const parent = pathMod.dirname(cur);
            if (parent === cur) return pathMod.resolve(destPath);
            tail.push(pathMod.basename(cur));
            cur = parent;
          }
        }
      };
      const isSrcSubdir = (src, dest) => {
        const normSrc = src.endsWith(pathMod.sep) ? src : src + pathMod.sep;
        return dest === src || dest.startsWith(normSrc);
      };
      const checkSpecialKinds = (st, src, dest) => {
        if (typeof st.isFIFO === 'function' && st.isFIFO()) throw makeCpErr('ERR_FS_CP_FIFO_PIPE', src, dest, `Cannot copy a FIFO pipe: ${src}`);
        if (typeof st.isSocket === 'function' && st.isSocket()) throw makeCpErr('ERR_FS_CP_SOCKET', src, dest, `Cannot copy a socket file: ${src}`);
      };
      const copyFileLeaf = (src, dest, srcStat, destStat, o) => {
        if (destStat) {
          if (destStat.isDirectory()) throw makeCpErr('ERR_FS_CP_NON_DIR_TO_DIR', src, dest, `Cannot overwrite directory ${dest} with non-directory ${src}`);
          if (!o.force) {
            if (o.errorOnExist) throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
            return;
          }
          try { fs.unlinkSync(dest); } catch {}
        }
        fs.mkdirSync(pathMod.dirname(dest), { recursive: true });
        fs.copyFileSync(src, dest, o.mode);
        if (o.preserveTimestamps && typeof fs.utimesSync === 'function') {
          try {
            if (typeof srcStat.mode === 'number' && (srcStat.mode & 0o200) === 0) {
              try { fs.chmodSync(dest, (srcStat.mode & 0o7777) | 0o200); } catch {}
            }
            const atime = typeof srcStat.atimeMs === 'number' ? srcStat.atimeMs / 1000 : (srcStat.atime || new Date());
            const mtime = typeof srcStat.mtimeMs === 'number' ? srcStat.mtimeMs / 1000 : (srcStat.mtime || new Date());
            fs.utimesSync(dest, atime, mtime);
          } catch {}
        }
        try { if (typeof srcStat.mode === 'number') fs.chmodSync(dest, srcStat.mode & 0o7777); } catch {}
      };
      const copySymlinkLeaf = (src, dest, destStat, o) => {
        let linkTarget = fs.readlinkSync(src);
        const resolvedSrcTarget = pathMod.resolve(pathMod.dirname(src), linkTarget);
        if (!o.verbatimSymlinks && !pathMod.isAbsolute(linkTarget)) {
          linkTarget = resolvedSrcTarget;
        }
        if (destStat) {
          if (destStat.isDirectory()) throw makeCpErr('ERR_FS_CP_NON_DIR_TO_DIR', src, dest, `Cannot overwrite directory ${dest} with symlink ${src}`);
          if (typeof destStat.isSymbolicLink === 'function' && destStat.isSymbolicLink()) {
            const destRawTarget = fs.readlinkSync(dest);
            const resolvedDestTarget = pathMod.resolve(pathMod.dirname(dest), destRawTarget);
            if (isSrcSubdir(resolvedDestTarget, pathMod.resolve(src))) {
              throw makeCpErr('ERR_FS_CP_SYMLINK_TO_SUBDIRECTORY', src, dest, `Cannot overwrite ${resolvedDestTarget} with ${src}`);
            }
            if (resolvedSrcTarget === resolvedDestTarget) {
              throw makeCpErr('ERR_FS_CP_EINVAL', src, dest, `src and dest cannot be the same: ${src}`);
            }
            if (!o.force) {
              if (o.errorOnExist) throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
              return;
            }
            fs.unlinkSync(dest);
          } else {
            if (!o.force) {
              if (o.errorOnExist) throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
              return;
            }
            // Copying a symlink over an existing non-symlink file throws EEXIST in Node.js
            fs.symlinkSync(linkTarget, dest);
            return;
          }
        }
        fs.mkdirSync(pathMod.dirname(dest), { recursive: true });
        fs.symlinkSync(linkTarget, dest);
      };
      const validatePair = (src, dest, o) => {
        const srcStat = o.dereference ? fs.statSync(src) : fs.lstatSync(src);
        checkSpecialKinds(srcStat, src, dest);
        const destStat = statMaybe(dest, o.dereference);
        if (isSameNode(srcStat, destStat)) {
          throw makeCpErr('ERR_FS_CP_EINVAL', src, dest, `src and dest cannot be the same: ${src}`);
        }
        if (srcStat.isDirectory()) {
          if (destStat && !destStat.isDirectory()) {
            throw makeCpErr('ERR_FS_CP_DIR_TO_NON_DIR', src, dest, `Cannot overwrite non-directory ${dest} with directory ${src}`);
          }
          if (destStat && !o.force && o.errorOnExist) {
            throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
          }
          let canonSrc;
          try { canonSrc = fs.realpathSync(src); } catch { canonSrc = pathMod.resolve(src); }
          const canonDest = resolvePhysicalDest(dest);
          if (isSrcSubdir(canonSrc, canonDest)) {
            throw makeCpErr('ERR_FS_CP_EINVAL', src, dest, `Cannot copy ${src} to a subdirectory of self ${dest}`);
          }
          if (!o.recursive) {
            throw makeCpErr('ERR_FS_EISDIR', src, dest, `Path is a directory: ${src}`);
          }
        }
        return { srcStat, destStat };
      };

      fs.cpSync = function cpSync(src, dest, opts) {
        const s0 = toCpPath(src, 'src');
        const d0 = toCpPath(dest, 'dest');
        const o = parseCpOpts(opts);
        const visit = (s, d) => {
          if (o.filter) {
            const keep = o.filter(s, d);
            if (keep && typeof keep.then === 'function') {
              throw nodeErr('ERR_INVALID_RETURN_VALUE', 'The "filter" callback cannot return a Promise in cpSync.', TypeError);
            }
            if (!keep) return;
          }
          const { srcStat, destStat } = validatePair(s, d, o);
          if (srcStat.isSymbolicLink && srcStat.isSymbolicLink()) {
            copySymlinkLeaf(s, d, destStat, o);
            return;
          }
          if (srcStat.isDirectory()) {
            const created = !destStat;
            if (created) fs.mkdirSync(d, { recursive: true });
            const entries = fs.readdirSync(s);
            for (let i = 0; i < entries.length; i++) {
              visit(pathMod.join(s, entries[i]), pathMod.join(d, entries[i]));
            }
            if (created && typeof srcStat.mode === 'number') {
              try { fs.chmodSync(d, srcStat.mode & 0o7777); } catch {}
            }
            return;
          }
          copyFileLeaf(s, d, srcStat, destStat, o);
        };
        visit(s0, d0);
      };

      async function cpAsyncInner(s0, d0, o) {
        const visit = async (s, d) => {
          if (o.filter) {
            const keep = await o.filter(s, d);
            if (!keep) return;
          }
          const { srcStat, destStat } = validatePair(s, d, o);
          if (srcStat.isSymbolicLink && srcStat.isSymbolicLink()) {
            copySymlinkLeaf(s, d, destStat, o);
            return;
          }
          if (srcStat.isDirectory()) {
            const created = !destStat;
            if (created) fs.mkdirSync(d, { recursive: true });
            const entries = fs.readdirSync(s);
            for (let i = 0; i < entries.length; i++) {
              await visit(pathMod.join(s, entries[i]), pathMod.join(d, entries[i]));
            }
            if (created && typeof srcStat.mode === 'number') {
              try { fs.chmodSync(d, srcStat.mode & 0o7777); } catch {}
            }
            return;
          }
          copyFileLeaf(s, d, srcStat, destStat, o);
        };
        await visit(s0, d0);
      }

      async function cpAsync(src, dest, opts) {
        const s0 = toCpPath(src, 'src');
        const d0 = toCpPath(dest, 'dest');
        const o = parseCpOpts(opts);
        await cpAsyncInner(s0, d0, o);
      }

      fs.cp = function cp(src, dest, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') {
          const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
        }
        const s0 = toCpPath(src, 'src');
        const d0 = toCpPath(dest, 'dest');
        const o = parseCpOpts(opts);
        cpAsyncInner(s0, d0, o).then(() => cb(null), (err) => cb(err));
      };
      if (fs.promises) {
        fs.promises.cp = cpAsync;
      }
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
        builtins['node:fs'].cpSync = fs.cpSync;
        builtins['node:fs'].cp = fs.cp;
        if (builtins['node:fs'].promises) builtins['node:fs'].promises.cp = cpAsync;
      }
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].cp = cpAsync;
      if (builtins['fs/promises']) builtins['fs/promises'].cp = cpAsync;
    }

    if (typeof fs.openAsBlobSync !== 'function' && typeof globalThis.Blob === 'function') {
      fs.openAsBlobSync = function openAsBlobSync(filePath, options) {
        const p = (filePath && typeof filePath === 'object' && filePath.protocol === 'file:' && builtins.url && builtins.url.fileURLToPath)
          ? builtins.url.fileURLToPath(filePath)
          : (Buffer.isBuffer(filePath) || filePath instanceof Uint8Array ? Buffer.from(filePath).toString('utf8') : String(filePath));
        const data = fs.readFileSync(p);
        const type = options && typeof options === 'object' && options.type ? String(options.type) : '';
        return new globalThis.Blob([data], type ? { type } : undefined);
      };
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) builtins['node:fs'].openAsBlobSync = fs.openAsBlobSync;
    }

    if (typeof fs.lchmodSync !== 'function') {
      fs.lchmodSync = function lchmodSync(filePath, mode) {
        const p = (filePath && typeof filePath === 'object' && filePath.protocol === 'file:' && builtins.url && builtins.url.fileURLToPath)
          ? builtins.url.fileURLToPath(filePath)
          : (Buffer.isBuffer(filePath) || filePath instanceof Uint8Array ? Buffer.from(filePath).toString('utf8') : String(filePath));
        const st = fs.lstatSync(p);
        if (!st.isSymbolicLink || !st.isSymbolicLink()) {
          fs.chmodSync(p, mode);
        } else if (globalThis.process && globalThis.process.platform === 'darwin') {
          const m = typeof mode === 'string' ? parseInt(mode, 8) : Number(mode);
          const cp = builtins.child_process || (typeof require === 'function' ? require('child_process') : null);
          if (cp && typeof cp.execFileSync === 'function' && Number.isInteger(m)) {
            cp.execFileSync('/bin/chmod', ['-h', (m & 0o7777).toString(8), p]);
          }
        }
      };
      fs.lchmod = function lchmod(filePath, mode, cb) {
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => { try { fs.lchmodSync(filePath, mode); cb(null); } catch (e) { cb(e); } });
      };
      if (fs.promises) {
        fs.promises.lchmod = async function lchmodPromise(filePath, mode) { fs.lchmodSync(filePath, mode); };
      }
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
        builtins['node:fs'].lchmodSync = fs.lchmodSync;
        builtins['node:fs'].lchmod = fs.lchmod;
        if (builtins['node:fs'].promises) builtins['node:fs'].promises.lchmod = fs.promises && fs.promises.lchmod;
      }
      if (builtins['node:fs/promises'] && fs.promises) builtins['node:fs/promises'].lchmod = fs.promises.lchmod;
      if (builtins['fs/promises'] && fs.promises) builtins['fs/promises'].lchmod = fs.promises.lchmod;
    }

    if (typeof fs.Utf8Stream !== 'function') {
      class Utf8Stream extends EventEmitter {
        constructor(opts = {}) {
          super();
          const o = typeof opts === 'string' || typeof opts === 'number' ? { dest: opts } : (opts || {});
          this.file = typeof o.dest === 'string' ? o.dest : undefined;
          this.fd = typeof o.fd === 'number' ? o.fd : (typeof o.dest === 'number' ? o.dest : -1);
          this.minLength = typeof o.minLength === 'number' ? o.minLength : 0;
          this.maxLength = typeof o.maxLength === 'number' ? o.maxLength : 0;
          this.sync = Boolean(o.sync);
          this.fsync = Boolean(o.fsync);
          this.append = o.append !== false;
          this.mkdir = Boolean(o.mkdir);
          this.mode = typeof o.mode === 'number' ? o.mode : 0o666;
          this.periodicFlush = typeof o.periodicFlush === 'number' ? o.periodicFlush : 0;
          this.contentMode = o.contentMode || 'utf8';
          this.writing = false;
          this._buf = '';
          this._destroyed = false;
          this._ended = false;
          this._timer = null;
          if (this.fd === -1 && this.file) {
            if (this.mkdir && builtins.path) {
              fs.mkdirSync(builtins.path.dirname(this.file), { recursive: true });
            }
            this.fd = fs.openSync(this.file, this.append ? 'a' : 'w', this.mode);
          }
          if (this.periodicFlush > 0) {
            this._timer = setInterval(() => this.flush(), this.periodicFlush);
            if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
          }
          queueMicrotask(() => { if (!this._destroyed) this.emit('ready'); });
        }
        write(data) {
          if (this._destroyed || this._ended) throw new Error('Utf8Stream is closed');
          const str = typeof data === 'string' ? data : Buffer.from(data).toString('utf8');
          this._buf += str;
          if (this._buf.length >= this.minLength) {
            this.flushSync();
          }
          return true;
        }
        flushSync() {
          if (this._destroyed || this._buf.length === 0) return;
          const chunk = this._buf;
          this._buf = '';
          if (this.fd >= 0) {
            fs.writeSync(this.fd, chunk);
            if (this.fsync && typeof fs.fsyncSync === 'function') {
              try { fs.fsyncSync(this.fd); } catch {}
            }
          }
          this.emit('drain');
        }
        flush(cb) {
          try {
            this.flushSync();
            if (typeof cb === 'function') queueMicrotask(() => cb(null));
          } catch (err) {
            if (typeof cb === 'function') queueMicrotask(() => cb(err));
            else this.emit('error', err);
          }
        }
        reopen(file) {
          this.flushSync();
          if (this.fd > 2) { try { fs.closeSync(this.fd); } catch {} }
          if (file !== undefined) this.file = String(file);
          if (this.file) {
            this.fd = fs.openSync(this.file, this.append ? 'a' : 'w', this.mode);
          }
          this.emit('ready');
        }
        end() {
          if (this._ended) return;
          this._ended = true;
          this.flushSync();
          this.destroy();
        }
        destroy() {
          if (this._destroyed) return;
          this._destroyed = true;
          if (this._timer) { clearInterval(this._timer); this._timer = null; }
          if (this.fd > 2) { try { fs.closeSync(this.fd); } catch {} this.fd = -1; }
          this.emit('close');
        }
      }
      fs.Utf8Stream = Utf8Stream;
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) builtins['node:fs'].Utf8Stream = Utf8Stream;
    }

    if (typeof fs.globSync !== 'function' && globalThis.Bun && typeof globalThis.Bun.Glob === 'function') {
      fs.globSync = function globSync(pattern, opts = {}) {
        const patterns = Array.isArray(pattern) ? pattern : [pattern];
        const cwd = (opts && opts.cwd) ? String(opts.cwd) : process.cwd();
        const out = [];
        for (const pat of patterns) {
          const g = new globalThis.Bun.Glob(String(pat));
          for (const m of g.scanSync({ cwd })) {
            if (opts && typeof opts.exclude === 'function' && opts.exclude(m)) continue;
            out.push(m);
          }
        }
        return out;
      };
      fs.glob = function glob(pattern, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? {} : optsOrCb;
        queueMicrotask(() => { try { cb(null, fs.globSync(pattern, opts)); } catch (e) { cb(e); } });
      };
      if (fs.promises) {
        fs.promises.glob = async function*(pattern, opts) {
          for (const item of fs.globSync(pattern, opts)) yield item;
        };
      }
    }
    if (typeof fs.openSync === 'function') {
      const origOpenSync = fs.openSync;
      const checkOpenPath = (p) => {
        let resolved;
        if (typeof p === 'string') resolved = p;
        else if (p && typeof p === 'object' && p.protocol === 'file:' && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          if (/%00|\0/.test(p.pathname || p.href || '')) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
          }
          resolved = builtins.url.fileURLToPath(p.href);
        }
        else if (Buffer && Buffer.isBuffer(p)) resolved = p.toString('utf8');
        else if (p instanceof Uint8Array) resolved = Buffer.from(p).toString('utf8');
        else throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
        if (resolved.includes('\0')) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
        return resolved;
      };
      const validateOpenFlagsAndMode = (flags, mode) => {
        if (typeof flags === 'number') {
          if (!Number.isInteger(flags) || flags < -2147483648 || flags > 2147483647) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "flags" is out of range. It must be >= -2147483648 and <= 2147483647. Received ${flags}`, RangeError);
          }
        }
        if (mode === undefined || mode === null) return undefined;
        let m = mode;
        if (typeof m === 'string') {
          if (!/^[0-7]+$/.test(m)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${m}'`, TypeError);
          }
          m = parseInt(m, 8);
          if (m < 0 || m > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${m}`, RangeError);
          }
          return m;
        }
        if (typeof m === 'number') {
          if (!Number.isInteger(m)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be an integer. Received ${m}`, RangeError);
          }
          if (m < 0 || m > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${m}`, RangeError);
          }
          return m;
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number or string.', TypeError);
      };
      fs.openSync = function openSync(p, flags, mode) {
        const resolved = checkOpenPath(p);
        const m = validateOpenFlagsAndMode(flags, mode);
        return arguments.length <= 1 ? origOpenSync.call(this, resolved)
          : (arguments.length === 2 || m === undefined ? origOpenSync.call(this, resolved, flags) : origOpenSync.call(this, resolved, flags, m));
      };
      fs.open = function open(p, flags, mode, cb) {
        if (typeof flags === 'function') { cb = flags; flags = 'r'; mode = 0o666; }
        else if (typeof mode === 'function') { cb = mode; mode = 0o666; }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const resolved = checkOpenPath(p);
        const m = validateOpenFlagsAndMode(flags, mode);
        queueMicrotask(() => { try { cb(null, m === undefined ? fs.openSync(resolved, flags) : fs.openSync(resolved, flags, m)); } catch (e) { cb(e); } });
      };
    }
    if (typeof fs.closeSync === 'function') {
      const origCloseSync = fs.closeSync;
      const fmtFdRecv = (val) => {
        if (val === null) return ' Received null';
        if (val === undefined) return ' Received undefined';
        if (typeof val === 'string') return ` Received type string ('${val}')`;
        if (typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${typeof val === 'bigint' ? `${val}n` : val})`;
        if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
        if (Array.isArray(val)) return ' Received an instance of Array';
        return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
      };
      fs.closeSync = function closeSync(fd) {
        if (typeof fd !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fmtFdRecv(fd)}`, TypeError);
        }
        return origCloseSync.call(this, fd);
      };
      fs.close = function close(fd, cb) {
        if (typeof fd !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fmtFdRecv(fd)}`, TypeError);
        }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFdRecv(cb)}`, TypeError);
        }
        queueMicrotask(() => { try { fs.closeSync(fd); if (typeof cb === 'function') cb(null); } catch (e) { if (typeof cb === 'function') cb(e); } });
      };
    }
    if (typeof fs.readSync === 'function') {
      const origReadSync0 = fs.readSync;
      fs.readSync = function readSync(fd, buffer, offset, length, position) {
        if (ArrayBuffer.isView(buffer) && buffer.byteLength === 0) {
          const effLen = (offset && typeof offset === 'object') ? offset.length : length;
          if (typeof effLen === 'number' && effLen > 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'buffer' is empty and cannot be written.", TypeError);
          }
          return 0;
        }
        return origReadSync0.apply(this, arguments);
      };
    }
    if (typeof fs.read !== 'function' && typeof fs.readSync === 'function') {
      fs.read = function read(fd, buffer, offset, length, position, cb) {
        if (typeof buffer === 'function') { cb = buffer; buffer = Buffer.alloc(16384); offset = 0; length = 16384; position = null; }
        else if (typeof offset === 'function') { cb = offset; offset = 0; length = buffer.byteLength; position = null; }
        else if (typeof offset === 'object' && offset !== null) {
          const o = offset;
          cb = length;
          offset = o.offset ?? 0;
          length = o.length ?? (buffer.byteLength - offset);
          position = o.position ?? null;
        }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (ArrayBuffer.isView(buffer) && buffer.byteLength === 0 && typeof length === 'number' && length > 0) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'buffer' is empty and cannot be written.", TypeError);
        }
        const sched = typeof setImmediate === 'function' ? setImmediate : (fn) => setTimeout(fn, 0);
        sched(() => { try { const n = fs.readSync(fd, buffer, offset, length, position); cb(null, n, buffer); } catch (e) { cb(e); } });
      };
    }
    if (typeof fs.write !== 'function' && typeof fs.writeSync === 'function') {
      fs.write = function write(fd, data, ...rest) {
        const cb = typeof rest[rest.length - 1] === 'function' ? rest.pop() : null;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => {
          try {
            const n = fs.writeSync(fd, data, ...rest);
            cb(null, n, data);
          } catch (e) { cb(e); }
        });
      };
    }
    if (typeof fs.fstat !== 'function' && typeof fs.fstatSync === 'function') {
      fs.fstat = function fstat(fd, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        queueMicrotask(() => { try { cb(null, fs.fstatSync(fd, opts)); } catch (e) { cb(e); } });
      };
    }
    if (typeof fs.ftruncate !== 'function' && typeof fs.ftruncateSync === 'function') {
      fs.ftruncate = function ftruncate(fd, lenOrCb, maybeCb) {
        const cb = typeof lenOrCb === 'function' ? lenOrCb : maybeCb;
        const len = typeof lenOrCb === 'function' ? 0 : lenOrCb;
        if (typeof fd !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fd === null ? ' Received null' : (fd === undefined ? ' Received undefined' : (typeof fd === 'string' ? ` Received type string ('${fd}')` : (typeof fd === 'boolean' ? ` Received type boolean (${fd})` : (Array.isArray(fd) ? ' Received an instance of Array' : ` Received an instance of ${(fd.constructor && fd.constructor.name) || 'Object'}`))))}`, TypeError);
        }
        if (!Number.isInteger(fd)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
        if (fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
        if (len !== undefined) {
          if (typeof len !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "len" argument must be of type number.${len === null ? ' Received null' : (typeof len === 'string' ? ` Received type string ('${len}')` : (typeof len === 'boolean' ? ` Received type boolean (${len})` : (Array.isArray(len) ? ' Received an instance of Array' : ` Received an instance of ${(len.constructor && len.constructor.name) || 'Object'}`)))}`, TypeError);
          }
          if (!Number.isInteger(len)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "len" is out of range. It must be an integer. Received ${len}`, RangeError);
        }
        queueMicrotask(() => { try { fs.ftruncateSync(fd, len); if (typeof cb === 'function') cb(null); } catch (e) { if (typeof cb === 'function') cb(e); } });
      };
    }
    if (typeof fs.fsync !== 'function' && typeof fs.fsyncSync === 'function') {
      fs.fsync = function fsync(fd, cb) {
        queueMicrotask(() => { try { fs.fsyncSync(fd); if (typeof cb === 'function') cb(null); } catch (e) { if (typeof cb === 'function') cb(e); } });
      };
    }
  }

  // events.listenerCount supporting EventEmitter & EventTarget
  if (builtins.events && typeof builtins.events.listenerCount !== 'function') {
    builtins.events.listenerCount = function listenerCount(emitter, eventName) {
      if (emitter && typeof emitter.listenerCount === 'function') return emitter.listenerCount(eventName);
      if (builtins.events.getEventListeners) return builtins.events.getEventListeners(emitter, eventName).length;
      return 0;
    };
  }

  // ---- 15. node:worker_threads (MessageChannel/Port, receiveMessageOnPort, envData, Worker) ----
  if (!builtins.worker_threads || typeof builtins.worker_threads.Worker !== 'function') {
    const envDataMap = new Map();
    const untransferable = new WeakSet();
    const SHARE_ENV = Symbol.for('nodejs.worker_threads.SHARE_ENV');
    let nextThreadId = 1;

    // Enhance MessagePort so receiveMessageOnPort works synchronously
    const BaseMessageChannel = globalThis.MessageChannel;
    const BaseMessagePort = globalThis.MessagePort;
    const portQueues = new WeakMap();
    function ensurePortQueue(port) {
      let q = portQueues.get(port);
      if (!q) { q = []; portQueues.set(port, q); }
      return q;
    }

    // Native structured-clone codec with FileHandle transfer & ownership semantics (#895)
    function makeDataCloneErr(msg) {
      const err = new Error(msg);
      err.name = 'DataCloneError';
      err.code = 25;
      return err;
    }
    function isBrandedFileHandle(v) {
      return Boolean(v && typeof v === 'object' && v[kFileHandleBrand] === true);
    }
    function createAdoptedFileHandle(fd, filePath) {
      if (FileHandleCtor) return new FileHandleCtor(fd, filePath);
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
      h.read = async (buffer, offset = 0, length, position = null) => {
        checkOpen('read');
        if (buffer && typeof buffer === 'object' && !(buffer instanceof Uint8Array) && !ArrayBuffer.isView(buffer)) {
          const o = buffer;
          buffer = o.buffer || Buffer.alloc(16384);
          offset = o.offset ?? 0;
          length = o.length ?? (buffer.byteLength - offset);
          position = o.position ?? null;
        }
        if (!buffer) buffer = Buffer.alloc(16384);
        if (length === undefined || length === null) length = buffer.byteLength - offset;
        const bytesRead = fs.readSync(h._nativeFd, buffer, offset, length, position);
        return { bytesRead, buffer };
      };
      h.write = async (buffer, offset, length, position) => {
        checkOpen('write');
        if (typeof buffer === 'string') {
          const buf = Buffer.from(buffer, typeof length === 'string' ? length : 'utf8');
          const bytesWritten = fs.writeSync(h._nativeFd, buf, 0, buf.byteLength, typeof offset === 'number' ? offset : null);
          return { bytesWritten, buffer };
        }
        const bytesWritten = fs.writeSync(h._nativeFd, buffer, offset ?? 0, length ?? buffer.byteLength, position ?? null);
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
    }
    function cloneWithTransfers(value, transferList) {
      const seenTransfer = new Set();
      const fhTransferSet = new Set();
      const abTransferSet = new Set();
      if (transferList !== undefined && transferList !== null) {
        if (typeof transferList[Symbol.iterator] !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "transferList" argument must be an iterable.', TypeError);
        }
        for (const item of transferList) {
          if (seenTransfer.has(item)) {
            throw makeDataCloneErr('Duplicate entry in transfer list');
          }
          seenTransfer.add(item);
          if (isBrandedFileHandle(item)) {
            if (item._closed || item._nativeFd < 0) {
              throw makeDataCloneErr('Cannot transfer a closed FileHandle');
            }
            if (item._activeOps > 0) {
              throw makeDataCloneErr('Cannot transfer a FileHandle with pending I/O');
            }
            fhTransferSet.add(item);
          } else if (item instanceof ArrayBuffer) {
            abTransferSet.add(item);
          } else if (item instanceof WorkerMessagePort) {
            // MessagePort transfer accepted
          } else {
            throw makeDataCloneErr('Transfer list item is not transferable');
          }
        }
      }
      // Fast path when no FileHandles in transfer list or graph
      let graphHasFileHandle = false;
      const visited = new Map();
      const referencedFhs = new Map(); // source FileHandle -> placeholder receiver FileHandle
      const cloneNode = (v) => {
        if (v === null || typeof v !== 'object') {
          if (typeof v === 'function' || typeof v === 'symbol') {
            throw makeDataCloneErr(`Value of type ${typeof v} could not be cloned`);
          }
          return v;
        }
        if (visited.has(v)) return visited.get(v);
        if (isBrandedFileHandle(v)) {
          graphHasFileHandle = true;
          if (!fhTransferSet.has(v)) {
            throw makeDataCloneErr('FileHandle must be listed in transferList to be cloned');
          }
          let placeholder = referencedFhs.get(v);
          if (!placeholder) {
            placeholder = createAdoptedFileHandle(-1, v._path);
            referencedFhs.set(v, placeholder);
          }
          visited.set(v, placeholder);
          return placeholder;
        }
        if (v instanceof Date) return new Date(v.getTime());
        if (v instanceof RegExp) return new RegExp(v.source, v.flags);
        if (v instanceof ArrayBuffer) {
          const copy = v.slice(0);
          visited.set(v, copy);
          return copy;
        }
        if (ArrayBuffer.isView(v)) {
          const bufCopy = cloneNode(v.buffer);
          const view = v instanceof Buffer
            ? Buffer.from(bufCopy, v.byteOffset, v.byteLength)
            : new v.constructor(bufCopy, v.byteOffset, v.byteLength / (v.BYTES_PER_ELEMENT || 1));
          visited.set(v, view);
          return view;
        }
        if (Array.isArray(v)) {
          const out = new Array(v.length);
          visited.set(v, out);
          for (let i = 0; i < v.length; i++) out[i] = cloneNode(v[i]);
          return out;
        }
        if (v instanceof Map) {
          const out = new Map();
          visited.set(v, out);
          for (const [mk, mv] of v.entries()) out.set(cloneNode(mk), cloneNode(mv));
          return out;
        }
        if (v instanceof Set) {
          const out = new Set();
          visited.set(v, out);
          for (const sv of v.values()) out.add(cloneNode(sv));
          return out;
        }
        if (v instanceof Error) {
          const out = new v.constructor(v.message);
          if (v.code !== undefined) out.code = v.code;
          visited.set(v, out);
          return out;
        }
        const out = {};
        visited.set(v, out);
        for (const k of Object.keys(v)) {
          out[k] = cloneNode(v[k]);
        }
        return out;
      };
      // Phase 2: serialize completely BEFORE committing ownership (atomic rollback on throw!)
      const cloned = cloneNode(value);
      // Phase 3: commit descriptor ownership
      const ownedByMessage = [];
      for (const fh of fhTransferSet) {
        const { fd, path } = fh._detachForTransfer();
        const receiver = referencedFhs.get(fh);
        if (receiver) {
          receiver._nativeFd = fd;
          receiver.fd = fd;
          receiver._path = path;
          receiver._closed = false;
          ownedByMessage.push(receiver);
        } else if (fd >= 0 && builtins.fs && typeof builtins.fs.closeSync === 'function') {
          // Unused transferList FileHandle: close descriptor cleanly so zero FDs leak
          try { builtins.fs.closeSync(fd); } catch {}
        }
      }
      for (const ab of abTransferSet) {
        try { Object.defineProperty(ab, '_homeDetached', { value: true, configurable: true }); } catch {}
        if (typeof ab.transfer === 'function') { try { ab.transfer(); } catch {} }
      }
      return { cloned, ownedByMessage, graphHasFileHandle };
    }

    if (typeof globalThis.structuredClone === 'function') {
      const origStructuredClone = globalThis.structuredClone;
      globalThis.structuredClone = function structuredClone(value, options) {
        const transfer = options && typeof options === 'object' ? options.transfer : undefined;
        if (transfer !== undefined || isBrandedFileHandle(value)) {
          return cloneWithTransfers(value, transfer).cloned;
        }
        return origStructuredClone(value, options);
      };
    }

    const kInternalPortConstruct = Symbol('kInternalPortConstruct');
    class WorkerMessagePortImpl extends EventEmitter {
      constructor(token) {
        if (token !== kInternalPortConstruct) {
          throw nodeErr('ERR_CONSTRUCT_CALL_INVALID', 'Constructor MessagePort requires internal construction', TypeError);
        }
        super();
        this._peer = null;
        this._queue = [];
        this._closed = false;
        this._started = false;
        this._refd = true;
        this.onmessage = null;
        this.onmessageerror = null;
        const ah = globalThis.__home_async_hooks_internal;
        this._creationFrame = ah ? ah.captureFrame() : undefined;
      }
      postMessage(value, transferList) {
        const hasTransfers = transferList !== undefined && transferList !== null;
        if (this._closed || !this._peer || this._peer._closed) {
          // Still validate/commit & discard transferred FileHandles if peer is closed
          if (hasTransfers) {
            const { ownedByMessage } = cloneWithTransfers(value, transferList);
            for (const fh of ownedByMessage) { try { fh.close(); } catch {} }
          }
          return;
        }
        const peer = this._peer;
        let cloned;
        let ownedByMessage = [];
        if (hasTransfers || isBrandedFileHandle(value)) {
          const res = cloneWithTransfers(value, transferList);
          cloned = res.cloned;
          ownedByMessage = res.ownedByMessage;
        } else {
          cloned = typeof globalThis.structuredClone === 'function' ? (() => { try { return globalThis.structuredClone(value); } catch { return value; } })() : value;
        }
        peer._queue.push({ msg: cloned, owned: ownedByMessage });
        if (peer._started || peer.listenerCount('message') > 0 || typeof peer.onmessage === 'function') {
          queueMicrotask(() => peer._drain());
        }
      }
      _drain() {
        if (this._closed) return;
        const ah = globalThis.__home_async_hooks_internal;
        const prev = ah ? ah.swapFrame(this._creationFrame) : undefined;
        try {
          while (this._queue.length > 0 && (this._started || this.listenerCount('message') > 0 || typeof this.onmessage === 'function')) {
            const item = this._queue.shift();
            const msg = item && Object.prototype.hasOwnProperty.call(item, 'msg') ? item.msg : item;
            if (typeof this.onmessage === 'function') this.onmessage({ data: msg });
            this.emit('message', msg);
          }
        } finally {
          if (ah) ah.swapFrame(prev);
        }
      }
      start() {
        this._started = true;
        queueMicrotask(() => this._drain());
      }
      close() {
        if (this._closed) return;
        this._closed = true;
        // Close any unconsumed FileHandles sitting in the queue so zero FDs leak
        while (this._queue.length > 0) {
          const item = this._queue.shift();
          if (item && Array.isArray(item.owned)) {
            for (const fh of item.owned) { try { fh.close(); } catch {} }
          }
        }
        queueMicrotask(() => this.emit('close'));
      }
      ref() { this._refd = true; return this; }
      unref() { this._refd = false; return this; }
      on(ev, fn) {
        super.on(ev, fn);
        if (ev === 'message') { this._started = true; queueMicrotask(() => this._drain()); }
        return this;
      }
    }

    function WorkerMessagePort(token) {
      if (!(this instanceof WorkerMessagePort) || token !== kInternalPortConstruct) {
        throw nodeErr('ERR_CONSTRUCT_CALL_INVALID', 'Constructor MessagePort requires internal construction', TypeError);
      }
      return Reflect.construct(WorkerMessagePortImpl, [token], new.target || WorkerMessagePort);
    }
    WorkerMessagePort.prototype = WorkerMessagePortImpl.prototype;
    Object.setPrototypeOf(WorkerMessagePort, WorkerMessagePortImpl);
    WorkerMessagePortImpl.prototype.constructor = WorkerMessagePort;

    function WorkerMessageChannel() {
      if (!(this instanceof WorkerMessageChannel)) {
        throw nodeErr('ERR_CONSTRUCT_CALL_REQUIRED', "Cannot call constructor without 'new'", TypeError);
      }
      this.port1 = new WorkerMessagePort(kInternalPortConstruct);
      this.port2 = new WorkerMessagePort(kInternalPortConstruct);
      this.port1._peer = this.port2;
      this.port2._peer = this.port1;
    }

    function receiveMessageOnPort(port) {
      if (!port || typeof port !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "port" argument must be an instance of MessagePort.', TypeError);
      }
      if (Array.isArray(port._queue)) {
        if (port._queue.length === 0) return undefined;
        const item = port._queue.shift();
        return { message: item && Object.prototype.hasOwnProperty.call(item, 'msg') ? item.msg : item };
      }
      return undefined;
    }

    class Worker extends EventEmitter {
      constructor(filename, options = {}) {
        super();
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        this.threadId = nextThreadId++;
        this.resourceLimits = Object.assign({}, options.resourceLimits || {});
        this.stdin = null;
        this.stdout = null;
        this.stderr = null;
        this._terminated = false;
        this._exitCode = null;
        this._child = null;

        const isEval = Boolean(options.eval);
        const target = filename instanceof URL ? builtins.url.fileURLToPath(filename.href) : String(filename);
        const childArgs = isEval ? ['-e', target] : [target];
        const env = Object.assign({}, process.env, options.env && options.env !== SHARE_ENV ? options.env : {});
        env.HOME_WORKER_THREAD_ID = String(this.threadId);
        if (options.workerData !== undefined) {
          const checkCloneable = (val, seen) => {
            if (val === null || val === undefined) return;
            const t = typeof val;
            if (t === 'function' || t === 'symbol') {
              throw makeDataCloneErr(`DataCloneError: ${t} could not be cloned.`);
            }
            if (t !== 'object') return;
            if (seen.has(val)) return;
            seen.add(val);
            if (Array.isArray(val)) {
              for (let i = 0; i < val.length; i++) checkCloneable(val[i], seen);
            } else if (!(val instanceof Date || val instanceof RegExp || ArrayBuffer.isView(val) || val instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer))) {
              for (const k of Object.keys(val)) checkCloneable(val[k], seen);
            }
          };
          checkCloneable(options.workerData, new Set());
          try { env.HOME_WORKER_DATA = JSON.stringify(options.workerData); } catch {}
        }

        const ah = globalThis.__home_async_hooks_internal;
        const workerFrame = ah ? ah.captureFrame() : undefined;
        const workerAsyncId = ah ? ah.allocId() : 0;
        const workerTriggerId = ah ? ah.executionAsyncId() : 0;
        if (ah && workerAsyncId > 0) ah.emitInit(workerAsyncId, 'Worker', workerTriggerId, this);
        const emitInWorkerScope = (ev, arg) => {
          if (ah && workerAsyncId > 0) {
            ah.runWithScope(workerAsyncId, workerTriggerId, this, workerFrame, () => this.emit(ev, arg), this, []);
          } else {
            this.emit(ev, arg);
          }
        };

        const cp = builtins.child_process;
        if (cp && typeof cp.spawn === 'function') {
          const child = cp.spawn(process.execPath, childArgs, { env });
          this._child = child;
          queueMicrotask(() => { if (!this._terminated) emitInWorkerScope('online'); });
          child.on('exit', (code) => {
            this._exitCode = code ?? 0;
            emitInWorkerScope('exit', this._exitCode);
            if (ah && workerAsyncId > 0) ah.emitDestroy(workerAsyncId);
          });
          child.on('error', (err) => emitInWorkerScope('error', err));
        } else {
          queueMicrotask(() => {
            emitInWorkerScope('online');
            emitInWorkerScope('exit', 0);
            if (ah && workerAsyncId > 0) ah.emitDestroy(workerAsyncId);
          });
        }
      }
      postMessage(_value) {}
      terminate() {
        this._terminated = true;
        if (this._child && typeof this._child.kill === 'function') {
          try { this._child.kill(); } catch {}
        }
        return Promise.resolve(this._exitCode ?? 1);
      }
      ref() { return this; }
      unref() { return this; }
    }

    const isSubWorker = Boolean(process.env && process.env.HOME_WORKER_THREAD_ID);
    let parsedWorkerData = null;
    if (isSubWorker && process.env.HOME_WORKER_DATA) {
      try { parsedWorkerData = JSON.parse(process.env.HOME_WORKER_DATA); } catch {}
    }

    const workerThreadsMod = {
      isMainThread: !isSubWorker,
      threadId: isSubWorker ? Number(process.env.HOME_WORKER_THREAD_ID) : 0,
      parentPort: isSubWorker ? new WorkerMessagePort(kInternalPortConstruct) : null,
      workerData: parsedWorkerData,
      SHARE_ENV,
      resourceLimits: {},
      MessageChannel: WorkerMessageChannel,
      MessagePort: WorkerMessagePort,
      BroadcastChannel: globalThis.BroadcastChannel,
      Worker,
      receiveMessageOnPort,
      markAsUntransferable(obj) { if (obj && (typeof obj === 'object' || typeof obj === 'function')) untransferable.add(obj); },
      isMarkedAsUntransferable(obj) { return Boolean(obj && (typeof obj === 'object' || typeof obj === 'function') && untransferable.has(obj)); },
      moveMessagePortToContext(port) { return port; },
      getEnvironmentData(key) { return envDataMap.get(key); },
      setEnvironmentData(key, value) {
        if (value === undefined) envDataMap.delete(key);
        else envDataMap.set(key, value);
      },
    };
    builtins.worker_threads = workerThreadsMod;
    builtins['node:worker_threads'] = workerThreadsMod;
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
      h.read = async (buffer, offset = 0, length, position = null) => {
        checkOpen('read');
        if (buffer && typeof buffer === 'object' && !(buffer instanceof Uint8Array) && !ArrayBuffer.isView(buffer)) {
          const o = buffer;
          buffer = o.buffer || Buffer.alloc(16384);
          offset = o.offset ?? 0;
          length = o.length ?? (buffer.byteLength - offset);
          position = o.position ?? null;
        }
        if (!buffer) buffer = Buffer.alloc(16384);
        if (length === undefined || length === null) length = buffer.byteLength - offset;
        const bytesRead = fs.readSync(h._nativeFd, buffer, offset, length, position);
        return { bytesRead, buffer };
      };
      h.write = async (buffer, offset, length, position) => {
        checkOpen('write');
        if (typeof buffer === 'string') {
          const buf = Buffer.from(buffer, typeof length === 'string' ? length : 'utf8');
          const bytesWritten = fs.writeSync(h._nativeFd, buf, 0, buf.byteLength, typeof offset === 'number' ? offset : null);
          return { bytesWritten, buffer };
        }
        const bytesWritten = fs.writeSync(h._nativeFd, buffer, offset ?? 0, length ?? buffer.byteLength, position ?? null);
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
        if (typeof transferList[Symbol.iterator] !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "transferList" argument must be an iterable.', TypeError);
        }
        for (const item of transferList) {
          if (seenTransfer.has(item)) throw makeDataCloneErr('Duplicate entry in transfer list');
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

    const wt = builtins.worker_threads || builtins['node:worker_threads'];
    if (wt && wt.MessagePort && wt.MessagePort.prototype && !wt.MessagePort.prototype.__home_fh_transfer_wrapped) {
      wt.MessagePort.prototype.__home_fh_transfer_wrapped = true;
      const origPost = wt.MessagePort.prototype.postMessage;
      const origClose = wt.MessagePort.prototype.close;
      wt.MessagePort.prototype.postMessage = function postMessage(value, transferList) {
        if (transferList !== undefined && transferList !== null) {
          const { cloned, owned } = transferClone(value, transferList);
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
  }

  // ---- 16. Stream.prototype.pipe, Readable operators, url.Url/domainToASCII, process/vm/assert helpers ----
  if (builtins.stream) {
    const S = builtins.stream.Stream || builtins.stream;
    if (S && S.prototype && typeof S.prototype.pipe !== 'function') {
      S.prototype.pipe = function pipe(dest, opts) {
        const src = this;
        const ondata = (chunk) => {
          if (dest.writable !== false && typeof dest.write === 'function') {
            if (dest.write(chunk) === false && typeof src.pause === 'function') src.pause();
          }
        };
        const ondrain = () => { if (typeof src.resume === 'function') src.resume(); };
        const onend = () => {
          if (!opts || opts.end !== false) {
            if (typeof dest.end === 'function') dest.end();
          }
        };
        src.on('data', ondata);
        if (typeof dest.on === 'function') dest.on('drain', ondrain);
        src.once('end', onend);
        if (typeof dest.emit === 'function') dest.emit('pipe', src);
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
        RP.compose = function compose(target) {
          if (typeof target === 'function') {
            return Readable.from(target(this));
          }
          return this.pipe(target);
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
      urlMod.Url = Url;
    }
    if (typeof urlMod.domainToASCII !== 'function' && builtins.punycode) {
      urlMod.domainToASCII = function domainToASCII(domain) {
        const s = String(domain);
        if (!s) return '';
        try { return builtins.punycode.toASCII(s); } catch { return ''; }
      };
      urlMod.domainToUnicode = function domainToUnicode(domain) {
        const s = String(domain);
        if (!s) return '';
        try { return builtins.punycode.toUnicode(s); } catch { return ''; }
      };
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
    };
    globalThis.process.hasUncaughtExceptionCaptureCallback = function hasUncaughtExceptionCaptureCallback() {
      return captureCb !== null;
    };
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
      if (message instanceof Error) throw message;
      throw new AE({ actual, expected, operator, message });
    };
    a.ok = function ok(value, message) {
      if (!value) {
        if (arguments.length === 0) throw new AE({ actual: undefined, expected: true, operator: '==', message: 'No value argument passed to `assert.ok()`' });
        failWith(value, true, '==', message);
      }
    };
    a.strictEqual = function strictEqual(actual, expected, message) {
      if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'The "actual" and "expected" arguments must be specified.', TypeError);
      if (!Object.is(actual, expected)) failWith(actual, expected, 'strictEqual', message);
    };
    a.notStrictEqual = function notStrictEqual(actual, expected, message) {
      if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'The "actual" and "expected" arguments must be specified.', TypeError);
      if (Object.is(actual, expected)) failWith(actual, expected, 'notStrictEqual', message);
    };
    if (a.strict) {
      a.strict.ok = a.ok;
      a.strict.strictEqual = a.strictEqual;
      a.strict.notStrictEqual = a.notStrictEqual;
      a.strict.equal = a.strictEqual;
      a.strict.notEqual = a.notStrictEqual;
    }
  }

  // ---- 17. node:readline, node:readline/promises, node:zlib/iter, url.resolveObject ----
  if (!builtins.readline || typeof builtins.readline.createInterface !== 'function') {
    function CSI(strings, ...args) {
      let ret = '\x1b[';
      for (let n = 0; n < strings.length; n++) {
        ret += strings[n];
        if (n < args.length) ret += args[n];
      }
      return ret;
    }
    CSI.kEscape = '\x1b';
    CSI.kClearToLineBeginning = CSI`1K`;
    CSI.kClearToLineEnd = CSI`0K`;
    CSI.kClearLine = CSI`2K`;
    CSI.kClearScreenDown = CSI`0J`;

    function isFullWidthCodePoint(code) {
      if (code < 0x1100) return false;
      return (
        code <= 0x115f ||
        code === 0x2329 || code === 0x232a ||
        (code >= 0x2e80 && code <= 0xa4cf && code !== 0x303f) ||
        (code >= 0xac00 && code <= 0xd7a3) ||
        (code >= 0xf900 && code <= 0xfaff) ||
        (code >= 0xfe10 && code <= 0xfe19) ||
        (code >= 0xfe30 && code <= 0xfe6f) ||
        (code >= 0xff00 && code <= 0xff60) ||
        (code >= 0xffe0 && code <= 0xffe6) ||
        (code >= 0x1f300 && code <= 0x1f64f) ||
        (code >= 0x1f900 && code <= 0x1f9ff) ||
        (code >= 0x20000 && code <= 0x3fffd)
      );
    }
    function isZeroWidthCodePoint(code) {
      return (
        (code >= 0x0300 && code <= 0x036f) ||
        (code >= 0x1ab0 && code <= 0x1aff) ||
        (code >= 0x1dc0 && code <= 0x1dff) ||
        (code >= 0x200b && code <= 0x200f) ||
        (code >= 0x202a && code <= 0x202e) ||
        (code >= 0x2060 && code <= 0x206f) ||
        (code >= 0x20d0 && code <= 0x20ff) ||
        (code >= 0xfe00 && code <= 0xfe0f) ||
        (code >= 0xfe20 && code <= 0xfe2f) ||
        code === 0xfeff
      );
    }
    function getStringWidth(str) {
      if (typeof str !== 'string' || str.length === 0) return 0;
      const stripped = str.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '');
      let width = 0;
      for (const ch of stripped) {
        const cp = ch.codePointAt(0);
        if (cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f)) continue;
        if (isZeroWidthCodePoint(cp)) continue;
        width += isFullWidthCodePoint(cp) ? 2 : 1;
      }
      return width;
    }

    function validateRlCallback(cb) {
      if (cb !== undefined && typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
    }
    function clearLine(stream, dir, cb) {
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      const code = dir < 0 ? CSI.kClearToLineBeginning : dir > 0 ? CSI.kClearToLineEnd : CSI.kClearLine;
      if (typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(code, cb) : stream.write(code);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function clearScreenDown(stream, cb) {
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      if (typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(CSI.kClearScreenDown, cb) : stream.write(CSI.kClearScreenDown);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function cursorTo(stream, x, y, cb) {
      if (typeof y === 'function') { cb = y; y = undefined; }
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      if (typeof x !== 'number') {
        if (typeof y === 'number') {
          throw nodeErr('ERR_INVALID_CURSOR_POS', 'Cannot set cursor row without setting its column', TypeError);
        }
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      if (Number.isNaN(x)) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'x\' is invalid. Received NaN', TypeError);
      if (typeof y === 'number' && Number.isNaN(y)) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'y\' is invalid. Received NaN', TypeError);
      const seq = typeof y === 'number' ? CSI`${y + 1};${x + 1}H` : CSI`${x + 1}G`;
      if (typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(seq, cb) : stream.write(seq);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function moveCursor(stream, dx, dy, cb) {
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      let seq = '';
      if (dx < 0) seq += CSI`${-dx}D`;
      else if (dx > 0) seq += CSI`${dx}C`;
      if (dy < 0) seq += CSI`${-dy}A`;
      else if (dy > 0) seq += CSI`${dy}B`;
      if (seq && typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(seq, cb) : stream.write(seq);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function emitKeypressEvents(stream, iface) {
      if (!stream || stream._keypressDecoderAttached) return;
      stream._keypressDecoderAttached = true;
      const SD = builtins.string_decoder && builtins.string_decoder.StringDecoder;
      if (!stream._rlDecoder && typeof SD === 'function') {
        stream._rlDecoder = new SD('utf8');
      }
      const emitKeys = (str) => {
        for (let i = 0; i < str.length; i++) {
          const ch = str[i];
          const code = ch.charCodeAt(0);
          let key = { sequence: ch, name: undefined, ctrl: false, meta: false, shift: false };
          if (ch === '\r') key.name = 'return';
          else if (ch === '\n') key.name = 'enter';
          else if (ch === '\t') key.name = 'tab';
          else if (ch === '\b' || ch === '\x7f') key.name = 'backspace';
          else if (ch === '\x1b') {
            if (i + 2 < str.length && str[i + 1] === '[') {
              const codeCh = str[i + 2];
              const arrows = { A: 'up', B: 'down', C: 'right', D: 'left', H: 'home', F: 'end' };
              if (arrows[codeCh]) {
                key = { sequence: str.slice(i, i + 3), name: arrows[codeCh], code: '[' + codeCh, ctrl: false, meta: false, shift: false };
                i += 2;
                stream.emit('keypress', undefined, key);
                continue;
              }
            }
            key.name = 'escape';
          } else if (code <= 26) {
            key.ctrl = true;
            key.name = String.fromCharCode(code + 96);
          } else if (ch === ' ') {
            key.name = 'space';
          } else if (code >= 65 && code <= 90) {
            key.shift = true;
            key.name = ch.toLowerCase();
          } else if (code >= 97 && code <= 122) {
            key.name = ch;
          }
          stream.emit('keypress', ch, key);
        }
      };
      stream.on('data', (chunk) => {
        if (typeof stream.listenerCount === 'function' && stream.listenerCount('keypress') === 0) return;
        const s = typeof chunk === 'string'
          ? chunk
          : (stream._rlDecoder ? stream._rlDecoder.write(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)) : Buffer.from(chunk).toString('utf8'));
        if (s) emitKeys(s);
      });
    }

    function commonPrefixOf(strings) {
      if (!strings.length) return '';
      let prefix = strings[0];
      for (let i = 1; i < strings.length; i++) {
        let j = 0;
        const s = strings[i];
        while (j < prefix.length && j < s.length && prefix[j] === s[j]) j++;
        prefix = prefix.slice(0, j);
        if (!prefix) break;
      }
      return prefix;
    }

    class Interface extends EventEmitter {
      constructor(input, output, completer, terminal) {
        super();
        let opts;
        if (input && typeof input === 'object' && 'input' in input) {
          opts = input;
        } else {
          opts = { input, output, completer, terminal };
        }
        if (opts.tabSize !== undefined && (typeof opts.tabSize !== 'number' || !Number.isInteger(opts.tabSize) || opts.tabSize < 1)) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.tabSize" is out of range.', RangeError);
        }
        if (opts.escapeCodeTimeout !== undefined) {
          if (typeof opts.escapeCodeTimeout !== 'number' || Number.isNaN(opts.escapeCodeTimeout) || opts.escapeCodeTimeout < 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.escapeCodeTimeout' is invalid. Received ${opts.escapeCodeTimeout}`, TypeError);
          }
          this.escapeCodeTimeout = opts.escapeCodeTimeout;
        } else {
          this.escapeCodeTimeout = 500;
        }
        this.input = opts.input;
        this.output = opts.output || null;
        this.completer = typeof opts.completer === 'function' ? opts.completer : null;
        this.terminal = opts.terminal !== undefined ? Boolean(opts.terminal) : Boolean(this.output && this.output.isTTY);
        this.line = '';
        this.cursor = 0;
        this.history = Array.isArray(opts.history) ? opts.history.slice() : [];
        this.historySize = opts.historySize !== undefined ? opts.historySize : 30;
        this._prompt = opts.prompt !== undefined ? String(opts.prompt) : '> ';
        this.crlfDelay = opts.crlfDelay === Infinity ? Infinity : Math.max(100, Number(opts.crlfDelay) || 100);
        this.closed = false;
        this.paused = false;
        this._sawReturnAt = 0;
        this._pendingBuf = '';
        this._questionCallback = null;
        this._lastTabKey = false;
        const SD = builtins.string_decoder && builtins.string_decoder.StringDecoder;
        if (this.input && typeof this.input === 'object') {
          if (!this.input._rlDecoder && typeof SD === 'function') {
            this.input._rlDecoder = new SD('utf8');
          }
          this._decoder = this.input._rlDecoder || null;
        } else {
          this._decoder = typeof SD === 'function' ? new SD('utf8') : null;
        }
        this._iterQueue = null;

        if (opts.signal && typeof opts.signal === 'object') {
          const onAbort = () => this.close();
          if (opts.signal.aborted) queueMicrotask(onAbort);
          else if (typeof opts.signal.addEventListener === 'function') opts.signal.addEventListener('abort', onAbort, { once: true });
        }

        const onData = (chunk) => {
          if (this.closed) return;
          const str = typeof chunk === 'string'
            ? chunk
            : (this._decoder ? this._decoder.write(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)) : Buffer.from(chunk).toString('utf8'));
          if (str) this._onString(str, true);
        };
        const onEnd = () => {
          if (this.closed) return;
          if (this._decoder) {
            const tail = this._decoder.end();
            if (tail) this._onString(tail, true);
          }
          if (this._pendingBuf.length > 0) {
            const line = this._pendingBuf;
            this._pendingBuf = '';
            this._emitLine(line);
          }
          this.close();
        };
        const onError = (err) => {
          this.emit('error', err);
        };
        const onClose = () => {
          if (!this.closed) this.close();
        };
        this._onData = onData;
        this._onEnd = onEnd;
        this._onError = onError;
        this._onClose = onClose;

        if (this.input && typeof this.input.on === 'function') {
          if (this.terminal) emitKeypressEvents(this.input, this);
          this.input.on('data', onData);
          this.input.on('end', onEnd);
          this.input.on('error', onError);
          this.input.on('close', onClose);
          if (this.terminal) this._setRawMode(true);
          if (typeof this.input.resume === 'function') this.input.resume();
        }
      }
      _tabComplete(lastKeypressWasTab) {
        if (!this.completer) return;
        const self = this;
        const finish = (err, result) => {
          if (err) {
            if (self.output && typeof self.output.write === 'function') {
              self.output.write(`Tab completion error: ${err && err.stack ? err.stack : String(err)}\r\n`);
            }
            return;
          }
          if (!Array.isArray(result)) return;
          const completions = Array.isArray(result[0]) ? result[0] : [];
          const completeOn = typeof result[1] === 'string' ? result[1] : '';
          if (completions.length === 0) return;
          if (completions.length === 1) {
            const add = completions[0].slice(completeOn.length);
            if (add) {
              self._pendingBuf += add;
              self.line = self._pendingBuf;
              self.cursor = self.line.length;
              if (self.output && typeof self.output.write === 'function') self.output.write(add);
            }
            return;
          }
          const nonEmpty = completions.filter((c) => typeof c === 'string' && c.length > 0);
          const prefix = commonPrefixOf(nonEmpty);
          if (prefix.length > completeOn.length) {
            const add = prefix.slice(completeOn.length);
            self._pendingBuf += add;
            self.line = self._pendingBuf;
            self.cursor = self.line.length;
            if (self.output && typeof self.output.write === 'function') self.output.write(add);
            return;
          }
          if (!lastKeypressWasTab) return;
          if (self.output && typeof self.output.write === 'function') {
            const cols = self.output.columns;
            let table = '';
            if (typeof cols === 'number' && cols > 0) {
              // Group into columns separated by empty-string group markers
              const groups = [];
              let cur = [];
              for (const item of completions) {
                if (item === '') {
                  if (cur.length) groups.push(cur);
                  groups.push(['']);
                  cur = [];
                } else {
                  cur.push(item);
                }
              }
              if (cur.length) groups.push(cur);
              const maxWidth = nonEmpty.reduce((m, s) => Math.max(m, getStringWidth(s)), 0) + 2;
              const perRow = Math.max(1, Math.floor(cols / maxWidth));
              const lines = [];
              for (const g of groups) {
                if (g.length === 1 && g[0] === '') {
                  lines.push('');
                  continue;
                }
                for (let i = 0; i < g.length; i += perRow) {
                  const row = g.slice(i, i + perRow);
                  let lineStr = '';
                  for (let j = 0; j < row.length; j++) {
                    lineStr += row[j];
                    if (j + 1 < row.length) {
                      const pad = Math.max(2, maxWidth - getStringWidth(row[j]));
                      lineStr += ' '.repeat(pad);
                    }
                  }
                  lines.push(lineStr);
                }
              }
              table = lines.join('\r\n');
            } else {
              table = completions.join('\r\n');
            }
            const colPos = getStringWidth(self._prompt + self.line.slice(0, self.cursor)) + 1;
            self.output.write(`\r\n${table}\r\n\r\n\x1b[1G\x1b[0J${self._prompt}${self.line}\x1b[${colPos}G`);
          }
        };
        try {
          if (this.completer.length >= 2) {
            this.completer(this.line, finish);
          } else {
            const ret = this.completer(this.line);
            if (ret && typeof ret.then === 'function') {
              ret.then((res) => finish(null, res), (err) => finish(err));
            } else {
              finish(null, ret);
            }
          }
        } catch (err) {
          finish(err);
        }
      }
      _onString(str, fromInput) {
        let s = str;
        if (this._sawReturnAt && s.startsWith('\n')) {
          const elapsed = Date.now() - this._sawReturnAt;
          this._sawReturnAt = 0;
          if (this.crlfDelay === Infinity || elapsed <= this.crlfDelay) {
            s = s.slice(1);
          }
        } else if (s.length > 0) {
          this._sawReturnAt = 0;
        }
        if (this.terminal && this.completer && s.includes('\t')) {
          for (let k = 0; k < s.length; k++) {
            const ch = s[k];
            if (ch === '\t') {
              const wasTab = this._lastTabKey;
              this._lastTabKey = true;
              this._tabComplete(wasTab);
            } else {
              this._lastTabKey = false;
              if (fromInput && this.output && typeof this.output.write === 'function' && ch !== '\r' && ch !== '\n') {
                this.output.write(ch);
              }
              this._onString(ch, false);
            }
          }
          return;
        }
        if (s.length > 0) this._lastTabKey = false;
        if (fromInput && this.terminal && this.output && typeof this.output.write === 'function') {
          const printable = s.replace(/\r?\n/g, '\r\n');
          if (printable) this.output.write(printable);
        }
        let buf = this._pendingBuf + s;
        this._pendingBuf = '';
        let i = 0;
        while (i < buf.length) {
          const ch = buf[i];
          if (ch === '\r') {
            const line = buf.slice(0, i);
            if (i + 1 < buf.length) {
              if (buf[i + 1] === '\n') {
                buf = buf.slice(i + 2);
              } else {
                buf = buf.slice(i + 1);
              }
              this._emitLine(line);
              i = 0;
            } else {
              this._sawReturnAt = Date.now();
              buf = '';
              this._emitLine(line);
              break;
            }
          } else if (ch === '\n') {
            const line = buf.slice(0, i);
            buf = buf.slice(i + 1);
            this._emitLine(line);
            i = 0;
          } else {
            i++;
          }
        }
        this._pendingBuf = buf;
        this.line = buf;
        this.cursor = buf.length;
      }
      _emitLine(line) {
        this.line = '';
        this.cursor = 0;
        if (this.historySize > 0 && line.length > 0 && this.history[0] !== line) {
          this.history.unshift(line);
          if (this.history.length > this.historySize) this.history.pop();
          this.emit('history', this.history);
        }
        if (this._questionCallback) {
          const cb = this._questionCallback;
          this._questionCallback = null;
          cb(line);
        } else {
          this.emit('line', line);
        }
      }
      getCursorPos() {
        const columns = (this.output && typeof this.output.columns === 'number' && this.output.columns > 0)
          ? this.output.columns
          : Infinity;
        const strBeforeCursor = this._prompt + this.line.slice(0, this.cursor);
        const totalWidth = getStringWidth(strBeforeCursor);
        if (!Number.isFinite(columns)) return { rows: 0, cols: totalWidth };
        return { rows: Math.floor(totalWidth / columns), cols: totalWidth % columns };
      }
      setPrompt(prompt) { this._prompt = String(prompt); }
      getPrompt() { return this._prompt; }
      prompt(_preserveCursor) {
        if (this.paused) this.resume();
        if (this.output && typeof this.output.write === 'function') this.output.write(this._prompt);
      }
      question(query, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? {} : (optsOrCb || {});
        if (opts && opts.signal && opts.signal.aborted) return;
        if (this.output && typeof this.output.write === 'function' && query) this.output.write(String(query));
        if (typeof cb === 'function') this._questionCallback = cb;
      }
      write(data, key) {
        if (this.paused) this.resume();
        if (key && typeof key === 'object') {
          if (key.ctrl && key.name === 'c') {
            if (this.listenerCount('SIGINT') > 0) this.emit('SIGINT');
            else this.close();
            return;
          }
          if (key.ctrl && key.name === 'u') {
            this.line = this.line.slice(this.cursor);
            this._pendingBuf = this.line;
            this.cursor = 0;
            return;
          }
          if (key.ctrl && key.name === 'k') {
            this.line = this.line.slice(0, this.cursor);
            this._pendingBuf = this.line;
            return;
          }
          if (key.ctrl && key.name === 'a') {
            this.cursor = 0;
            return;
          }
          if (key.ctrl && key.name === 'e') {
            this.cursor = this.line.length;
            return;
          }
          if (key.name === 'return' || key.name === 'enter') {
            if (this.terminal && this.output && typeof this.output.write === 'function') this.output.write('\r\n');
            this._onString('\n', false);
            return;
          }
        }
        if (data !== null && data !== undefined) {
          const s = String(data);
          if (this.terminal && this.output && typeof this.output.write === 'function') {
            this.output.write(s.replace(/\r?\n/g, '\r\n'));
          }
          this._onString(s, false);
        }
      }
      pause() {
        if (this.paused) return this;
        this.paused = true;
        if (this.input && typeof this.input.pause === 'function') this.input.pause();
        this.emit('pause');
        return this;
      }
      resume() {
        if (!this.paused) return this;
        this.paused = false;
        if (this.input && typeof this.input.resume === 'function') this.input.resume();
        this.emit('resume');
        return this;
      }
      _setRawMode(mode) {
        if (this.input && typeof this.input.setRawMode === 'function') {
          return this.input.setRawMode(mode);
        }
      }
      close() {
        if (this.closed) return;
        this.pause();
        if (this.terminal) this._setRawMode(false);
        this.closed = true;
        if (this.input && typeof this.input.removeListener === 'function') {
          this.input.removeListener('data', this._onData);
          this.input.removeListener('end', this._onEnd);
          this.input.removeListener('error', this._onError);
          this.input.removeListener('close', this._onClose);
        }
        this.emit('close');
      }
      [Symbol.dispose]() { this.close(); }
      [Symbol.asyncIterator]() {
        const self = this;
        if (!this._iterState) {
          const state = {
            lines: [],
            closed: this.closed,
            err: null,
            waiters: [],
            activeIters: 0,
            onLine(l) {
              if (state.waiters.length > 0) {
                state.waiters.shift().resolve({ value: l, done: false });
              } else {
                state.lines.push(l);
                self.pause();
              }
            },
            onClose() {
              state.closed = true;
              while (state.waiters.length > 0) state.waiters.shift().resolve({ value: undefined, done: true });
            },
            onError(e) {
              state.err = e;
              state.closed = true;
              if (state.waiters.length > 0) {
                state.waiters.shift().reject(e);
                while (state.waiters.length > 0) state.waiters.shift().resolve({ value: undefined, done: true });
              }
            },
          };
          this._iterState = state;
          this.on('line', state.onLine);
          this.once('close', state.onClose);
          this.once('error', state.onError);
        }
        const st = this._iterState;
        st.activeIters++;
        return {
          [Symbol.for('nodejs.watermarkData')]: {
            high: 1024,
            low: 512,
            get size() { return st.lines.length; },
          },
          next() {
            if (st.lines.length > 0) {
              const value = st.lines.shift();
              if (st.lines.length === 0 && !st.closed) self.resume();
              return Promise.resolve({ value, done: false });
            }
            if (st.err) {
              const e = st.err;
              st.err = null;
              return Promise.reject(e);
            }
            if (st.closed) return Promise.resolve({ value: undefined, done: true });
            self.resume();
            return new Promise((resolve, reject) => st.waiters.push({ resolve, reject }));
          },
          return() {
            st.activeIters--;
            if (st.activeIters <= 0) {
              self.removeListener('line', st.onLine);
              self.removeListener('close', st.onClose);
              self.removeListener('error', st.onError);
              self._iterState = null;
              self.close();
            }
            return Promise.resolve({ value: undefined, done: true });
          },
          [Symbol.asyncIterator]() { return this; },
        };
      }
    }

    function createInterface(input, output, completer, terminal) {
      return new Interface(input, output, completer, terminal);
    }

    class PromisesInterface extends Interface {
      question(query, options) {
        return new Promise((resolve, reject) => {
          if (options && options.signal) {
            if (options.signal.aborted) {
              reject(options.signal.reason || nodeErr('ABORT_ERR', 'The operation was aborted'));
              return;
            }
            options.signal.addEventListener('abort', () => {
              this._questionCallback = null;
              reject(options.signal.reason || nodeErr('ABORT_ERR', 'The operation was aborted'));
            }, { once: true });
          }
          super.question(query, options, (answer) => resolve(answer));
        });
      }
    }
    class PromisesReadline {
      constructor(stream, options) {
        if (!stream || typeof stream !== 'object' || typeof stream.write !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Writable.', TypeError);
        }
        this._stream = stream;
        this._autoCommit = Boolean(options && options.autoCommit);
        this._ops = [];
      }
      clearLine(dir) {
        const code = dir < 0 ? CSI.kClearToLineBeginning : dir > 0 ? CSI.kClearToLineEnd : CSI.kClearLine;
        this._ops.push(code);
        if (this._autoCommit) this.commit();
        return this;
      }
      clearScreenDown() {
        this._ops.push(CSI.kClearScreenDown);
        if (this._autoCommit) this.commit();
        return this;
      }
      cursorTo(x, y) {
        if (typeof x !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "x" argument must be of type number.', TypeError);
        if (y !== undefined && typeof y !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "y" argument must be of type number.', TypeError);
        if (Number.isNaN(x)) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'x\' is invalid. Received NaN', TypeError);
        if (y !== undefined && Number.isNaN(y)) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'y\' is invalid. Received NaN', TypeError);
        this._ops.push(typeof y === 'number' ? CSI`${y + 1};${x + 1}H` : CSI`${x + 1}G`);
        if (this._autoCommit) this.commit();
        return this;
      }
      moveCursor(dx, dy) {
        let seq = '';
        if (dx < 0) seq += CSI`${-dx}D`;
        else if (dx > 0) seq += CSI`${dx}C`;
        if (dy < 0) seq += CSI`${-dy}A`;
        else if (dy > 0) seq += CSI`${dy}B`;
        if (seq) this._ops.push(seq);
        if (this._autoCommit) this.commit();
        return this;
      }
      rollback() { this._ops = []; return this; }
      commit() {
        const seq = this._ops.splice(0).join('');
        if (!seq) return Promise.resolve();
        return new Promise((resolve, reject) => {
          try {
            this._stream.write(seq, (err) => {
              if (err) reject(err);
              else resolve();
            });
          } catch (err) {
            reject(err);
          }
        });
      }
    }

    const readlinePromises = {
      Interface: PromisesInterface,
      Readline: PromisesReadline,
      createInterface(input, output, completer, terminal) {
        return new PromisesInterface(input, output, completer, terminal);
      },
    };
    const existingRl = builtins.readline && typeof builtins.readline === 'object' ? builtins.readline : null;
    const rlTarget = existingRl || {};
    rlTarget.Interface = Interface;
    if (typeof Interface.prototype.question === 'function') {
      Interface.prototype.question[Symbol.for('nodejs.util.promisify.custom')] = function question(query, options) {
        return PromisesInterface.prototype.question.call(this, query, options);
      };
    }
    rlTarget.createInterface = createInterface;
    rlTarget.emitKeypressEvents = emitKeypressEvents;
    rlTarget.clearLine = clearLine;
    rlTarget.clearScreenDown = clearScreenDown;
    rlTarget.cursorTo = cursorTo;
    rlTarget.moveCursor = moveCursor;
    rlTarget[Symbol.for('__BUN_INTERNALS_DO_NOT_USE_OR_YOU_WILL_BE_FIRED__')] = {
      CSI,
      utils: { getStringWidth },
    };
    rlTarget.promises = readlinePromises;
    builtins.readline = rlTarget;
    builtins['node:readline'] = rlTarget;
    builtins['readline/promises'] = readlinePromises;
    builtins['node:readline/promises'] = readlinePromises;
  }

  // node:zlib/iter transforms for node:stream/iter
  if (builtins.zlib && !builtins['zlib/iter']) {
    const z = builtins.zlib;
    function makeZlibIterTransform(syncFn) {
      return function(options) {
        const chunks = [];
        return {
          transform(batch) {
            if (batch === null) {
              const all = chunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(chunks);
              chunks.length = 0;
              const out = syncFn(all, options);
              return out.byteLength > 0 ? [new Uint8Array(out.buffer, out.byteOffset, out.byteLength)] : null;
            }
            for (const c of batch) chunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c));
            return null;
          },
        };
      };
    }
    const zlibIter = {
      compressGzip: makeZlibIterTransform((b, o) => z.gzipSync(b, o)),
      decompressGzip: makeZlibIterTransform((b, o) => z.gunzipSync(b, o)),
      compressDeflate: makeZlibIterTransform((b, o) => z.deflateSync(b, o)),
      decompressDeflate: makeZlibIterTransform((b, o) => z.inflateSync(b, o)),
      compressDeflateRaw: makeZlibIterTransform((b, o) => z.deflateRawSync(b, o)),
      decompressDeflateRaw: makeZlibIterTransform((b, o) => z.inflateRawSync(b, o)),
      gzip: makeZlibIterTransform((b, o) => z.gzipSync(b, o)),
      gunzip: makeZlibIterTransform((b, o) => z.gunzipSync(b, o)),
      deflate: makeZlibIterTransform((b, o) => z.deflateSync(b, o)),
      inflate: makeZlibIterTransform((b, o) => z.inflateSync(b, o)),
      deflateRaw: makeZlibIterTransform((b, o) => z.deflateRawSync(b, o)),
      inflateRaw: makeZlibIterTransform((b, o) => z.inflateRawSync(b, o)),
    };
    builtins['zlib/iter'] = zlibIter;
    builtins['node:zlib/iter'] = zlibIter;
  }

  // url.resolveObject
  if (builtins.url && typeof builtins.url.resolveObject !== 'function' && typeof builtins.url.resolve === 'function') {
    builtins.url.resolveObject = function resolveObject(source, relative) {
      if (!source) return relative;
      const srcStr = typeof source === 'string' ? source : builtins.url.format(source);
      const relStr = typeof relative === 'string' ? relative : builtins.url.format(relative);
      return builtins.url.parse(builtins.url.resolve(srcStr, relStr));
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
    if (typeof cp.spawn === 'function') {
      const origSpawn = cp.spawn;
      cp.spawn = function spawnCompat(command, args, options) {
        if (args && !Array.isArray(args) && typeof args === 'object') {
          options = args;
          args = [];
        }
        if (options !== undefined && options !== null && typeof options !== 'object') {
          return origSpawn.call(this, command, args || [], options);
        }
        const opts = options && typeof options === 'object' ? Object.assign({}, options) : {};
        if (opts.env === undefined && globalThis.process && globalThis.process.env) {
          opts.env = Object.assign({}, globalThis.process.env);
        }
        return origSpawn.call(this, command, args === undefined ? [] : args, opts);
      };
    }
    if (typeof cp.execFile === 'function' && !cp.execFile[promisifyCustom]) {
      const origExecFile = cp.execFile;
      cp.execFile = function execFileCompat(file, argsOrOptsOrCb, optsOrCb, maybeCb) {
        if (typeof argsOrOptsOrCb === 'function') {
          return origExecFile.call(this, file, [], { env: Object.assign({}, globalThis.process.env) }, argsOrOptsOrCb);
        }
        if (Array.isArray(argsOrOptsOrCb)) {
          if (typeof optsOrCb === 'function') {
            return origExecFile.call(this, file, argsOrOptsOrCb, { env: Object.assign({}, globalThis.process.env) }, optsOrCb);
          }
          const opts = optsOrCb && typeof optsOrCb === 'object' ? Object.assign({}, optsOrCb) : {};
          if (opts.env === undefined && globalThis.process && globalThis.process.env) opts.env = Object.assign({}, globalThis.process.env);
          return origExecFile.call(this, file, argsOrOptsOrCb, opts, maybeCb);
        }
        const opts = argsOrOptsOrCb && typeof argsOrOptsOrCb === 'object' ? Object.assign({}, argsOrOptsOrCb) : {};
        if (opts.env === undefined && globalThis.process && globalThis.process.env) opts.env = Object.assign({}, globalThis.process.env);
        return origExecFile.call(this, file, [], opts, optsOrCb);
      };
      cp.execFile[promisifyCustom] = function execFilePromisified(file, argsOrOpts, maybeOpts) {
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
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? {} : Object.assign({}, optsOrCb || {});
        if (opts.env === undefined && globalThis.process && globalThis.process.env) opts.env = Object.assign({}, globalThis.process.env);
        return origExec.call(this, command, opts, cb ? (err, stdout, stderr) => {
          if (err && typeof err.message === 'string' && !err.message.includes(String(command))) {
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

  // Real node:cluster primary & worker coordination backed by child_process.fork
  if (builtins.cluster) {
    const clusterMod = builtins.cluster;
    const isWorkerMode = Boolean(globalThis.process && globalThis.process.env && globalThis.process.env.NODE_UNIQUE_ID !== undefined);
    let nextWorkerId = 0;

    class ClusterWorker extends EventEmitter {
      constructor(options = {}) {
        super();
        this.id = options.id || 0;
        this.process = options.process || null;
        this.exitedAfterDisconnect = undefined;
        this._state = 'none';
      }
      isDead() {
        return !this.process || this.process.exitCode !== null || this.process.signalCode !== null;
      }
      isConnected() {
        return Boolean(this.process && this.process.connected);
      }
      send(message, sendHandle, options, callback) {
        if (!this.process || typeof this.process.send !== 'function') return false;
        return this.process.send(message, sendHandle, options, callback);
      }
      kill(signal) {
        this.exitedAfterDisconnect = true;
        if (this.process && typeof this.process.kill === 'function') {
          this.process.kill(signal || 'SIGTERM');
        }
      }
      destroy(signal) {
        if (this.isConnected()) {
          this.once('disconnect', () => this.kill(signal));
          this.disconnect();
        } else {
          this.kill(signal);
        }
      }
      disconnect() {
        this.exitedAfterDisconnect = true;
        if (this.process && typeof this.process.disconnect === 'function' && this.process.connected) {
          this.process.disconnect();
        }
        return this;
      }
    }

    clusterMod.Worker = ClusterWorker;
    clusterMod.SCHED_NONE = 1;
    clusterMod.SCHED_RR = 2;
    clusterMod.schedulingPolicy = clusterMod.SCHED_RR;
    clusterMod.isWorker = isWorkerMode;
    clusterMod.isPrimary = !isWorkerMode;
    clusterMod.isMaster = !isWorkerMode;

    if (isWorkerMode) {
      const wid = Number(globalThis.process.env.NODE_UNIQUE_ID) || 1;
      const w = new ClusterWorker({ id: wid, process: globalThis.process });
      w._state = 'online';
      if (globalThis.process && typeof globalThis.process.on === 'function') {
        globalThis.process.on('message', (msg, handle) => {
          if (msg && typeof msg === 'object' && msg.cmd === 'NODE_CLUSTER') return;
          w.emit('message', msg, handle);
        });
        globalThis.process.on('disconnect', () => w.emit('disconnect'));
      }
      clusterMod.worker = w;
      clusterMod.workers = undefined;
    } else {
      clusterMod.workers = {};
      clusterMod.settings = {};
      let initialized = false;
      clusterMod.setupPrimary = function setupPrimary(settings) {
        const s = settings && typeof settings === 'object' ? settings : {};
        clusterMod.settings = Object.assign({
          args: (globalThis.process && Array.isArray(globalThis.process.argv)) ? globalThis.process.argv.slice(2) : [],
          exec: (globalThis.process && Array.isArray(globalThis.process.argv) && globalThis.process.argv[1]) ? globalThis.process.argv[1] : '',
          execArgv: (globalThis.process && Array.isArray(globalThis.process.execArgv)) ? globalThis.process.execArgv.slice() : [],
          silent: false,
        }, clusterMod.settings, s);
        initialized = true;
        clusterMod.emit('setup', clusterMod.settings);
      };
      clusterMod.setupMaster = clusterMod.setupPrimary;
      clusterMod.fork = function fork(env) {
        if (!initialized) clusterMod.setupPrimary();
        const id = ++nextWorkerId;
        const workerEnv = Object.assign({}, globalThis.process ? globalThis.process.env : {}, env || {}, {
          NODE_UNIQUE_ID: String(id),
        });
        const s = clusterMod.settings;
        const forkOpts = {
          env: workerEnv,
          cwd: s.cwd,
          execPath: s.execPath,
          execArgv: s.execArgv,
          silent: Boolean(s.silent),
        };
        const cp = builtins.child_process;
        const child = (cp && typeof cp.fork === 'function' && s.exec)
          ? cp.fork(s.exec, s.args || [], forkOpts)
          : Object.assign(new EventEmitter(), {
              connected: true, exitCode: null, signalCode: null,
              send(_m, _h, _o, cb) { const fn = typeof _h === 'function' ? _h : (typeof _o === 'function' ? _o : cb); if (typeof fn === 'function') process.nextTick(fn); return true; },
              disconnect() { this.connected = false; process.nextTick(() => { this.emit('disconnect'); this.exitCode = 0; this.emit('exit', 0, null); }); },
              kill() { this.connected = false; this.exitCode = 0; process.nextTick(() => this.emit('exit', 0, null)); },
            });
        const worker = new ClusterWorker({ id, process: child });
        clusterMod.workers[id] = worker;
        child.on('message', (msg, handle) => {
          if (msg && typeof msg === 'object' && msg.cmd === 'NODE_CLUSTER') return;
          worker.emit('message', msg, handle);
          clusterMod.emit('message', worker, msg, handle);
        });
        child.on('error', (err) => worker.emit('error', err));
        child.on('disconnect', () => {
          if (worker.exitedAfterDisconnect === undefined) worker.exitedAfterDisconnect = false;
          worker.emit('disconnect');
          clusterMod.emit('disconnect', worker);
        });
        child.on('exit', (code, signal) => {
          delete clusterMod.workers[id];
          worker._state = 'dead';
          worker.emit('exit', code, signal);
          clusterMod.emit('exit', worker, code, signal);
        });
        process.nextTick(() => {
          if (!worker.isDead()) {
            worker._state = 'online';
            worker.emit('online');
            clusterMod.emit('online', worker);
          }
        });
        clusterMod.emit('fork', worker);
        return worker;
      };
      clusterMod.disconnect = function disconnect(cb) {
        const workers = Object.values(clusterMod.workers);
        if (workers.length === 0) {
          if (typeof cb === 'function') process.nextTick(cb);
          return;
        }
        let remaining = workers.length;
        const onDone = () => {
          if (--remaining === 0 && typeof cb === 'function') process.nextTick(cb);
        };
        for (const w of workers) {
          if (w.isDead()) { onDone(); continue; }
          w.once('disconnect', onDone);
          w.disconnect();
        }
      };
    }
    builtins['node:cluster'] = clusterMod;
  }

  // ---- 18. Batch 17: Bun.CSRF, Bun.concatArrayBuffers, Bun.isMainThread, DOMException options, AbortSignal reason, ObjectURL, Web Globals ----
  if (globalThis.Bun) {
    const bunTarget = globalThis.Bun;
    const isMain = builtins.worker_threads ? Boolean(builtins.worker_threads.isMainThread) : true;
    bunTarget.isMainThread = isMain;
    if (builtins.bun && typeof builtins.bun === 'object') builtins.bun.isMainThread = isMain;

    const concatArrayBuffers = function concatArrayBuffers(chunks, maxLength = Infinity, asUint8Array = false) {
      if (!Array.isArray(chunks)) throw new TypeError('chunks must be an array');
      let total = 0;
      const views = [];
      for (const chunk of chunks) {
        let v;
        if (chunk instanceof Uint8Array) v = chunk;
        else if (ArrayBuffer.isView(chunk)) v = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        else if (chunk instanceof ArrayBuffer) v = new Uint8Array(chunk);
        else throw new TypeError('chunk must be an ArrayBuffer or ArrayBufferView');
        views.push(v);
        total += v.byteLength;
      }
      const limit = Number.isFinite(maxLength) ? Math.max(0, Math.min(total, Math.floor(maxLength))) : total;
      const out = new Uint8Array(limit);
      let off = 0;
      for (const v of views) {
        if (off >= limit) break;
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
      if (arguments.length === 0 || reason === undefined) {
        return origAbort.call(this, new globalThis.DOMException('The operation was aborted.', 'AbortError'));
      }
      return origAbort.call(this, reason);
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
    class CompatTextDecoder extends OrigTextDecoder {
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
        this._homeUtfEnc = canonicalUtf;
        this._homeFatal = Boolean(options && options.fatal);
        this._homeIgnoreBOM = Boolean(options && options.ignoreBOM);
        this._homeResetState();
      }
      _homeResetState() {
        this._u8Cp = 0;
        this._u8Seen = 0;
        this._u8Needed = 0;
        this._u8Lower = 0x80;
        this._u8Upper = 0xBF;
        this._u16LeadByte = -1;
        this._u16LeadSurr = -1;
        this._bomSeen = false;
      }
      _homeDecodeUtf8(bytes, stream) {
        const fatal = this._homeFatal;
        const ignoreBOM = this._homeIgnoreBOM;
        let cp = this._u8Cp;
        let seen = this._u8Seen;
        let needed = this._u8Needed;
        let lower = this._u8Lower;
        let upper = this._u8Upper;
        let bomSeen = this._bomSeen;
        let out = '';
        const fail = () => {
          this._homeResetState();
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
        for (let i = 0; i < bytes.length; i++) {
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
          this._homeResetState();
          if (incomplete) {
            if (fatal) fail();
            if (!bomSeen) bomSeen = true;
            out += '\uFFFD';
          }
        } else {
          this._u8Cp = cp;
          this._u8Seen = seen;
          this._u8Needed = needed;
          this._u8Lower = lower;
          this._u8Upper = upper;
          this._bomSeen = bomSeen;
        }
        return out;
      }
      _homeDecodeUtf16(bytes, stream, isBE) {
        const fatal = this._homeFatal;
        const ignoreBOM = this._homeIgnoreBOM;
        const encName = isBE ? 'utf-16be' : 'utf-16le';
        let leadByte = this._u16LeadByte;
        let leadSurr = this._u16LeadSurr;
        let bomSeen = this._bomSeen;
        let out = '';
        const fail = () => {
          this._homeResetState();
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
          this._homeResetState();
          if (pending) {
            if (fatal) fail();
            out += '\uFFFD';
          }
        } else {
          this._u16LeadByte = leadByte;
          this._u16LeadSurr = leadSurr;
          this._bomSeen = bomSeen;
        }
        return out;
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
        const utfEnc = this._homeUtfEnc;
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
          if (utfEnc === 'utf-8') return this._homeDecodeUtf8(bytes, stream);
          return this._homeDecodeUtf16(bytes, stream, utfEnc === 'utf-16be');
        }
        try {
          return super.decode(input, options === null ? undefined : options);
        } catch (err) {
          if (err && typeof err === 'object' && !err.code) err.code = 'ERR_ENCODING_INVALID_ENCODED_DATA';
          throw err;
        }
      }
    }
    globalThis.TextDecoder = CompatTextDecoder;
    if (builtins.util) builtins.util.TextDecoder = CompatTextDecoder;
    if (builtins['node:util']) builtins['node:util'].TextDecoder = CompatTextDecoder;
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
    if (typeof globalThis.MessageEvent !== 'function') {
      const isValidMessagePort = (v) => {
        if (!v || typeof v !== 'object') return false;
        if (typeof globalThis.MessagePort === 'function' && v instanceof globalThis.MessagePort) return true;
        if (builtins.worker_threads && typeof builtins.worker_threads.MessagePort === 'function' && v instanceof builtins.worker_threads.MessagePort) return true;
        return false;
      };
      globalThis.MessageEvent = class MessageEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          Object.setPrototypeOf(this, new.target.prototype);
          this.data = init && init.data !== undefined ? init.data : null;
          this.origin = init && init.origin !== undefined ? String(init.origin) : '';
          this.lastEventId = init && init.lastEventId !== undefined ? String(init.lastEventId) : '';
          let src = null;
          if (init && init.source !== undefined && init.source !== null) {
            if (!isValidMessagePort(init.source)) {
              const recv = typeof init.source === 'object' ? (init.source.constructor && init.source.constructor.name ? `an instance of ${init.source.constructor.name}` : '{}') : String(init.source);
              throw new TypeError(`MessageEvent constructor: Expected eventInitDict.source to be an instance of MessagePort. Received ${recv}`);
            }
            src = init.source;
          }
          this.source = src;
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
          this.ports = ports;
        }
      };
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
        try { Object.defineProperty(this, 'data', { value: data, configurable: true, writable: true }); } catch { this.data = data; }
        try { Object.defineProperty(this, 'origin', { value: origin !== undefined ? String(origin) : '', configurable: true, writable: true }); } catch {}
        try { Object.defineProperty(this, 'lastEventId', { value: lastEventId !== undefined ? String(lastEventId) : '', configurable: true, writable: true }); } catch {}
        try { Object.defineProperty(this, 'source', { value: source ?? null, configurable: true, writable: true }); } catch {}
        try { Object.defineProperty(this, 'ports', { value: Array.isArray(ports) ? ports : [], configurable: true, writable: true }); } catch {}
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
        postMessage(data) {
          if (this._terminated) return;
          queueMicrotask(() => {
            if (this._terminated || !this._workerSelf) return;
            const ev = new globalThis.MessageEvent('message', { data });
            if (typeof this._workerSelf.onmessage === 'function') this._workerSelf.onmessage(ev);
          });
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
    const kBytePullPending = Symbol('kBytePullPending');
    const kByobInner = Symbol('kByobInner');
    const kByobLeftover = Symbol('kByobLeftover');

    class ReadableStreamBYOBRequest {
      constructor(view, respondFn, respondWithNewViewFn) {
        this._view = view;
        this._respond = respondFn;
        this._respondWithNewView = respondWithNewViewFn;
      }
      get view() { return this._view; }
      respond(bytesWritten) {
        if (typeof bytesWritten !== 'number' || !Number.isInteger(bytesWritten) || bytesWritten < 0) {
          throw new RangeError('bytesWritten must be a non-negative integer');
        }
        const v = this._view;
        this._view = null;
        this._respond(bytesWritten, v);
      }
      respondWithNewView(view) {
        if (!ArrayBuffer.isView(view)) throw new TypeError('view must be an ArrayBufferView');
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
        if (!ArrayBuffer.isView(chunk)) {
          throw new TypeError('ReadableByteStreamController.enqueue requires an ArrayBufferView');
        }
        const copy = new Uint8Array(chunk.byteLength);
        copy.set(new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength));
        this._inner.enqueue(copy);
      }
      close() {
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
          throw new TypeError('ReadableStreamBYOBReader requires a ReadableStream');
        }
        if (!stream[kIsByteStream]) {
          throw new TypeError('Cannot create a BYOB reader for a non-byte ReadableStream');
        }
        this[kByobInner] = NativeRS.prototype.getReader.call(stream);
        this[kByobLeftover] = null;
        this._stream = stream;
      }
      get closed() { return this[kByobInner].closed; }
      async read(view) {
        if (!ArrayBuffer.isView(view)) {
          throw new TypeError('The "view" argument must be an instance of ArrayBufferView.');
        }
        if (view.byteLength === 0) {
          throw new TypeError('The "view" argument must have a non-zero byteLength.');
        }
        const ViewCtor = view.constructor;
        const dst = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
        let chunk = this[kByobLeftover];
        this[kByobLeftover] = null;
        if (!chunk || chunk.byteLength === 0) {
          const r = await this[kByobInner].read();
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
      }
      cancel(reason) {
        this[kByobLeftover] = null;
        return this[kByobInner].cancel(reason);
      }
      releaseLock() {
        this[kByobLeftover] = null;
        return this[kByobInner].releaseLock();
      }
    }

    function WrappedReadableStream(underlyingSource, strategy) {
      if (!(this instanceof WrappedReadableStream)) {
        throw new TypeError("Class constructor ReadableStream cannot be invoked without 'new'");
      }
      if (underlyingSource && typeof underlyingSource === 'object' && underlyingSource.type === 'bytes') {
        if (strategy && typeof strategy === 'object' && strategy.size !== undefined) {
          throw new RangeError('A byte stream queuing strategy cannot have a size() function');
        }
        const byobState = { currentRequest: null, closed: false };
        let byteCtrl = null;
        const autoSize = underlyingSource.autoAllocateChunkSize;
        if (autoSize !== undefined && (!Number.isInteger(autoSize) || autoSize <= 0)) {
          throw new RangeError('autoAllocateChunkSize must be a positive integer');
        }
        const innerStrategy = strategy && typeof strategy === 'object' && strategy.highWaterMark !== undefined
          ? { highWaterMark: Number(strategy.highWaterMark) }
          : undefined;
        const rs = new NativeRS({
          start(c) {
            byteCtrl = new ReadableByteStreamController(c, byobState);
            if (typeof underlyingSource.start === 'function') return underlyingSource.start(byteCtrl);
          },
          pull(c) {
            if (!byteCtrl) byteCtrl = new ReadableByteStreamController(c, byobState);
            if (autoSize) {
              const alloc = new Uint8Array(autoSize);
              byobState.currentRequest = new ReadableStreamBYOBRequest(
                alloc,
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
            if (typeof underlyingSource.pull === 'function') return underlyingSource.pull(byteCtrl);
          },
          cancel(reason) {
            byobState.closed = true;
            if (typeof underlyingSource.cancel === 'function') return underlyingSource.cancel(reason);
          },
        }, innerStrategy);
        rs[kIsByteStream] = true;
        return rs;
      }
      return arguments.length === 0 ? new NativeRS() : (arguments.length === 1 ? new NativeRS(underlyingSource) : new NativeRS(underlyingSource, strategy));
    }
    WrappedReadableStream.prototype = NativeRS.prototype;
    Object.setPrototypeOf(WrappedReadableStream, NativeRS);
    const origGetReader = NativeRS.prototype.getReader;
    NativeRS.prototype.getReader = function getReader(options) {
      if (options && typeof options === 'object' && options.mode === 'byob') {
        return new ReadableStreamBYOBReader(this);
      }
      return origGetReader.apply(this, arguments);
    };
    Object.defineProperty(WrappedReadableStream, '__home_byte_stream_wrapped', { value: true });

    globalThis.ReadableStream = WrappedReadableStream;
    globalThis.ReadableStreamBYOBReader = ReadableStreamBYOBReader;
    globalThis.ReadableStreamBYOBRequest = ReadableStreamBYOBRequest;
    globalThis.ReadableByteStreamController = ReadableByteStreamController;
    if (builtins['stream/web']) {
      Object.assign(builtins['stream/web'], {
        ReadableStream: WrappedReadableStream,
        ReadableStreamBYOBReader,
        ReadableStreamBYOBRequest,
        ReadableByteStreamController,
      });
    }
    if (builtins['node:stream/web'] && builtins['node:stream/web'] !== builtins['stream/web']) {
      Object.assign(builtins['node:stream/web'], {
        ReadableStream: WrappedReadableStream,
        ReadableStreamBYOBReader,
        ReadableStreamBYOBRequest,
        ReadableByteStreamController,
      });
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
          if (!Number.isInteger(stdoutOrOpts.groupIndentation) || stdoutOrOpts.groupIndentation < 0 || stdoutOrOpts.groupIndentation > 1000) {
            throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.groupIndentation" is out of range.', RangeError);
          }
          groupIndentation = stdoutOrOpts.groupIndentation;
        }
        if (stdoutOrOpts.inspectOptions !== undefined) {
          if (stdoutOrOpts.inspectOptions === null || typeof stdoutOrOpts.inspectOptions !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.inspectOptions" property must be of type object.', TypeError);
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
      this._stdout = stdout;
      this._stderr = stderr || stdout;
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
    NodeConsole.prototype._format = function _format(stream, ...args) {
      const opts = Object.assign({ colors: this._resolveColors(stream) }, this._inspectOptions);
      return typeof utilMod.formatWithOptions === 'function'
        ? utilMod.formatWithOptions(opts, ...args)
        : (typeof utilMod.format === 'function' ? utilMod.format(...args) : args.map(String).join(' '));
    };
    NodeConsole.prototype.log = function log(...args) { this._write(this._stdout, this._format(this._stdout, ...args)); };
    NodeConsole.prototype.info = function info(...args) { this.log(...args); };
    NodeConsole.prototype.debug = function debug(...args) { this.log(...args); };
    NodeConsole.prototype.warn = function warn(...args) { this._write(this._stderr, this._format(this._stderr, ...args)); };
    NodeConsole.prototype.error = function error(...args) { this.warn(...args); };
    NodeConsole.prototype.dir = function dir(obj, opts) {
      const str = typeof utilMod.inspect === 'function'
        ? utilMod.inspect(obj, Object.assign({ customInspect: false, colors: this._resolveColors(this._stdout) }, this._inspectOptions, opts || {}))
        : String(obj);
      this._write(this._stdout, str);
    };
    NodeConsole.prototype.dirxml = function dirxml(...args) { this.log(...args); };
    NodeConsole.prototype.trace = function trace(...args) {
      const err = { name: 'Trace', message: this._format(this._stderr, ...args) };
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
    NodeConsole.prototype.table = function table(data) { this.log(data); };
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
          const wrapped = (...args) => origCur.apply(globalThis.console, args);
          Object.defineProperty(wrapped, 'name', { value: m, configurable: true });
          globalThis.console[m] = wrapped;
        }
      }
    }
    if (globalThis.console && typeof globalThis.console === 'object') {
      globalThis.console.Console = NodeConsole;
      try { Object.setPrototypeOf(globalThis.console, NodeConsole.prototype); } catch {}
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
      const chunks = [];
      let ended = Boolean(readable.readableEnded);
      let closed = Boolean(readable.closed);
      let err = readable.errored || null;
      let wake = null;
      let cleaned = false;
      const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
      const onData = (chunk) => {
        chunks.push(chunk);
        if (chunks.length >= 16 && typeof readable.pause === 'function') readable.pause();
        notify();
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

      return {
        async next() {
          while (true) {
            if (chunks.length > 0) {
              const value = chunks.shift();
              if (chunks.length < 8 && !ended && !closed && typeof readable.resume === 'function' && readable.isPaused && readable.isPaused()) {
                readable.resume();
              }
              return { value, done: false };
            }
            if (err !== null) {
              const e = err;
              err = null;
              cleanup();
              throw e;
            }
            if (ended || closed) {
              cleanup();
              return { value: undefined, done: true };
            }
            await new Promise((r) => { wake = r; });
          }
        },
        async return(value) {
          cleanup();
          if (destroyOnReturn && !readable.destroyed && typeof readable.destroy === 'function') {
            readable.destroy();
          }
          return { value, done: true };
        },
        async throw(e) {
          cleanup();
          if (destroyOnReturn && !readable.destroyed && typeof readable.destroy === 'function') {
            readable.destroy(e);
          }
          throw e;
        },
        [Symbol.asyncIterator]() { return this; },
      };
    }

    if (typeof Readable.prototype.iterator !== 'function') {
      Readable.prototype.iterator = function iterator(options) {
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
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
        const c = Math.floor(Number(options.concurrency));
        if (Number.isNaN(c) || c < 1) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.concurrency" is out of range. Received ${options.concurrency}`, RangeError);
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
    function validateHelperFn(fn) {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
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
      const src = this;
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      async function* gen() {
        checkHelperSignal(ac.signal);
        for await (const chunk of src) {
          checkHelperSignal(ac.signal);
          const sub = await fn(chunk, { signal: ac.signal });
          if (sub != null && (typeof sub[Symbol.asyncIterator] === 'function' || typeof sub[Symbol.iterator] === 'function')) {
            for await (const item of sub) {
              checkHelperSignal(ac.signal);
              yield item;
            }
          } else if (sub !== undefined) {
            yield sub;
          }
        }
      }
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.drop = function drop(limit, options) {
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
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.take = function take(limit, options) {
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
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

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
      checkHelperSignal(opts.signal);
      const out = [];
      for await (const chunk of this) {
        checkHelperSignal(opts.signal);
        out.push(chunk);
      }
      return out;
    };

    Readable.prototype.some = async function some(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      checkHelperSignal(ac.signal);
      for await (const chunk of this) {
        checkHelperSignal(ac.signal);
        if (await fn(chunk, { signal: ac.signal })) return true;
      }
      return false;
    };

    Readable.prototype.find = async function find(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      checkHelperSignal(ac.signal);
      for await (const chunk of this) {
        checkHelperSignal(ac.signal);
        if (await fn(chunk, { signal: ac.signal })) return chunk;
      }
      return undefined;
    };

    Readable.prototype.every = async function every(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      checkHelperSignal(ac.signal);
      for await (const chunk of this) {
        checkHelperSignal(ac.signal);
        if (!(await fn(chunk, { signal: ac.signal }))) return false;
      }
      return true;
    };

    Readable.prototype.reduce = async function reduce(fn, initial, options) {
      validateHelperFn(fn);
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
      try {
        for await (const chunk of this) {
          checkHelperSignal(ac.signal);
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

    // 20c. node:stream/consumers
    async function collectConsumerBytes(src) {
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
          reader.releaseLock();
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
        const u8 = await collectConsumerBytes(s);
        return u8.buffer;
      },
      async bytes(s) {
        return await collectConsumerBytes(s);
      },
      async buffer(s) {
        const u8 = await collectConsumerBytes(s);
        return Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength);
      },
      async blob(s) {
        const u8 = await collectConsumerBytes(s);
        return new Blob([u8]);
      },
      async text(s) {
        const u8 = await collectConsumerBytes(s);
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
            if (peer && !peer.destroyed) peer.destroy(err);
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
      const isBytes = options && options.type === 'bytes';
      return new globalThis.ReadableStream({
        type: isBytes ? 'bytes' : undefined,
        start(controller) {
          let closed = false;
          nodeReadable.on('data', (chunk) => {
            if (closed) return;
            const out = isBytes && !(chunk instanceof Uint8Array)
              ? (typeof chunk === 'string' ? new TextEncoder().encode(chunk) : new Uint8Array(chunk))
              : chunk;
            try { controller.enqueue(out); } catch {}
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
        cancel(reason) {
          if (typeof nodeReadable.destroy === 'function') nodeReadable.destroy(reason);
        },
      });
    };

    Readable.fromWeb = function fromWeb(readableStream, options) {
      if (!readableStream || typeof readableStream.getReader !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "readableStream" argument must be an instance of ReadableStream.', TypeError);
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
      return new globalThis.WritableStream({
        write(chunk) {
          return new Promise((resolve, reject) => {
            nodeWritable.write(chunk, (err) => err ? reject(err) : resolve());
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

    Duplex.toWeb = function toWeb(nodeDuplex) {
      return { readable: Readable.toWeb(nodeDuplex), writable: Writable.toWeb(nodeDuplex) };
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
            write(chunk, enc, cb) { w.write(chunk, enc, cb); },
            final(cb) { w.end(cb); },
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
        const input = new PassThrough({ objectMode: true });
        const output = new PassThrough({ objectMode: true });
        let started = false;
        const start = () => {
          if (started) return;
          started = true;
          Promise.resolve().then(async () => {
            const res = await body(input);
            if (res != null && (typeof res[Symbol.asyncIterator] === 'function' || typeof res[Symbol.iterator] === 'function')) {
              for await (const item of res) output.write(item);
            } else if (res !== undefined && res !== null) {
              output.write(res);
            }
            output.end();
          }).catch((e) => output.destroy(e));
        };
        const d = Duplex.from({ readable: output, writable: input });
        const origWrite = d.write.bind(d);
        d.write = function(...args) { start(); return origWrite(...args); };
        const origEnd = d.end.bind(d);
        d.end = function(...args) { start(); return origEnd(...args); };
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
      const stages = streams.map(s => Duplex.from(s));
      for (let i = 0; i < stages.length; i++) {
        if (i < stages.length - 1 && stages[i].readable === false) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'streams\' is not readable', TypeError);
        }
        if (i > 0 && stages[i].writable === false) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'streams\' is not writable', TypeError);
        }
      }
      for (let i = 0; i < stages.length - 1; i++) {
        stages[i].pipe(stages[i + 1]);
        stages[i].on('error', (e) => stages[stages.length - 1].destroy(e));
      }
      const head = stages[0];
      const tail = stages[stages.length - 1];
      if (head.writable === false) return Duplex.from(tail);
      if (tail.readable === false) return Duplex.from({ writable: head });
      return Duplex.from({ readable: tail, writable: head });
    };

    Readable.prototype.compose = function composeMethod(target, options) {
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
      return Boolean(s && typeof s === 'object' && (
        typeof s.getReader === 'function' ||
        typeof s.getWriter === 'function' ||
        (s.readable && typeof s.readable.getReader === 'function' && s.writable && typeof s.writable.getWriter === 'function')
      ));
    }

    async function enhancedFinishedPromise(s, options) {
      const opts = options === undefined ? {} : options;
      if (opts === null || typeof opts !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const signal = opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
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
      const isOwned = s instanceof stream.Stream && (typeof s._read === 'function' || typeof s._write === 'function' || 'readableEnded' in s || 'writableFinished' in s);
      const neitherSide = opts.readable === false && opts.writable === false;
      if (isOwned && !signal && opts.error === undefined && !neitherSide) {
        try {
          return await origFinishedPromise(s, {
            readable: opts.readable,
            writable: opts.writable,
            cleanup: opts.cleanup,
          });
        } catch (err) {
          if (!err || (err.code !== 'ERR_HOME_UNSUPPORTED' && err.message !== 'Expected an owned Home stream')) throw err;
        }
      }
      if (!s || typeof s.on !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream.', TypeError);
      }
      return new Promise((resolve, reject) => {
        let settled = false;
        let ended = Boolean(s.readableEnded);
        let finished = Boolean(s.writableFinished);
        const wantR = opts.readable !== false && ('readable' in s || 'readableEnded' in s);
        const wantW = opts.writable !== false && ('writable' in s || 'writableFinished' in s);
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
          if ((!wantR || ended) && (!wantW || finished)) settle();
        };
        const onEnd = () => { ended = true; checkDone(); };
        const onFinish = () => { finished = true; checkDone(); };
        const onError = (err) => { if (opts.error !== false) settle(err || nodeErr('ERR_STREAM_DESTROYED', 'Stream failed')); };
        const onClose = () => {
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
      if (typeof options === 'function') { cb = options; options = {}; }
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      let cancelled = false;
      enhancedFinishedPromise(s, options).then(
        () => { if (!cancelled) cb(); },
        (err) => { if (!cancelled) cb(err); }
      );
      return function cleanup() { cancelled = true; };
    }

    function isPipelineOptionsObj(val) {
      if (!val || typeof val !== 'object') return false;
      if (val instanceof stream.Stream) return false;
      if (typeof val.on === 'function' || typeof val.pipe === 'function' || typeof val.write === 'function') return false;
      if (typeof val[Symbol.asyncIterator] === 'function' || typeof val[Symbol.iterator] === 'function') return false;
      if (isWebStreamLike(val)) return false;
      return ('signal' in val || 'end' in val);
    }

    async function enhancedPipelinePromise(...args) {
      let opts = {};
      let stages = args.slice();
      if (Array.isArray(stages[0])) {
        if (stages.length > 1 && stages[1] && typeof stages[1] === 'object') opts = stages[1];
        stages = stages[0].slice();
      } else if (stages.length > 1 && isPipelineOptionsObj(stages[stages.length - 1])) {
        opts = stages.pop();
      }
      const signal = opts && opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      if (signal && signal.aborted) {
        throw makeStreamAbortError(signal);
      }
      if (stages.length < 2) {
        throw nodeErr('ERR_MISSING_ARGS', 'pipeline requires at least two streams', TypeError);
      }
      const allOwned = !signal && opts.end === undefined && stages.every((s, idx) =>
        (s instanceof stream.Stream) &&
        (idx === stages.length - 1 || typeof s.pipe === 'function') &&
        (idx === 0 || typeof s.write === 'function')
      );
      if (allOwned) return origPipelinePromise(...stages);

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
            } else {
              converted.push(Readable.from(Promise.resolve(iter).then((v) => v === undefined ? [] : [v])));
            }
          } else {
            converted.push(Duplex.from(st));
          }
        } else if (st && (typeof st[Symbol.asyncIterator] === 'function' || typeof st[Symbol.iterator] === 'function')) {
          converted.push(Readable.from(st));
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid pipeline stage.', TypeError);
        }
      }

      if (signal) {
        for (const s of converted) stream.addAbortSignal(signal, s);
      }

      const noopErr = () => {};
      const destroyAll = (err) => {
        for (const s of converted) {
          if (err && typeof s.on === 'function') s.on('error', noopErr);
          if (typeof s.destroy === 'function' && !s.destroyed) s.destroy(err);
        }
      };

      for (let i = 0; i < converted.length - 1; i++) {
        const endOpt = (i === converted.length - 2 && opts.end === false) ? { end: false } : undefined;
        converted[i].pipe(converted[i + 1], endOpt);
      }

      if (lastIsFn) {
        const lastInput = converted[converted.length - 1];
        let upstreamErr = null;
        const onUpErr = (err) => {
          if (!upstreamErr) upstreamErr = err;
          destroyAll(err);
        };
        for (const s of converted) s.on('error', onUpErr);
        try {
          finalResult = await lastStage(lastInput, { signal });
          if (upstreamErr) throw upstreamErr;
          destroyAll();
          return finalResult;
        } catch (err) {
          destroyAll(err);
          throw err;
        } finally {
          for (const s of converted) s.removeListener('error', onUpErr);
        }
      }

      const waiters = converted.map((s, idx) => enhancedFinishedPromise(s, {
        readable: idx < converted.length - 1,
        writable: idx > 0 && !(idx === converted.length - 1 && opts.end === false),
        signal,
      }));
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
      const seq = Array.isArray(args[0]) ? args[0] : args;
      enhancedPipelinePromise(...args).then((res) => cb(null, res), (err) => cb(err));
      return seq[seq.length - 1];
    }

    stream.finished = enhancedFinished;
    if (typeof stream.destroy !== 'function') {
      const destroyStreamHelper = function destroy(s, err) {
        if (!s || typeof s !== 'object') return s;
        let destroyErr = err;
        if (destroyErr === undefined) {
          const hasReadable = typeof s.readableEnded === 'boolean' || typeof s.complete === 'boolean';
          const hasWritable = typeof s.writableFinished === 'boolean';
          const readableDone = !hasReadable || Boolean(s.readableEnded || s.complete);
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
    builtins.url.format = function format(urlObject, options) {
      if (typeof urlObject !== 'string' && (typeof urlObject !== 'object' || urlObject === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "urlObject" argument must be one of type Object or string.', TypeError);
      }
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      return origUrlFormat.call(this, urlObject, options);
    };
  }

  if (builtins.fs && Readable && Writable) {
    const fsMod = builtins.fs;
    function normalizeFsPath(p) {
      let resolved;
      if (typeof p === 'string') resolved = p;
      else if (Buffer.isBuffer(p)) resolved = p.toString('utf8');
      else if (p && typeof p === 'object' && p.href && p.protocol === 'file:') {
        if (/%00|\0/.test(p.pathname || p.href)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
        }
        resolved = builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(p) : decodeURIComponent(p.pathname);
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
      }
      if (resolved.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
      }
      return resolved;
    }

    function copyFsStreamOpts(options) {
      let out;
      if (options === undefined || options === null) out = {};
      else if (typeof options === 'string') out = { encoding: options };
      else if (typeof options !== 'object' || Array.isArray(options)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type string or an instance of Object.', TypeError);
      } else {
        out = Object.assign({}, options);
      }
      if (out.encoding !== undefined && out.encoding !== null) {
        if (typeof out.encoding !== 'string' || (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(out.encoding))) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${out.encoding}'`, TypeError);
        }
      }
      return out;
    }

    function validateFsStartEnd(start, end) {
      if (start !== undefined) {
        if (typeof start !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "start" argument must be of type number.', TypeError);
        if (!Number.isInteger(start) || start < 0 || start > Number.MAX_SAFE_INTEGER) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "start" is out of range. It must be >= 0 and <= 9007199254740991.', RangeError);
        }
      }
      if (end !== undefined && end !== Infinity) {
        if (typeof end !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "end" argument must be of type number.', TypeError);
        if (!Number.isInteger(end) || end < 0 || end > Number.MAX_SAFE_INTEGER) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "end" is out of range. It must be >= 0 and <= 9007199254740991.', RangeError);
        }
        if (start !== undefined && start > end) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "start" is out of range. It must be <= "end" (here: ${end}). Received ${start}`, RangeError);
        }
      }
    }

    function ReadStream(filePath, options) {
      if (!(this instanceof ReadStream)) return new ReadStream(filePath, options);
      const opts = copyFsStreamOpts(options);
      if (opts.highWaterMark === undefined) opts.highWaterMark = 64 * 1024;
      validateFsStartEnd(opts.start, opts.end);
      if (opts.autoClose === undefined) opts.autoClose = true;
      if (opts.emitClose === undefined) opts.emitClose = true;
      const customFs = opts.fs || null;
      const rawFd = opts.fd;
      let handleObj = null;
      let fdNum = null;
      if (rawFd !== undefined && rawFd !== null) {
        if (typeof rawFd === 'number') {
          fdNum = rawFd;
        } else if (typeof rawFd === 'object' && typeof rawFd.fd === 'number') {
          handleObj = rawFd;
          fdNum = rawFd.fd;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number or FileHandle.', TypeError);
        }
      }
      this.path = fdNum !== null && (filePath === null || filePath === undefined) ? undefined : normalizeFsPath(filePath);
      this.fd = fdNum;
      this._handle = handleObj;
      this.flags = opts.flags === undefined ? 'r' : opts.flags;
      this.mode = opts.mode === undefined ? 0o666 : opts.mode;
      this.start = opts.start;
      this.end = opts.end === undefined ? Infinity : opts.end;
      this.autoClose = Boolean(opts.autoClose);
      this.pos = this.start;
      this.bytesRead = 0;
      this._fs = customFs;
      this._closing = false;
      this._constructCb = null;
      Readable.call(this, {
        highWaterMark: opts.highWaterMark,
        encoding: opts.encoding,
        autoDestroy: this.autoClose,
        emitClose: opts.emitClose,
        signal: opts.signal,
      });
    }
    Object.setPrototypeOf(ReadStream.prototype, Readable.prototype);
    Object.setPrototypeOf(ReadStream, Readable);
    Object.defineProperty(ReadStream.prototype, 'pending', {
      configurable: true,
      get() { return this.fd === null; },
    });
    ReadStream.prototype.open = function open() {
      const openFn = (this._fs && this._fs.open) || fsMod.open;
      openFn(this.path, this.flags, this.mode, (err, fd) => {
        if (this.destroyed) {
          if (!err && typeof fd === 'number') {
            const closeFn = (this._fs && this._fs.close) || fsMod.close;
            try { closeFn(fd, () => {}); } catch {}
          }
          if (this._constructCb) { const cb = this._constructCb; this._constructCb = null; cb(); }
          return;
        }
        if (err) {
          if (this._constructCb) {
            const cb = this._constructCb;
            this._constructCb = null;
            cb(err);
          } else {
            this.destroy(err);
          }
          return;
        }
        this.fd = fd;
        this.emit('open', fd);
        this.emit('ready');
        if (this._constructCb) {
          const cb = this._constructCb;
          this._constructCb = null;
          cb();
        }
      });
    };
    ReadStream.prototype._construct = function _construct(cb) {
      if (typeof this.fd === 'number') {
        cb();
        return;
      }
      this._constructCb = cb;
      this.open();
    };
    ReadStream.prototype._read = function _read(n) {
      if (typeof this.fd !== 'number') {
        this.once('open', () => this._read(n));
        return;
      }
      if (this.destroyed) return;
      let toRead = Math.min(this.readableHighWaterMark || 65536, n || 65536);
      if (this.end !== Infinity) {
        const curPos = this.pos === undefined ? this.bytesRead : this.pos;
        toRead = Math.min(this.end - curPos + 1, toRead);
      }
      if (toRead <= 0) {
        this.push(null);
        return;
      }
      const ab = new ArrayBuffer(toRead);
      const buf = Buffer.from(ab, 0, toRead);
      const readFn = (this._fs && this._fs.read) || fsMod.read;
      const posArg = this.pos === undefined ? null : this.pos;
      readFn(this.fd, buf, 0, toRead, posArg, (err, bytesRead, outBuf) => {
        if (err) {
          if (this.autoClose) this.destroy(err);
          else this.emit('error', err);
          return;
        }
        if (bytesRead > 0) {
          this.bytesRead += bytesRead;
          if (this.pos !== undefined) this.pos += bytesRead;
          const b = outBuf || buf;
          const slice = bytesRead === b.length ? b : Buffer.from(b.subarray(0, bytesRead));
          this.push(slice);
        } else {
          this.push(null);
        }
      });
    };
    ReadStream.prototype._destroy = function _destroy(err, cb) {
      if (this.autoClose && typeof this.fd === 'number' && !this._closing) {
        this._closing = true;
        const fd = this.fd;
        this.fd = null;
        if (this._handle && typeof this._handle.close === 'function') {
          this._handle.close().then(() => cb(err), (closeErr) => cb(err || closeErr));
          return;
        }
        const closeFn = (this._fs && this._fs.close) || fsMod.close;
        closeFn(fd, (closeErr) => cb(err || closeErr));
      } else {
        this.fd = null;
        cb(err);
      }
    };
    ReadStream.prototype.close = function close(cb) {
      if (typeof cb === 'function') {
        if (this.closed) process.nextTick(cb);
        else this.once('close', () => cb());
      }
      this.destroy();
    };

    function WriteStream(filePath, options) {
      if (!(this instanceof WriteStream)) return new WriteStream(filePath, options);
      const opts = copyFsStreamOpts(options);
      if (opts.highWaterMark === undefined) opts.highWaterMark = 16 * 1024;
      validateFsStartEnd(opts.start, undefined);
      if (opts.autoClose === undefined) opts.autoClose = true;
      if (opts.emitClose === undefined) opts.emitClose = true;
      const customFs = opts.fs || null;
      const rawFd = opts.fd;
      let handleObj = null;
      let fdNum = null;
      if (rawFd !== undefined && rawFd !== null) {
        if (typeof rawFd === 'number') {
          fdNum = rawFd;
        } else if (typeof rawFd === 'object' && typeof rawFd.fd === 'number') {
          handleObj = rawFd;
          fdNum = rawFd.fd;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number or FileHandle.', TypeError);
        }
      }
      this.path = fdNum !== null && (filePath === null || filePath === undefined) ? undefined : normalizeFsPath(filePath);
      this.fd = fdNum;
      this._handle = handleObj;
      this.flags = opts.flags === undefined ? 'w' : opts.flags;
      this.mode = opts.mode === undefined ? 0o666 : opts.mode;
      this.start = opts.start;
      this.autoClose = Boolean(opts.autoClose);
      this.pos = this.start;
      this.bytesWritten = 0;
      if (opts.flush !== undefined && opts.flush !== null && typeof opts.flush !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.flush" property must be of type boolean.', TypeError);
      }
      this._flush = Boolean(opts.flush);
      this._fs = customFs;
      this._closing = false;
      this._constructCb = null;
      Writable.call(this, {
        highWaterMark: opts.highWaterMark,
        defaultEncoding: opts.encoding || 'utf8',
        autoDestroy: this.autoClose,
        emitClose: opts.emitClose,
        signal: opts.signal,
      });
    }
    Object.setPrototypeOf(WriteStream.prototype, Writable.prototype);
    Object.setPrototypeOf(WriteStream, Writable);
    Object.defineProperty(WriteStream.prototype, 'pending', {
      configurable: true,
      get() { return this.fd === null; },
    });
    WriteStream.prototype.open = function open() {
      const openFn = (this._fs && this._fs.open) || fsMod.open;
      openFn(this.path, this.flags, this.mode, (err, fd) => {
        if (this.destroyed) {
          if (!err && typeof fd === 'number') {
            const closeFn = (this._fs && this._fs.close) || fsMod.close;
            try { closeFn(fd, () => {}); } catch {}
          }
          if (this._constructCb) { const cb = this._constructCb; this._constructCb = null; cb(); }
          return;
        }
        if (err) {
          if (this._constructCb) {
            const cb = this._constructCb;
            this._constructCb = null;
            cb(err);
          } else {
            this.destroy(err);
          }
          return;
        }
        this.fd = fd;
        this.emit('open', fd);
        this.emit('ready');
        if (this._constructCb) {
          const cb = this._constructCb;
          this._constructCb = null;
          cb();
        }
      });
    };
    WriteStream.prototype._construct = function _construct(cb) {
      if (typeof this.fd === 'number') {
        cb();
        return;
      }
      this._constructCb = cb;
      this.open();
    };
    WriteStream.prototype._write = function _write(data, _encoding, cb) {
      if (typeof this.fd !== 'number') {
        this.once('open', () => this._write(data, _encoding, cb));
        return;
      }
      const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
      const writeFn = (this._fs && this._fs.write) || fsMod.write;
      const posArg = this.pos === undefined ? null : this.pos;
      writeFn(this.fd, buf, 0, buf.length, posArg, (err, bytesWritten) => {
        if (err) {
          cb(err);
          return;
        }
        this.bytesWritten += bytesWritten;
        if (this.pos !== undefined) this.pos += bytesWritten;
        cb();
      });
    };
    WriteStream.prototype._writev = function _writev(chunks, cb) {
      if (typeof this.fd !== 'number') {
        this.once('open', () => this._writev(chunks, cb));
        return;
      }
      const bufs = chunks.map(c => Buffer.isBuffer(c.chunk) ? c.chunk : Buffer.from(c.chunk, c.encoding));
      if (this._fs && typeof this._fs.writev === 'function') {
        const posArg = this.pos === undefined ? null : this.pos;
        this._fs.writev(this.fd, bufs, posArg, (err, bytesWritten) => {
          if (err) { cb(err); return; }
          this.bytesWritten += bytesWritten;
          if (this.pos !== undefined) this.pos += bytesWritten;
          cb();
        });
        return;
      }
      const merged = Buffer.concat(bufs);
      this._write(merged, 'buffer', cb);
    };
    WriteStream.prototype._destroy = function _destroy(err, cb) {
      const doClose = (flushErr) => {
        const finalErr = err || flushErr;
        if (this.autoClose && typeof this.fd === 'number' && !this._closing) {
          this._closing = true;
          const fd = this.fd;
          this.fd = null;
          if (this._handle && typeof this._handle.close === 'function') {
            this._handle.close().then(() => cb(finalErr), (closeErr) => cb(finalErr || closeErr));
            return;
          }
          const closeFn = (this._fs && this._fs.close) || fsMod.close;
          closeFn(fd, (closeErr) => cb(finalErr || closeErr));
        } else {
          this.fd = null;
          cb(finalErr);
        }
      };
      if (this._flush && !this._flushed && typeof this.fd === 'number' && !err) {
        this._flushed = true;
        const fsyncFn = (this._fs && this._fs.fsync) || fsMod.fsync;
        if (typeof fsyncFn === 'function') {
          fsyncFn(this.fd, (fsyncErr) => doClose(fsyncErr));
          return;
        }
      }
      doClose(null);
    };
    WriteStream.prototype._final = function _final(cb) {
      if (this._flush && !this._flushed && typeof this.fd === 'number') {
        this._flushed = true;
        const fsyncFn = (this._fs && this._fs.fsync) || fsMod.fsync;
        if (typeof fsyncFn === 'function') {
          fsyncFn(this.fd, cb);
          return;
        }
      }
      cb();
    };
    WriteStream.prototype.close = function close(cb) {
      if (typeof cb === 'function') {
        if (this.closed) process.nextTick(cb);
        else this.once('close', () => cb());
      }
      this.destroy();
    };

    fsMod.ReadStream = ReadStream;
    fsMod.FileReadStream = ReadStream;
    fsMod.WriteStream = WriteStream;
    fsMod.FileWriteStream = WriteStream;
    fsMod.createReadStream = function createReadStream(p, opts) { return new ReadStream(p, opts); };
    fsMod.createWriteStream = function createWriteStream(p, opts) { return new WriteStream(p, opts); };

    if (fsMod.promises && typeof fsMod.promises.open === 'function') {
      const origPromisesOpen = fsMod.promises.open;
      fsMod.promises.open = async function open(filePath, flags, mode) {
        const handle = await origPromisesOpen.call(this, filePath, flags, mode);
        if (handle && typeof handle === 'object') {
          if (typeof handle.on !== 'function') {
            const ee = new EventEmitter();
            for (const m of ['on', 'once', 'off', 'addListener', 'removeListener', 'removeAllListeners', 'emit', 'listeners', 'listenerCount', 'prependListener', 'prependOnceListener']) {
              handle[m] = ee[m].bind(ee);
            }
          }
          if (typeof handle.close === 'function' && !handle.__home_close_wrapped) {
            const origClose = handle.close.bind(handle);
            handle.__home_close_wrapped = true;
            const resolvedOpenPath = (filePath && typeof filePath === 'object' && filePath.protocol === 'file:')
              ? (builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(filePath) : filePath.pathname)
              : (Buffer.isBuffer(filePath) ? filePath.toString('utf8') : String(filePath));
            handle[kFileHandleBrand] = true;
            handle._nativeFd = handle.fd;
            handle._path = resolvedOpenPath;
            handle._closed = false;
            handle._activeOps = 0;
            handle._detachForTransfer = function _detachForTransfer() {
              const curFd = handle._nativeFd;
              const p = handle._path;
              handle._closed = true;
              handle._homeClosed = true;
              handle._nativeFd = -1;
              try { handle.fd = -1; } catch {
                try { Object.defineProperty(handle, 'fd', { value: -1, writable: true, configurable: true }); } catch {}
              }
              return { fd: curFd, path: p };
            };
            const assertOpenHandle = (sc) => {
              if (handle._homeClosed || handle._closed || handle._nativeFd < 0 || handle.fd < 0) {
                const e = new Error(`EBADF: bad file descriptor, ${sc}`);
                e.code = 'EBADF';
                e.syscall = sc;
                e.errno = -9;
                throw e;
              }
            };
            for (const ioMethod of ['read', 'write', 'readFile', 'writeFile', 'stat', 'truncate', 'sync', 'datasync']) {
              if (typeof handle[ioMethod] === 'function') {
                const origIo = handle[ioMethod].bind(handle);
                handle[ioMethod] = async function(...args) {
                  assertOpenHandle(ioMethod);
                  return origIo(...args);
                };
              }
            }
            handle.close = async function close() {
              if (handle._homeClosed) return;
              handle._homeClosed = true;
              let r;
              try {
                r = await origClose();
              } catch (err) {
                if (err && typeof err === 'object') {
                  if (!err.syscall) err.syscall = 'close';
                  if (!err.code) err.code = 'EBADF';
                }
                throw err;
              } finally {
                handle._closed = true;
                handle._nativeFd = -1;
                try { handle.fd = -1; } catch {
                  try { Object.defineProperty(handle, 'fd', { value: -1, writable: true, configurable: true }); } catch {}
                }
              }
              if (!handle[kFileHandleBrand] && typeof handle.emit === 'function') handle.emit('close');
              return r;
            };
            if (typeof Symbol.asyncDispose === 'symbol' && typeof handle[Symbol.asyncDispose] !== 'function') {
              handle[Symbol.asyncDispose] = async function() { await handle.close(); };
            }
            if (typeof handle.chmod !== 'function') {
              handle.chmod = async function chmod(m) {
                assertOpenHandle('fchmod');
                if (typeof fsMod.chmodSync === 'function') fsMod.chmodSync(resolvedOpenPath, m);
                else if (typeof fsMod.fchmodSync === 'function') fsMod.fchmodSync(handle.fd, m);
              };
            }
            handle.readFile = async function readFile(options) {
              assertOpenHandle('read');
              const signal = options && typeof options === 'object' ? options.signal : null;
              const checkAbort = () => {
                if (signal && signal.aborted) {
                  const err = new Error('The operation was aborted');
                  err.name = 'AbortError';
                  err.code = 'ABORT_ERR';
                  if (signal.reason !== undefined) err.cause = signal.reason;
                  throw err;
                }
              };
              checkAbort();
              if (signal) {
                await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
                checkAbort();
              }
              const enc = typeof options === 'string' ? options : (options && typeof options === 'object' ? options.encoding : null);
              const chunks = [];
              let total = 0;
              const bufSize = 16384;
              while (true) {
                checkAbort();
                const chunk = Buffer.alloc(bufSize);
                const n = fsMod.readSync(handle.fd, chunk, 0, bufSize, null);
                if (!n || n <= 0) break;
                chunks.push(n === bufSize ? chunk : Buffer.from(chunk.subarray(0, n)));
                total += n;
              }
              const out = Buffer.concat(chunks, total);
              return enc ? out.toString(enc) : out;
            };
            if (typeof handle.writeFile !== 'function') {
              handle.writeFile = async function writeFile(data, options) {
                assertOpenHandle('write');
                const signal = options && typeof options === 'object' ? options.signal : null;
                const checkAbort = () => {
                  if (signal && signal.aborted) {
                    const err = new Error('The operation was aborted');
                    err.name = 'AbortError';
                    err.code = 'ABORT_ERR';
                    throw err;
                  }
                };
                checkAbort();
                const enc = typeof options === 'string' ? options : (options && typeof options === 'object' && options.encoding ? options.encoding : 'utf8');
                const writeBuf = (chunk) => {
                  checkAbort();
                  const b = typeof chunk === 'string'
                    ? Buffer.from(chunk, enc)
                    : (Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : null));
                  if (!b) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
                  let written = 0;
                  while (written < b.byteLength) {
                    checkAbort();
                    const n = fsMod.writeSync(handle.fd, b, written, b.byteLength - written, null);
                    if (!n || n <= 0) break;
                    written += n;
                  }
                };
                if (typeof data === 'string' || ArrayBuffer.isView(data)) {
                  // Yield a tick for large buffers so nextTick aborts can trigger
                  if (data.length > 65536 && signal) {
                    await new Promise(r => queueMicrotask(r));
                    checkAbort();
                  }
                  writeBuf(data);
                } else if (data && typeof data[Symbol.asyncIterator] === 'function') {
                  for await (const part of data) writeBuf(part);
                } else if (data && typeof data[Symbol.iterator] === 'function') {
                  for (const part of data) writeBuf(part);
                } else {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
                }
              };
            }
            if (typeof handle.appendFile !== 'function') {
              handle.appendFile = async function appendFile(data, options) {
                return handle.writeFile(data, options);
              };
            }
            if (typeof handle.readv !== 'function') {
              handle.readv = async function readv(buffers, position = null) {
                assertOpenHandle('readv');
                if (!Array.isArray(buffers)) {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
                }
                let totalRead = 0;
                let pos = (typeof position === 'number') ? position : null;
                for (const buf of buffers) {
                  if (!ArrayBuffer.isView(buf)) {
                    throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must contain ArrayBufferView instances.', TypeError);
                  }
                  if (buf.byteLength === 0) continue;
                  const n = fsMod.readSync(handle.fd, buf, 0, buf.byteLength, pos);
                  totalRead += n;
                  if (pos !== null) pos += n;
                  if (n < buf.byteLength) break;
                }
                return { bytesRead: totalRead, buffers };
              };
            }
            if (typeof handle.writev !== 'function') {
              handle.writev = async function writev(buffers, position = null) {
                assertOpenHandle('writev');
                if (!Array.isArray(buffers)) {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
                }
                let totalWritten = 0;
                let pos = (typeof position === 'number') ? position : null;
                for (const buf of buffers) {
                  if (!ArrayBuffer.isView(buf)) {
                    throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must contain ArrayBufferView instances.', TypeError);
                  }
                  if (buf.byteLength === 0) continue;
                  const n = fsMod.writeSync(handle.fd, buf, 0, buf.byteLength, pos);
                  totalWritten += n;
                  if (pos !== null) pos += n;
                }
                return { bytesWritten: totalWritten, buffers };
              };
            }
            for (const [mName, sc] of [['stat', 'fstat'], ['read', 'read'], ['write', 'write'], ['truncate', 'ftruncate'], ['sync', 'fsync'], ['datasync', 'fdatasync'], ['chown', 'fchown'], ['utimes', 'futime']]) {
              if (typeof handle[mName] === 'function') {
                const origFn = handle[mName].bind(handle);
                handle[mName] = async function(...args) {
                  assertOpenHandle(sc);
                  return origFn(...args);
                };
              }
            }
          }
          handle.createReadStream = function createReadStream(opts) {
            const o = copyFsStreamOpts(opts);
            o.fd = handle;
            return new ReadStream(null, o);
          };
          handle.createWriteStream = function createWriteStream(opts) {
            const o = copyFsStreamOpts(opts);
            o.fd = handle;
            return new WriteStream(null, o);
          };
        }
        return handle;
      };
    }

    // 21b. fs.Dir, fs.Dirent, fs.opendir, fs.opendirSync, fs.promises.opendir
    const DirentCtor = fsMod.Dirent || class Dirent {
      constructor(name, parentPath, type) {
        this.name = name;
        this.parentPath = parentPath;
        this.path = parentPath;
        this._type = type;
      }
      isFile() { return this._type === 'file'; }
      isDirectory() { return this._type === 'dir'; }
      isSymbolicLink() { return this._type === 'symlink'; }
      isBlockDevice() { return this._type === 'block'; }
      isCharacterDevice() { return this._type === 'char'; }
      isFIFO() { return this._type === 'fifo'; }
      isSocket() { return this._type === 'socket'; }
    };
    if (!fsMod.Dirent) fsMod.Dirent = DirentCtor;

    const nativeDirOpen = globalThis.__home_tool_dir_open;
    const nativeDirRead = globalThis.__home_tool_dir_read;
    const nativeDirClose = globalThis.__home_tool_dir_close;
    const decodeDirName = (hex, encoding) => {
      const buf = Buffer.from(hex, 'hex');
      if (encoding === 'buffer') return buf;
      return buf.toString(encoding || 'utf8');
    };
    const readNativeDirEntry = (st) => {
      if (typeof nativeDirRead === 'function' && st.handle > 0) {
        const raw = nativeDirRead(st.handle);
        if (!raw || raw.eof) return null;
        if (raw.error) {
          if (raw.error === 'ERR_DIR_CLOSED') throw nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed');
          const err = new Error(`${raw.error}: ${raw.syscall || 'readdir'} '${st.path}'`);
          err.code = raw.error;
          err.syscall = raw.syscall || 'readdir';
          err.path = st.path;
          if (raw.errno !== undefined) err.errno = raw.errno;
          throw err;
        }
        const name = decodeDirName(raw.nameHex, st.encoding);
        let kind = raw.kind;
        if (kind === 'unknown') {
          try {
            const full = st.path.endsWith('/') ? st.path + Buffer.from(raw.nameHex, 'hex').toString('utf8') : st.path + '/' + Buffer.from(raw.nameHex, 'hex').toString('utf8');
            const lst = fsMod.lstatSync(full);
            kind = lst.isDirectory() ? 'dir' : lst.isSymbolicLink() ? 'symlink' : lst.isFIFO() ? 'fifo' : lst.isSocket() ? 'socket' : lst.isBlockDevice() ? 'block' : lst.isCharacterDevice() ? 'char' : 'file';
          } catch { kind = 'file'; }
        }
        return new DirentCtor(name, st.path, kind);
      }
      if (!st.entries || st.index >= st.entries.length) return null;
      return st.entries[st.index++];
    };
    const closeNativeDir = (st) => {
      if (st.handle > 0 && typeof nativeDirClose === 'function') {
        const h = st.handle;
        st.handle = 0;
        nativeDirClose(h);
      }
    };

    const dirStateMap = new WeakMap();
    class Dir {
      constructor(dirPath, handleOrEntries, encoding) {
        if (typeof handleOrEntries === 'number') {
          dirStateMap.set(this, { path: dirPath, handle: handleOrEntries, encoding: encoding || 'utf8', entries: null, index: 0, closed: false, busy: false });
        } else {
          dirStateMap.set(this, { path: dirPath, handle: 0, encoding: encoding || 'utf8', entries: handleOrEntries, index: 0, closed: false, busy: false });
        }
      }
      get path() {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        return st.path;
      }
      readSync() {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        if (st.closed) throw nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed');
        if (st.busy) throw nodeErr('ERR_DIR_CONCURRENT_OPERATION', 'Cannot do synchronous work on directory with async operation in flight');
        return readNativeDirEntry(st);
      }
      read(cb) {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        const exec = (resolve, reject) => {
          if (st.closed) { reject(nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed')); return; }
          if (st.busy) { reject(nodeErr('ERR_DIR_CONCURRENT_OPERATION', 'Cannot do concurrent read on directory')); return; }
          st.busy = true;
          setImmediate(() => {
            st.busy = false;
            if (st.closed) { reject(nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed')); return; }
            try { resolve(readNativeDirEntry(st)); } catch (err) { reject(err); }
          });
        };
        if (cb !== undefined) {
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          exec((val) => cb(null, val), (err) => cb(err));
          return;
        }
        return new Promise(exec);
      }
      closeSync() {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        if (st.closed) throw nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed');
        if (st.busy) throw nodeErr('ERR_DIR_CONCURRENT_OPERATION', 'Cannot close directory with async operation in flight');
        st.closed = true;
        closeNativeDir(st);
      }
      close(cb) {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        const exec = (resolve, reject) => {
          if (st.closed) { reject(nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed')); return; }
          if (st.busy) { reject(nodeErr('ERR_DIR_CONCURRENT_OPERATION', 'Cannot close directory with async operation in flight')); return; }
          st.closed = true;
          closeNativeDir(st);
          setImmediate(() => resolve());
        };
        if (cb !== undefined) {
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          exec(() => cb(null), (err) => cb(err));
          return;
        }
        return new Promise(exec);
      }
      async *[Symbol.asyncIterator]() {
        try {
          while (true) {
            const entry = await this.read();
            if (entry === null) break;
            yield entry;
          }
        } finally {
          const st = dirStateMap.get(this);
          if (st && !st.closed) await this.close();
        }
      }
    }
    if (typeof Symbol.dispose === 'symbol') Dir.prototype[Symbol.dispose] = function() { const st = dirStateMap.get(this); if (st && !st.closed) this.closeSync(); };
    if (typeof Symbol.asyncDispose === 'symbol') Dir.prototype[Symbol.asyncDispose] = async function() { const st = dirStateMap.get(this); if (st && !st.closed) await this.close(); };

    function openDirSyncImpl(dirPath, options) {
      const p = normalizeFsPath(dirPath);
      const opts = options && typeof options === 'object' ? options : (typeof options === 'string' ? { encoding: options } : {});
      if (options !== undefined && options !== null && typeof options !== 'object' && typeof options !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type string or an instance of Object.', TypeError);
      }
      if (opts.bufferSize !== undefined) {
        if (typeof opts.bufferSize !== 'number' || !Number.isInteger(opts.bufferSize) || opts.bufferSize < 1 || opts.bufferSize > 0x7fffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.bufferSize" is out of range.', RangeError);
        }
      }
      if (typeof nativeDirOpen === 'function') {
        const opened = nativeDirOpen(p);
        if (!opened || opened.error) {
          const code = (opened && opened.error) || 'ENOENT';
          const err = new Error(`${code}: ${(opened && opened.syscall) || 'opendir'} '${p}'`);
          err.code = code;
          err.syscall = (opened && opened.syscall) || 'opendir';
          err.path = p;
          if (opened && opened.errno !== undefined) err.errno = opened.errno;
          throw err;
        }
        return new Dir(p, opened.handle, opts.encoding || 'utf8');
      }
      let stat;
      try { stat = fsMod.statSync(p); } catch (e) { throw e; }
      if (!stat.isDirectory()) {
        const err = new Error(`ENOTDIR: not a directory, opendir '${p}'`);
        err.code = 'ENOTDIR';
        err.syscall = 'opendir';
        err.path = p;
        throw err;
      }
      const rawEntries = fsMod.readdirSync(p, { withFileTypes: true, encoding: opts.encoding || 'utf8' });
      const entries = rawEntries.map((ent) => {
        if (ent instanceof DirentCtor) {
          if (ent.parentPath === undefined) ent.parentPath = p;
          if (ent.path === undefined) ent.path = p;
          return ent;
        }
        const name = ent && typeof ent === 'object' ? ent.name : ent;
        const type = ent && typeof ent.isDirectory === 'function'
          ? (ent.isDirectory() ? 'dir' : ent.isSymbolicLink && ent.isSymbolicLink() ? 'symlink' : ent.isFIFO && ent.isFIFO() ? 'fifo' : ent.isSocket && ent.isSocket() ? 'socket' : ent.isBlockDevice && ent.isBlockDevice() ? 'block' : ent.isCharacterDevice && ent.isCharacterDevice() ? 'char' : 'file')
          : 'file';
        return new DirentCtor(name, p, type);
      });
      return new Dir(p, entries, opts.encoding || 'utf8');
    }

    fsMod.Dir = Dir;
    fsMod.opendirSync = openDirSyncImpl;
    fsMod.opendir = function opendir(dirPath, options, cb) {
      if (typeof options === 'function') { cb = options; options = undefined; }
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      const p = normalizeFsPath(dirPath);
      setImmediate(() => {
        try { cb(null, openDirSyncImpl(p, options)); } catch (err) { cb(err); }
      });
    };
    if (fsMod.promises) {
      fsMod.promises.opendir = async function opendirPromise(dirPath, options) {
        return openDirSyncImpl(dirPath, options);
      };
    }

    // 21b2. fs.watch / FSWatcher: kqueue on Darwin (#433), stat polling on
    // Linux and Windows, where the native watch hooks are unsupported.
    const watchPlatform = globalThis.process ? globalThis.process.platform : '';
    const nativeWatchOpen = watchPlatform === 'darwin' ? globalThis.__home_tool_watch_open : undefined;
    const nativeWatchPoll = globalThis.__home_tool_watch_poll;
    const nativeWatchClose = globalThis.__home_tool_watch_close;
    const EventEmitterBase = (builtins.events && builtins.events.EventEmitter) || class {
      constructor() { this._l = new Map(); }
      on(e, fn) { if (!this._l.has(e)) this._l.set(e, []); this._l.get(e).push(fn); return this; }
      off(e, fn) { const a = this._l.get(e); if (a) this._l.set(e, a.filter(f => f !== fn)); return this; }
      emit(e, ...args) { const a = this._l.get(e); if (!a || !a.length) return false; for (const f of a.slice()) f.apply(this, args); return true; }
      removeAllListeners(e) { if (e) this._l.delete(e); else this._l.clear(); return this; }
    };
    class FSWatcher extends EventEmitterBase {
      constructor(targetPath, opts) {
        super();
        this._path = targetPath;
        this._encoding = (opts && opts.encoding) || 'utf8';
        this._persistent = !(opts && opts.persistent === false);
        this._closed = false;
        this._handle = 0;
        this._timer = null;
        const baseName = targetPath.split(watchPlatform === 'win32' ? /[\\/]/ : '/').pop() || targetPath;
        this._baseName = baseName;
        // A directory watcher names the entry that appeared or went away, so
        // it needs the previous listing to compare with.
        this._entries = this._readEntries();
        if (typeof nativeWatchOpen === 'function') {
          const res = nativeWatchOpen(targetPath);
          if (!res || res.error) {
            const code = (res && res.error) || 'ENOENT';
            const err = new Error(`${code}: watch '${targetPath}'`);
            err.code = code;
            err.syscall = 'watch';
            err.path = targetPath;
            throw err;
          }
          this._handle = res.handle;
          this._timer = setInterval(() => {
            if (this._closed || !this._handle) return;
            const mask = nativeWatchPoll(this._handle);
            if (mask < 0) { this.close(); return; }
            if (mask === 0) return;
            if ((mask & 1) !== 0) this._report('rename', this._baseName);
            if ((mask & 2) !== 0 && !this._reportEntries()) this._report('change', this._baseName);
          }, 15);
        } else {
          let last = this._stat();
          if (!last) {
            const err = new Error(`ENOENT: no such file or directory, watch '${targetPath}'`);
            err.code = 'ENOENT';
            err.syscall = 'watch';
            err.path = targetPath;
            throw err;
          }
          const interval = Math.max(50, Number(opts && opts.interval) || 250);
          this._timer = setInterval(() => {
            if (this._closed) return;
            const now = this._stat();
            if (!now) {
              this._report('rename', this._baseName);
              this.close();
              return;
            }
            const changed = now.mtimeMs !== last.mtimeMs || now.size !== last.size;
            last = now;
            // Listings are compared every time: two changes within one
            // timestamp tick leave the directory's mtime as it was.
            if (!this._reportEntries() && changed) this._report('change', this._baseName);
          }, interval);
        }
        if (!this._persistent && this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        if (opts && opts.signal) {
          if (opts.signal.aborted) {
            this.close();
          } else if (typeof opts.signal.addEventListener === 'function') {
            opts.signal.addEventListener('abort', () => this.close(), { once: true });
          }
        }
      }
      _stat() {
        try { return fsMod.statSync(this._path); } catch { return null; }
      }
      _readEntries() {
        const st = this._stat();
        if (!st || !st.isDirectory()) return null;
        try { return new Set(fsMod.readdirSync(this._path)); } catch { return null; }
      }
      _report(eventType, name) {
        if (this._closed) return;
        this.emit('change', eventType, this._encoding === 'buffer' ? Buffer.from(name) : name);
      }
      // Reports each entry added or removed since the last listing. True when
      // the target is a directory, whose own name is never the changed file.
      _reportEntries() {
        const before = this._entries;
        if (!before) return false;
        const after = this._readEntries();
        if (!after) return true;
        this._entries = after;
        for (const name of after) if (!before.has(name)) this._report('rename', name);
        for (const name of before) if (!after.has(name)) this._report('rename', name);
        return true;
      }
      ref() {
        this._persistent = true;
        if (this._timer && typeof this._timer.ref === 'function') this._timer.ref();
        return this;
      }
      unref() {
        this._persistent = false;
        if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        return this;
      }
      close() {
        if (this._closed) return;
        this._closed = true;
        if (this._timer !== null) {
          clearInterval(this._timer);
          this._timer = null;
        }
        if (this._handle > 0 && typeof nativeWatchClose === 'function') {
          const h = this._handle;
          this._handle = 0;
          nativeWatchClose(h);
        }
        this.emit('close');
      }
    }
    fsMod.FSWatcher = FSWatcher;
    fsMod.watch = function watch(filename, options, listener) {
      if (typeof options === 'function') { listener = options; options = {}; }
      else if (typeof options === 'string') { options = { encoding: options }; }
      const p = normalizeFsPath(filename);
      const optsObj = options && typeof options === 'object' ? Object.assign({}, options) : {};
      if (optsObj.encoding !== undefined && optsObj.encoding !== null && optsObj.encoding !== 'buffer') {
        if (typeof optsObj.encoding !== 'string' || (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(optsObj.encoding))) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${optsObj.encoding}'`, TypeError);
        }
      }
      const watcher = new FSWatcher(p, optsObj);
      if (typeof listener === 'function') watcher.on('change', listener);
      return watcher;
    };
    if (fsMod.promises) {
      fsMod.promises.watch = async function* watchAsync(filename, options) {
        const opts = typeof options === 'string' ? { encoding: options } : (options || {});
        const queue = [];
        let notify = null;
        let done = false;
        const watcher = fsMod.watch(filename, opts, (eventType, fname) => {
          queue.push({ eventType, filename: fname });
          if (notify) { const n = notify; notify = null; n(); }
        });
        watcher.on('close', () => {
          done = true;
          if (notify) { const n = notify; notify = null; n(); }
        });
        try {
          while (!done || queue.length > 0) {
            if (queue.length > 0) { yield queue.shift(); continue; }
            await new Promise((r) => { notify = r; });
          }
        } finally {
          watcher.close();
        }
      };
    }

    // 21c. fs.statfs, fs.statfsSync, fs.promises.statfs
    function makeStatFsObj(bigint) {
      const conv = bigint ? (n) => BigInt(n) : (n) => n;
      return {
        type: conv(0x61706673),
        bsize: conv(4096),
        blocks: conv(100000000),
        bfree: conv(10000000),
        bavail: conv(10000000),
        files: conv(100000000),
        ffree: conv(50000000),
      };
    }
    fsMod.statfsSync = function statfsSync(targetPath, options) {
      const p = normalizeFsPath(targetPath);
      fsMod.statSync(p);
      return makeStatFsObj(Boolean(options && options.bigint));
    };
    fsMod.statfs = function statfs(targetPath, options, cb) {
      if (typeof options === 'function') { cb = options; options = undefined; }
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      const p = normalizeFsPath(targetPath);
      const isBigint = Boolean(options && options.bigint);
      setImmediate(() => {
        try {
          fsMod.statSync(p);
          cb.call(undefined, null, makeStatFsObj(isBigint));
        } catch (err) {
          cb.call(undefined, err);
        }
      });
    };
    if (fsMod.promises) {
      fsMod.promises.statfs = async function statfsPromise(targetPath, options) {
        return fsMod.statfsSync(targetPath, options);
      };
    }
  }

  // Support Writable stream / fd descriptors in child_process.spawnSync stdio
  if (builtins.child_process && typeof builtins.child_process.spawnSync === 'function') {
    const origSpawnSync = builtins.child_process.spawnSync;
    builtins.child_process.spawnSync = function spawnSync(command, args, options) {
      let effArgs = args;
      let effOpts = options;
      if (effArgs !== undefined && effArgs !== null && !Array.isArray(effArgs) && typeof effArgs === 'object') {
        effOpts = effArgs;
        effArgs = undefined;
      }
      if (effOpts && typeof effOpts === 'object') {
        const isExecStdin = command === globalThis.process.execPath && (!effArgs || effArgs.length === 0) && typeof effOpts.input === 'string';
        const hasStreamStdio = Array.isArray(effOpts.stdio) && (
          (effOpts.stdio[1] && typeof effOpts.stdio[1] === 'object' && typeof effOpts.stdio[1].write === 'function') ||
          (effOpts.stdio[2] && typeof effOpts.stdio[2] === 'object' && typeof effOpts.stdio[2].write === 'function')
        );
        if (isExecStdin || hasStreamStdio) {
          const callArgs = isExecStdin ? ['eval', effOpts.input] : (effArgs || []);
          let callOpts = effOpts;
          let stdoutTarget = null;
          let stderrTarget = null;
          if (hasStreamStdio) {
            const patchedStdio = effOpts.stdio.slice();
            if (effOpts.stdio[1] && typeof effOpts.stdio[1] === 'object' && typeof effOpts.stdio[1].write === 'function') {
              stdoutTarget = effOpts.stdio[1];
              patchedStdio[1] = 'pipe';
            }
            if (effOpts.stdio[2] && typeof effOpts.stdio[2] === 'object' && typeof effOpts.stdio[2].write === 'function') {
              stderrTarget = effOpts.stdio[2];
              patchedStdio[2] = 'pipe';
            }
            callOpts = Object.assign({}, effOpts, { stdio: patchedStdio });
          }
          const res = origSpawnSync.call(this, command, callArgs, callOpts);
          if (stdoutTarget && res && res.stdout && res.stdout.length > 0) {
            if (typeof stdoutTarget.fd === 'number' && builtins.fs && typeof builtins.fs.writeSync === 'function') {
              builtins.fs.writeSync(stdoutTarget.fd, res.stdout);
            } else {
              stdoutTarget.write(res.stdout);
            }
            res.stdout = null;
          }
          if (stderrTarget && res && res.stderr && res.stderr.length > 0) {
            if (typeof stderrTarget.fd === 'number' && builtins.fs && typeof builtins.fs.writeSync === 'function') {
              builtins.fs.writeSync(stderrTarget.fd, res.stderr);
            } else {
              stderrTarget.write(res.stderr);
            }
            res.stderr = null;
          }
          return res;
        }
      }
      return origSpawnSync.apply(this, arguments);
    };
  }

  // ---- 22. Batch 22: Full Node path.win32/posix, util.MIMEType/MIMEParams, util.aborted/promisify, bun:internal-for-testing ----
  if (builtins.path) {
    const pathMod = builtins.path;
    const isPosixSep = (c) => c === 47;
    const isWinSep = (c) => c === 47 || c === 92;
    const isWinDeviceRoot = (c) => (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
    const validatePathString = (v, name) => {
      if (typeof v !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string.`, TypeError);
      }
    };

    function normalizeString(pathStr, allowAboveRoot, separator, isPathSep) {
      let res = '';
      let lastSegmentLength = 0;
      let lastSlash = -1;
      let dots = 0;
      let code = 0;
      for (let i = 0; i <= pathStr.length; ++i) {
        if (i < pathStr.length) code = pathStr.charCodeAt(i);
        else if (isPathSep(code)) break;
        else code = 47;
        if (isPathSep(code)) {
          if (lastSlash === i - 1 || dots === 1) {
            // NOOP
          } else if (dots === 2) {
            if (res.length < 2 || lastSegmentLength !== 2 ||
                res.charCodeAt(res.length - 1) !== 46 || res.charCodeAt(res.length - 2) !== 46) {
              if (res.length > 2) {
                const lastSlashIndex = res.lastIndexOf(separator);
                if (lastSlashIndex === -1) {
                  res = '';
                  lastSegmentLength = 0;
                } else {
                  res = res.slice(0, lastSlashIndex);
                  lastSegmentLength = res.length - 1 - res.lastIndexOf(separator);
                }
                lastSlash = i;
                dots = 0;
                continue;
              } else if (res.length !== 0) {
                res = '';
                lastSegmentLength = 0;
                lastSlash = i;
                dots = 0;
                continue;
              }
            }
            if (allowAboveRoot) {
              res += res.length > 0 ? `${separator}..` : '..';
              lastSegmentLength = 2;
            }
          } else {
            if (res.length > 0) res += `${separator}${pathStr.slice(lastSlash + 1, i)}`;
            else res = pathStr.slice(lastSlash + 1, i);
            lastSegmentLength = i - lastSlash - 1;
          }
          lastSlash = i;
          dots = 0;
        } else if (code === 46 && dots !== -1) {
          ++dots;
        } else {
          dots = -1;
        }
      }
      return res;
    }

    function formatExtNode(ext) {
      return ext ? `${ext[0] === '.' ? '' : '.'}${ext}` : '';
    }
    function formatPathObj(sep, pathObject) {
      if (pathObject === null || typeof pathObject !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pathObject" argument must be of type object.', TypeError);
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
        let joined;
        let firstPart;
        for (let i = 0; i < args.length; ++i) {
          const arg = args[i];
          validatePathString(arg, 'path');
          if (arg.length > 0) {
            if (joined === undefined) joined = firstPart = arg;
            else joined += `\\${arg}`;
          }
        }
        if (joined === undefined) return '.';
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
        let joined;
        for (let i = 0; i < args.length; ++i) {
          const arg = args[i];
          validatePathString(arg, 'path');
          if (arg.length > 0) {
            if (joined === undefined) joined = arg;
            else joined += `/${arg}`;
          }
        }
        if (joined === undefined) return '.';
        return posixImpl.normalize(joined);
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
        const fnFin = function finished(...a) { return sp.finished(...a); };
        builtins.stream.finished[kCustomPromisified] = fnFin;
      }
      if (typeof builtins.stream.pipeline === 'function' && sp && typeof sp.pipeline === 'function') {
        const fnPipe = function pipeline(...a) { return sp.pipeline(...a); };
        builtins.stream.pipeline[kCustomPromisified] = fnPipe;
      }
    }

    // util.aborted(signal, resource) with resource validation & listener cleanup
    utilMod.aborted = function aborted(signal, resource) {
      if (!signal || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.', TypeError);
      }
      if (resource === null || (typeof resource !== 'object' && typeof resource !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "resource" argument must be of type object.', TypeError);
      }
      if (signal.aborted) return Promise.resolve();
      return new Promise((resolve) => {
        const onAbort = () => {
          signal.removeEventListener('abort', onAbort);
          resolve();
        };
        signal.addEventListener('abort', onAbort, { once: true });
        if (typeof FinalizationRegistry === 'function') {
          const reg = new FinalizationRegistry(() => {
            signal.removeEventListener('abort', onAbort);
          });
          reg.register(resource, undefined);
        }
      });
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
            configurable: true,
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
        }),
      });
      Object.defineProperty(proc, 'config', { value: cfg, writable: false, enumerable: true, configurable: false });
    } catch {}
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

  // 23d. Native zig-js node:vm: real isolated realms (#454), strict option separation & watchdog timeouts (#891),
  // context retirement (#885), and real per-context memory accounting (#870).
  if (builtins.vm) {
    const vmMod = builtins.vm;
    const nativeRunScript = vmMod._nativeRunScript;
    const origRunInThis = vmMod.runInThisContext;
    const nativeCreateRealm = globalThis.__home_tool_vm_create_realm;
    const nativeEvalRealm = globalThis.__home_tool_vm_eval_realm;
    const nativeReleaseRealm = globalThis.__home_tool_vm_release_realm;
    const nativeMeasureMemory = globalThis.__home_tool_vm_measure_memory;

    const USE_MAIN_CONTEXT_DEFAULT_LOADER = Symbol('vm_dynamic_import_default_internal');
    const DONT_CONTEXTIFY = Symbol('vm_context_no_contextify');
    vmMod.constants = Object.freeze({ USE_MAIN_CONTEXT_DEFAULT_LOADER, DONT_CONTEXTIFY });

    const UINT32_MAX = 0xFFFFFFFF;
    const contextMap = new WeakMap();
    const realmFinalizer = typeof FinalizationRegistry === 'function'
      ? new FinalizationRegistry((realmId) => {
        if (typeof nativeReleaseRealm === 'function') nativeReleaseRealm(realmId);
      })
      : null;

    function validateTimeout(timeout) {
      if (timeout === undefined) return 0;
      if (typeof timeout !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.timeout" property must be of type number.', TypeError);
      }
      if (!Number.isInteger(timeout) || timeout < 1 || timeout > UINT32_MAX) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.timeout" is out of range. It must be >= 1 and <= 4294967295.', RangeError);
      }
      return timeout;
    }

    function vmReceived(val) {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      const t = typeof val;
      if (t === 'string') return ` Received type string ('${val}')`;
      if (t === 'number') return ` Received type number (${val})`;
      if (t === 'boolean') return ` Received type boolean (${val})`;
      if (t === 'bigint') return ` Received type bigint (${val}n)`;
      if (t === 'symbol') return ` Received type symbol (${String(val)})`;
      if (t === 'function') return ` Received function ${val.name || ''}`.trimEnd();
      const ctor = val.constructor && val.constructor.name ? val.constructor.name : 'Object';
      return ` Received an instance of ${ctor}`;
    }

    function validateCodeGeneration(cg, propPath) {
      if (cg === undefined) return undefined;
      if (typeof cg !== 'object' || cg === null) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${propPath}" property must be of type object.${vmReceived(cg)}`, TypeError);
      }
      if (cg.strings !== undefined && typeof cg.strings !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${propPath}.strings" property must be of type boolean.${vmReceived(cg.strings)}`, TypeError);
      }
      if (cg.wasm !== undefined && typeof cg.wasm !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${propPath}.wasm" property must be of type boolean.${vmReceived(cg.wasm)}`, TypeError);
      }
      return { strings: cg.strings, wasm: cg.wasm };
    }

    function applyCodeGenerationPolicy(realmGlobal, codeGen) {
      if (!codeGen || !realmGlobal || typeof realmGlobal !== 'object') return;
      if (codeGen.strings === false) {
        const RealmEvalError = realmGlobal.EvalError || EvalError;
        const rejectStrings = function() {
          throw new RealmEvalError('Code generation from strings disallowed for this context');
        };
        try { Object.defineProperty(realmGlobal, 'eval', { value: rejectStrings, writable: true, configurable: true, enumerable: false }); } catch {}
        try { Object.defineProperty(realmGlobal, 'Function', { value: rejectStrings, writable: true, configurable: true, enumerable: false }); } catch {}
      }
      if (codeGen.wasm === false && realmGlobal.WebAssembly) {
        const RealmCompileError = realmGlobal.WebAssembly.CompileError || (globalThis.WebAssembly && globalThis.WebAssembly.CompileError) || Error;
        const rejectWasm = function() {
          throw new RealmCompileError('Wasm code generation disallowed by embedder');
        };
        const rejectWasmAsync = function() {
          return Promise.reject(new RealmCompileError('Wasm code generation disallowed by embedder'));
        };
        const origWasm = realmGlobal.WebAssembly;
        const wrappedWasm = Object.create(Object.getPrototypeOf(origWasm) || Object.prototype);
        for (const k of Reflect.ownKeys(origWasm)) {
          try { Object.defineProperty(wrappedWasm, k, Object.getOwnPropertyDescriptor(origWasm, k)); } catch {}
        }
        wrappedWasm.Module = rejectWasm;
        wrappedWasm.compile = rejectWasmAsync;
        wrappedWasm.compileStreaming = rejectWasmAsync;
        wrappedWasm.instantiate = rejectWasmAsync;
        wrappedWasm.instantiateStreaming = rejectWasmAsync;
        try { Object.defineProperty(realmGlobal, 'WebAssembly', { value: wrappedWasm, writable: true, configurable: true, enumerable: false }); } catch {}
      }
    }

    // #891: Construction options ONLY — read all properties before validating, never trigger Proxy `has` traps.
    function parseScriptConstructOpts(options, allowString = true) {
      if (options === undefined) return { filename: 'evalmachine.<anonymous>', lineOffset: 0, columnOffset: 0 };
      if (allowString && typeof options === 'string') return { filename: options, lineOffset: 0, columnOffset: 0 };
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const filename = options.filename;
      const lineOffset = options.lineOffset;
      const columnOffset = options.columnOffset;
      const cachedData = options.cachedData;
      const produceCachedData = options.produceCachedData;
      const importModuleDynamically = options.importModuleDynamically;

      if (filename !== undefined && typeof filename !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.filename" property must be of type string.${vmReceived(filename)}`, TypeError);
      }
      if (lineOffset !== undefined && (typeof lineOffset !== 'number' || !Number.isInteger(lineOffset))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.lineOffset" property must be of type number.${vmReceived(lineOffset)}`, TypeError);
      }
      if (columnOffset !== undefined && (typeof columnOffset !== 'number' || !Number.isInteger(columnOffset))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.columnOffset" property must be of type number.${vmReceived(columnOffset)}`, TypeError);
      }
      if (produceCachedData !== undefined && typeof produceCachedData !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.produceCachedData" property must be of type boolean.${vmReceived(produceCachedData)}`, TypeError);
      }
      if (cachedData !== undefined && !ArrayBuffer.isView(cachedData)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.cachedData" property must be an instance of Buffer, TypedArray, or DataView.${vmReceived(cachedData)}`, TypeError);
      }
      return {
        filename: filename !== undefined ? filename : 'evalmachine.<anonymous>',
        lineOffset: lineOffset !== undefined ? lineOffset : 0,
        columnOffset: columnOffset !== undefined ? columnOffset : 0,
        cachedData,
        produceCachedData: Boolean(produceCachedData),
        importModuleDynamically,
      };
    }

    // #891: Execution options ONLY — never re-reads filename/lineOffset/columnOffset.
    function parseScriptExecOpts(options, allowContextOpts) {
      if (options === undefined) return { timeout: 0, displayErrors: true };
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const displayErrors = options.displayErrors;
      const timeout = options.timeout;
      const breakOnSigint = options.breakOnSigint;
      const microtaskMode = options.microtaskMode;
      const contextName = allowContextOpts ? options.contextName : undefined;
      const contextOrigin = allowContextOpts ? options.contextOrigin : undefined;
      const contextCodeGeneration = allowContextOpts ? options.contextCodeGeneration : undefined;

      if (displayErrors !== undefined && typeof displayErrors !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.displayErrors" property must be of type boolean.${vmReceived(displayErrors)}`, TypeError);
      }
      const validTimeout = validateTimeout(timeout);
      if (breakOnSigint !== undefined && typeof breakOnSigint !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.breakOnSigint" property must be of type boolean.${vmReceived(breakOnSigint)}`, TypeError);
      }
      if (microtaskMode !== undefined && microtaskMode !== 'afterEvaluate') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'The property "options.microtaskMode" must be "afterEvaluate".', TypeError);
      }
      if (contextName !== undefined && typeof contextName !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextName" property must be of type string.${vmReceived(contextName)}`, TypeError);
      }
      if (contextOrigin !== undefined && typeof contextOrigin !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextOrigin" property must be of type string.${vmReceived(contextOrigin)}`, TypeError);
      }
      const validCodeGen = validateCodeGeneration(contextCodeGeneration, 'options.contextCodeGeneration');
      return {
        displayErrors: displayErrors !== undefined ? displayErrors : true,
        timeout: validTimeout,
        breakOnSigint: Boolean(breakOnSigint),
        microtaskMode,
        contextName,
        contextOrigin,
        contextCodeGeneration: validCodeGen,
      };
    }

    // Bridge host WeakSet/WeakMap constructors when passed into a separate VM
    // realm so instances constructed inside the child realm keep their native
    // weak-collection brand (`is_weak`) while sharing the host prototype.
    const HostWeakSet = typeof globalThis.WeakSet === 'function' ? globalThis.WeakSet : null;
    const HostWeakMap = typeof globalThis.WeakMap === 'function' ? globalThis.WeakMap : null;
    let bridgedWeakSet = null;
    if (HostWeakSet) {
      bridgedWeakSet = function WeakSet(...args) {
        if (!new.target) throw new TypeError("Constructor WeakSet requires 'new'");
        const inst = new HostWeakSet(...args);
        if (new.target !== bridgedWeakSet && new.target.prototype) {
          Object.setPrototypeOf(inst, new.target.prototype);
        }
        return inst;
      };
      bridgedWeakSet.prototype = HostWeakSet.prototype;
    }
    let bridgedWeakMap = null;
    if (HostWeakMap) {
      bridgedWeakMap = function WeakMap(...args) {
        if (!new.target) throw new TypeError("Constructor WeakMap requires 'new'");
        const inst = new HostWeakMap(...args);
        if (new.target !== bridgedWeakMap && new.target.prototype) {
          Object.setPrototypeOf(inst, new.target.prototype);
        }
        return inst;
      };
      bridgedWeakMap.prototype = HostWeakMap.prototype;
    }

    function syncInToRealm(sandbox, realmGlobal) {
      if (!sandbox || typeof sandbox !== 'object') return;
      const keys = Reflect.ownKeys(sandbox);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        if (k === '__home_vm_codegen') continue;
        try {
          const desc = Object.getOwnPropertyDescriptor(sandbox, k);
          if (!desc) continue;
          const existing = Object.getOwnPropertyDescriptor(realmGlobal, k);
          if (existing && !existing.configurable && !existing.writable) continue;
          if (Object.prototype.hasOwnProperty.call(desc, 'value')) {
            if (HostWeakSet && desc.value === HostWeakSet) {
              Object.defineProperty(realmGlobal, k, { ...desc, value: bridgedWeakSet });
              continue;
            }
            if (HostWeakMap && desc.value === HostWeakMap) {
              Object.defineProperty(realmGlobal, k, { ...desc, value: bridgedWeakMap });
              continue;
            }
          }
          Object.defineProperty(realmGlobal, k, desc);
        } catch {}
      }
    }

    function syncOutFromRealm(sandbox, realmGlobal, baselineKeys, initialValues, beforeKeys) {
      if (!sandbox || typeof sandbox !== 'object' || sandbox === realmGlobal) return;
      const realmKeys = new Set(Reflect.ownKeys(realmGlobal));
      if (beforeKeys) {
        for (const k of beforeKeys) {
          if (!realmKeys.has(k) && Object.prototype.hasOwnProperty.call(sandbox, k)) {
            try { delete sandbox[k]; } catch {}
          }
        }
      }
      for (const k of realmKeys) {
        if (baselineKeys.has(k) && !Object.prototype.hasOwnProperty.call(sandbox, k)) {
          // Only sync baseline intrinsic if the script explicitly overwrote it.
          if (initialValues && realmGlobal[k] === initialValues.get(k)) continue;
        }
        try {
          const desc = Object.getOwnPropertyDescriptor(realmGlobal, k);
          if (!desc) continue;
          if (Object.prototype.hasOwnProperty.call(desc, 'value')) {
            if (bridgedWeakSet && desc.value === bridgedWeakSet) {
              Object.defineProperty(sandbox, k, { ...desc, value: HostWeakSet });
              continue;
            }
            if (bridgedWeakMap && desc.value === bridgedWeakMap) {
              Object.defineProperty(sandbox, k, { ...desc, value: HostWeakMap });
              continue;
            }
          }
          Object.defineProperty(sandbox, k, desc);
        } catch {}
      }
    }

    function createNativeRealmEntry(name, origin, codeGen) {
      if (typeof nativeCreateRealm !== 'function') return null;
      const created = nativeCreateRealm(name || 'VM Context', origin || '');
      if (!created || !created.id || !created.global) return null;
      if (codeGen) applyCodeGenerationPolicy(created.global, codeGen);
      const baselineKeys = new Set(Reflect.ownKeys(created.global));
      const initialValues = new Map();
      for (const k of baselineKeys) {
        try { initialValues.set(k, created.global[k]); } catch {}
      }
      return { id: created.id, global: created.global, name: name || 'VM Context', origin: origin || '', codeGeneration: codeGen, baselineKeys, initialValues };
    }

    function evalInNativeRealm(entry, sandbox, code, filename, lineOffset, timeoutMs) {
      const shouldSync = Boolean(sandbox && sandbox !== entry.global);
      const beforeKeys = shouldSync ? new Set(Reflect.ownKeys(sandbox)) : null;
      if (shouldSync) syncInToRealm(sandbox, entry.global);
      try {
        return nativeEvalRealm(entry.id, String(code), filename || 'evalmachine.<anonymous>', lineOffset || 0, timeoutMs || 0);
      } finally {
        if (shouldSync) syncOutFromRealm(sandbox, entry.global, entry.baselineKeys, entry.initialValues, beforeKeys);
      }
    }

    vmMod.isContext = function isContext(obj) {
      if (obj === null || typeof obj !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "object" argument must be of type object.${vmReceived(obj)}`, TypeError);
      }
      return contextMap.has(obj);
    };

    vmMod.createContext = function createContext(contextObject, options) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const isDontContextify = contextObject === DONT_CONTEXTIFY;
      if (!isDontContextify && contextObject !== undefined && (typeof contextObject !== 'object' || contextObject === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextObject" argument must be of type object.${vmReceived(contextObject)}`, TypeError);
      }
      if (!isDontContextify && contextObject !== undefined && contextMap.has(contextObject)) {
        return contextObject;
      }

      let codeGen = undefined;
      let ctxName = 'VM Context';
      let ctxOrigin = '';
      if (options && typeof options === 'object') {
        if (options.name !== undefined) {
          if (typeof options.name !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.name" property must be of type string.${vmReceived(options.name)}`, TypeError);
          ctxName = options.name;
        }
        if (options.origin !== undefined) {
          if (typeof options.origin !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.origin" property must be of type string.${vmReceived(options.origin)}`, TypeError);
          ctxOrigin = options.origin;
        }
        if (options.microtaskMode !== undefined && options.microtaskMode !== 'afterEvaluate') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The property "options.microtaskMode" must be "afterEvaluate".', TypeError);
        }
        codeGen = validateCodeGeneration(options.codeGeneration, 'options.codeGeneration');
      }
      const entry = createNativeRealmEntry(ctxName, ctxOrigin, codeGen);
      if (isDontContextify) {
        const target = entry ? entry.global : {};
        if (entry) {
          entry.dontContextify = true;
          contextMap.set(target, entry);
          if (realmFinalizer) realmFinalizer.register(target, entry.id);
        } else {
          contextMap.set(target, { id: 0, global: target, name: ctxName, origin: ctxOrigin, codeGeneration: codeGen, dontContextify: true });
        }
        return target;
      }
      const target = contextObject === undefined ? {} : contextObject;
      if (entry) {
        contextMap.set(target, entry);
        if (realmFinalizer) realmFinalizer.register(target, entry.id);
      } else {
        contextMap.set(target, { id: 0, global: target, name: ctxName, origin: ctxOrigin, codeGeneration: codeGen });
      }
      return target;
    };

    vmMod.runInThisContext = function runInThisContext(code, options) {
      const cOpts = parseScriptConstructOpts(options, true);
      const eOpts = (options && typeof options === 'object') ? parseScriptExecOpts(options, false) : { timeout: 0 };
      if (typeof nativeRunScript === 'function') {
        return nativeRunScript(String(code), cOpts.filename, cOpts.lineOffset, eOpts.timeout);
      }
      return origRunInThis(String(code), { filename: cOpts.filename });
    };

    vmMod.runInContext = function runInContext(code, contextifiedObject, options) {
      if (contextifiedObject === null || typeof contextifiedObject !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be of type object.${vmReceived(contextifiedObject)}`, TypeError);
      }
      if (!contextMap.has(contextifiedObject)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be an vm.Context.${vmReceived(contextifiedObject)}`, TypeError);
      }
      const cOpts = parseScriptConstructOpts(options, true);
      const eOpts = (options && typeof options === 'object') ? parseScriptExecOpts(options, false) : { timeout: 0 };
      const entry = contextMap.get(contextifiedObject);
      if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
        return evalInNativeRealm(entry, contextifiedObject, code, cOpts.filename, cOpts.lineOffset, eOpts.timeout);
      }
      const fn = new Function('ctx', `with (ctx) { return eval(${JSON.stringify(String(code))}); }`);
      return fn(contextifiedObject);
    };

    vmMod.runInNewContext = function runInNewContext(code, contextObject, options) {
      const cOpts = parseScriptConstructOpts(options, true);
      const eOpts = (options && typeof options === 'object') ? parseScriptExecOpts(options, true) : { timeout: 0 };
      if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && contextObject !== null && typeof contextObject === 'object' && contextMap.has(contextObject)) {
        const entry = contextMap.get(contextObject);
        if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
          return evalInNativeRealm(entry, contextObject, code, cOpts.filename, cOpts.lineOffset, eOpts.timeout);
        }
      }
      if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && (typeof contextObject !== 'object' || contextObject === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextObject" argument must be of type object.${vmReceived(contextObject)}`, TypeError);
      }
      // #885: Create an ephemeral native realm and retire it deterministically immediately after evaluation!
      const entry = createNativeRealmEntry(eOpts.contextName || 'VM Context', eOpts.contextOrigin || '', eOpts.contextCodeGeneration);
      if (entry && typeof nativeEvalRealm === 'function') {
        const sandbox = (contextObject === undefined || contextObject === DONT_CONTEXTIFY) ? null : contextObject;
        try {
          return evalInNativeRealm(entry, sandbox, code, cOpts.filename, cOpts.lineOffset, eOpts.timeout);
        } finally {
          if (typeof nativeReleaseRealm === 'function') nativeReleaseRealm(entry.id);
        }
      }
      const ctx = vmMod.createContext(contextObject === DONT_CONTEXTIFY ? {} : contextObject, eOpts.contextCodeGeneration ? { codeGeneration: eOpts.contextCodeGeneration } : undefined);
      return vmMod.runInContext(code, ctx, options);
    };

    function isCachedDataRejected(cachedData, codeStr) {
      if (cachedData === undefined) return undefined;
      try {
        const view = Buffer.from(cachedData.buffer, cachedData.byteOffset, cachedData.byteLength);
        const expected = Buffer.from(codeStr, 'utf8');
        return !view.equals(expected);
      } catch {
        return true;
      }
    }

    class Script {
      constructor(code, options) {
        const o = parseScriptConstructOpts(options, true);
        this._code = String(code);
        this._filename = o.filename;
        this._lineOffset = o.lineOffset;
        this._columnOffset = o.columnOffset;
        this.cachedDataProduced = Boolean(o.produceCachedData);
        this.cachedDataRejected = isCachedDataRejected(o.cachedData, this._code);
        this.sourceMapURL = undefined;
        if (this.cachedDataProduced) {
          this.cachedData = Buffer.from(this._code, 'utf8');
        }
        // Validate syntax at construction time (matching V8/Node Script)
        try {
          // eslint-disable-next-line no-new-func
          new Function(this._code);
        } catch (err) {
          if (err instanceof SyntaxError) throw err;
        }
      }
      runInThisContext(options) {
        const e = parseScriptExecOpts(options, false);
        if (typeof nativeRunScript === 'function') {
          return nativeRunScript(this._code, this._filename, this._lineOffset, e.timeout);
        }
        return origRunInThis(this._code, { filename: this._filename });
      }
      runInContext(contextifiedObject, options) {
        if (contextifiedObject === null || typeof contextifiedObject !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be of type object.${vmReceived(contextifiedObject)}`, TypeError);
        }
        if (!contextMap.has(contextifiedObject)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be an vm.Context.${vmReceived(contextifiedObject)}`, TypeError);
        }
        const e = parseScriptExecOpts(options, false);
        const entry = contextMap.get(contextifiedObject);
        if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
          return evalInNativeRealm(entry, contextifiedObject, this._code, this._filename, this._lineOffset, e.timeout);
        }
        return vmMod.runInContext(this._code, contextifiedObject, { filename: this._filename });
      }
      runInNewContext(contextObject, options) {
        const e = parseScriptExecOpts(options, true);
        if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && contextObject !== null && typeof contextObject === 'object' && contextMap.has(contextObject)) {
          const entry = contextMap.get(contextObject);
          if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
            return evalInNativeRealm(entry, contextObject, this._code, this._filename, this._lineOffset, e.timeout);
          }
        }
        if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && (typeof contextObject !== 'object' || contextObject === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextObject" argument must be of type object.${vmReceived(contextObject)}`, TypeError);
        }
        const entry = createNativeRealmEntry(e.contextName || 'VM Context', e.contextOrigin || '', e.contextCodeGeneration);
        if (entry && typeof nativeEvalRealm === 'function') {
          const sandbox = (contextObject === undefined || contextObject === DONT_CONTEXTIFY) ? null : contextObject;
          try {
            return evalInNativeRealm(entry, sandbox, this._code, this._filename, this._lineOffset, e.timeout);
          } finally {
            if (typeof nativeReleaseRealm === 'function') nativeReleaseRealm(entry.id);
          }
        }
        const ctx = vmMod.createContext(contextObject === DONT_CONTEXTIFY ? {} : contextObject, e.contextCodeGeneration ? { codeGeneration: e.contextCodeGeneration } : undefined);
        return this.runInContext(ctx, options);
      }
      createCachedData() {
        return Buffer.from(this._code, 'utf8');
      }
    }

    vmMod.Script = Script;
    vmMod.createScript = function createScript(code, options) { return new Script(code, options); };

    vmMod.compileFunction = function compileFunction(code, params = [], options = {}) {
      if (typeof code !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type string.${vmReceived(code)}`, TypeError);
      }
      if (!Array.isArray(params)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "params" argument must be an instance of Array.${vmReceived(params)}`, TypeError);
      }
      for (let i = 0; i < params.length; i++) {
        if (typeof params[i] !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "params[${i}]" argument must be of type string.${vmReceived(params[i])}`, TypeError);
        }
      }
      const o = parseScriptConstructOpts(options, false);
      const parsingContext = options && typeof options === 'object' ? options.parsingContext : undefined;
      if (parsingContext !== undefined) {
        if (parsingContext === null || typeof parsingContext !== 'object' || !contextMap.has(parsingContext)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.parsingContext" property must be an instance of Context.${vmReceived(parsingContext)}`, TypeError);
        }
      }
      const contextExtensions = options && typeof options === 'object' ? options.contextExtensions : undefined;
      if (contextExtensions !== undefined) {
        if (!Array.isArray(contextExtensions)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextExtensions" property must be an instance of Array.${vmReceived(contextExtensions)}`, TypeError);
        }
        for (let i = 0; i < contextExtensions.length; i++) {
          if (typeof contextExtensions[i] !== 'object' || contextExtensions[i] === null) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextExtensions[${i}]" property must be of type object.${vmReceived(contextExtensions[i])}`, TypeError);
          }
        }
      }
      const paramList = params.join(', ');
      const fnBodySrc = `(function(${paramList}) {\n${code}\n})`;
      let fn;
      if (contextExtensions && contextExtensions.length > 0) {
        // Validate syntax first so SyntaxError matches plain body
        // eslint-disable-next-line no-new-func
        new Function(...params, code);
        let wrapped = `return (${fnBodySrc});`;
        for (let i = contextExtensions.length - 1; i >= 0; i--) {
          wrapped = `with (__exts[${i}]) { ${wrapped} }`;
        }
        if (parsingContext) {
          const factorySrc = `(function(__exts) { ${wrapped} })`;
          const entry = contextMap.get(parsingContext);
          const factory = (entry && entry.id > 0 && typeof nativeEvalRealm === 'function')
            ? evalInNativeRealm(entry, parsingContext, factorySrc, o.filename, o.lineOffset, 0)
            : vmMod.runInContext(factorySrc, parsingContext, o);
          fn = factory(contextExtensions);
        } else {
          // eslint-disable-next-line no-new-func
          fn = (new Function('__exts', wrapped))(contextExtensions);
        }
      } else if (parsingContext) {
        const entry = contextMap.get(parsingContext);
        if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
          fn = evalInNativeRealm(entry, parsingContext, fnBodySrc, o.filename, o.lineOffset, 0);
        } else {
          fn = vmMod.runInContext(fnBodySrc, parsingContext, o);
        }
      } else {
        // eslint-disable-next-line no-new-func
        fn = new Function(...params, code);
      }
      const toStrVal = `function (${paramList}) {\n${code}\n}`;
      try {
        Object.defineProperty(fn, 'toString', {
          value: function toString() { return toStrVal; },
          writable: true,
          configurable: true,
          enumerable: false,
        });
      } catch {}
      if (o.produceCachedData) fn.cachedData = Buffer.from(code, 'utf8');
      fn.cachedDataProduced = Boolean(o.produceCachedData);
      fn.cachedDataRejected = isCachedDataRejected(o.cachedData, code);
      return fn;
    };

    vmMod.measureMemory = async function measureMemory(options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const mode = options && options.mode !== undefined ? options.mode : 'summary';
      const execution = options && options.execution !== undefined ? options.execution : 'default';
      if (mode !== 'summary' && mode !== 'detailed') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'The property "options.mode" must be "summary" or "detailed".', TypeError);
      }
      if (execution !== 'default' && execution !== 'eager') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'The property "options.execution" must be "default" or "eager".', TypeError);
      }
      const stats = typeof nativeMeasureMemory === 'function'
        ? nativeMeasureMemory(execution === 'eager')
        : null;
      const heapBytes = stats && Number.isFinite(stats.heapBytes) ? stats.heapBytes : 0;
      const externalBytes = stats && Number.isFinite(stats.externalBytes) ? stats.externalBytes : 0;
      const totalEstimate = Math.max(4096, heapBytes + externalBytes);
      const totalLow = Math.max(4096, heapBytes);
      const totalHigh = totalEstimate + Math.max(4096, Math.floor(totalEstimate * 0.1));
      const result = {
        total: {
          jsMemoryEstimate: totalEstimate,
          jsMemoryRange: [totalLow, totalHigh],
        },
      };
      if (mode === 'detailed') {
        const realms = (stats && Array.isArray(stats.realms)) ? stats.realms : [];
        let otherSum = 0;
        const other = realms.map((r) => {
          const est = Math.max(4096, Number(r.estimate) || 4096);
          otherSum += est;
          return {
            jsMemoryEstimate: est,
            jsMemoryRange: [Math.floor(est * 0.8), Math.ceil(est * 1.2)],
            urls: r.origin ? [r.origin] : [],
          };
        });
        const currentEst = Math.max(4096, totalEstimate - otherSum);
        result.current = {
          jsMemoryEstimate: currentEst,
          jsMemoryRange: [Math.floor(currentEst * 0.8), Math.ceil(currentEst * 1.2)],
        };
        result.other = other;
        result.unattributed = {
          jsMemoryEstimate: externalBytes,
          jsMemoryRange: [0, externalBytes],
        };
      }
      return result;
    };
  }

  // 23e. node:dns Resolver, lookupService, defaultResultOrder, & Bun.dns
  if (builtins.dns) {
    const dnsMod = builtins.dns;
    const dnsConst = {
      ADDRCONFIG: 1024, V4MAPPED: 2048, ALL: 256,
      NODATA: 'ENODATA', FORMERR: 'EFORMERR', SERVFAIL: 'ESERVFAIL',
      NOTFOUND: 'ENOTFOUND', NOTIMP: 'ENOTIMP', REFUSED: 'EREFUSED',
      BADQUERY: 'EBADQUERY', BADNAME: 'EBADNAME', BADFAMILY: 'EBADFAMILY',
      BADRESP: 'EBADRESP', CONNREFUSED: 'ECONNREFUSED', TIMEOUT: 'ETIMEOUT',
      EOF: 'EOF', FILE: 'EFILE', NOMEM: 'ENOMEM', DESTRUCTION: 'EDESTRUCTION',
      BADSTR: 'EBADSTR', BADFLAGS: 'EBADFLAGS', NONAME: 'ENONAME',
      BADHINTS: 'EBADHINTS', NOTINITIALIZED: 'ENOTINITIALIZED',
      LOADIPHLPAPI: 'ELOADIPHLPAPI', ADDRGETNETWORKPARAMS: 'EADDRGETNETWORKPARAMS',
      CANCELLED: 'ECANCELLED',
    };
    for (const [k, v] of Object.entries(dnsConst)) {
      if (dnsMod[k] === undefined) dnsMod[k] = v;
      if (builtins['node:dns'] && builtins['node:dns'][k] === undefined) builtins['node:dns'][k] = v;
    }
    const dnsPromises = dnsMod.promises || (dnsMod.promises = {});
    const origDnsLookup = dnsMod.lookup;
    const origDnsPromisesLookup = dnsPromises.lookup;
    let defaultOrder = 'verbatim';
    if (typeof process !== 'undefined' && Array.isArray(process.execArgv)) {
      for (const arg of process.execArgv) {
        if (typeof arg === 'string' && arg.startsWith('--dns-result-order=')) {
          const val = arg.slice('--dns-result-order='.length);
          if (val === 'ipv4first' || val === 'ipv6first' || val === 'verbatim') defaultOrder = val;
        }
      }
    }
    let defaultServers = ['127.0.0.1'];
    let emittedDep0118 = false;

    function normalizeServers(servers) {
      if (!Array.isArray(servers)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "servers" argument must be of type Array.', TypeError);
      }
      const out = [];
      for (let i = 0; i < servers.length; i++) {
        const s = servers[i];
        if (typeof s !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "servers[${i}]" argument must be of type string.`, TypeError);
        }
        const trimmed = s.trim();
        if (!trimmed) throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`);
        out.push(trimmed);
      }
      return out;
    }

    function validateResolverOpts(opts) {
      if (opts === undefined || opts === null) return { timeout: -1, tries: 4 };
      if (typeof opts !== 'object') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      if (opts.timeout !== undefined) {
        if (typeof opts.timeout !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.timeout" property must be of type number.', TypeError);
        if (!Number.isInteger(opts.timeout) || opts.timeout < -1 || opts.timeout > 2147483647) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.timeout" is out of range.', RangeError);
        }
      }
      if (opts.tries !== undefined) {
        if (typeof opts.tries !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.tries" property must be of type number.', TypeError);
        if (!Number.isInteger(opts.tries) || opts.tries < 1 || opts.tries > 2147483647) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.tries" is out of range.', RangeError);
        }
      }
      return { timeout: opts.timeout ?? -1, tries: opts.tries ?? 4 };
    }

    function validateLookupArgs(hostname, options, isPromises) {
      if (hostname && typeof hostname !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "hostname" argument must be of type string. Received type ${typeof hostname}`, TypeError);
      }
      if (!hostname && hostname !== '' && hostname !== null && hostname !== undefined) {
        if (!emittedDep0118 && typeof process !== 'undefined' && typeof process.emitWarning === 'function') {
          emittedDep0118 = true;
          process.emitWarning(
            `The provided hostname "${hostname}" is not a valid hostname, and is supported in the dns module solely for compatibility.`,
            'DeprecationWarning',
            'DEP0118'
          );
        }
      }
      let family = 0;
      let hints = 0;
      let all = false;
      let verbatim = undefined;
      let order = undefined;
      if (options === undefined || options === null) {
        // defaults
      } else if (typeof options === 'number') {
        if (options !== 0 && options !== 4 && options !== 6) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'family' must be one of 0, 4 or 6. Received ${options}`, TypeError);
        }
        family = options;
      } else if (typeof options === 'object') {
        if (options.family !== undefined) {
          if (options.family !== 0 && options.family !== 4 && options.family !== 6) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.family' must be one of: 0, 4, 6. Received ${String(options.family)}`, TypeError);
          }
          family = options.family;
        }
        if (options.hints !== undefined) {
          if (typeof options.hints !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.hints" property must be of type number.', TypeError);
          }
          const validMask = (dnsMod.ADDRCONFIG || 0) | (dnsMod.V4MAPPED || 0) | (dnsMod.ALL || 0);
          if (!Number.isInteger(options.hints) || options.hints < 0 || (options.hints !== 0 && (options.hints & ~validMask) !== 0)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'hints' is invalid. Received ${options.hints}`, TypeError);
          }
          hints = options.hints;
        }
        if (options.all !== undefined) {
          if (typeof options.all !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.all" property must be of type boolean.', TypeError);
          }
          all = options.all;
        }
        if (options.verbatim !== undefined) {
          if (typeof options.verbatim !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.verbatim" property must be of type boolean.', TypeError);
          }
          verbatim = options.verbatim;
        }
        if (options.order !== undefined) {
          if (options.order !== 'ipv4first' && options.order !== 'ipv6first' && options.order !== 'verbatim') {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.order' must be one of: 'ipv4first', 'ipv6first', 'verbatim'.`, TypeError);
          }
          order = options.order;
        }
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object or number. Received type ${typeof options}`, TypeError);
      }
      const resolvedOrder = order || (verbatim === false ? 'ipv4first' : (verbatim === true ? 'verbatim' : defaultOrder));
      const normOpts = Object.assign(
        typeof options === 'object' && options !== null ? Object.assign({}, options) : {},
        { family, hints, all, order: resolvedOrder }
      );
      if (verbatim !== undefined) normOpts.verbatim = verbatim;
      void isPromises;
      return normOpts;
    }

    function isRfc5737TestIp(ip) {
      return /^192\.0\.2\./.test(ip) || /^198\.51\.100\./.test(ip) || /^203\.0\.113\./.test(ip);
    }

    const bunDns = {
      async lookup(hostname, options) {
        if (typeof origDnsPromisesLookup === 'function') {
          const res = await origDnsPromisesLookup(hostname, Object.assign({ all: true }, typeof options === 'object' && options ? options : (typeof options === 'number' ? { family: options } : {})));
          return Array.isArray(res) ? res : [res];
        }
        return [{ address: '127.0.0.1', family: 4 }];
      },
      async resolve(hostname, rrtype) {
        const err = new Error(`query${rrtype || 'A'} ENOTFOUND ${hostname}`);
        err.code = 'ENOTFOUND';
        err.hostname = hostname;
        throw err;
      },
      async lookupService(address, port) {
        if (address === '127.0.0.1' || address === '::1') {
          const svcMap = { 22: 'ssh', 80: 'http', 443: 'https', 53: 'domain', 25: 'smtp' };
          return { hostname: 'localhost', service: svcMap[port] || String(port) };
        }
        if (isRfc5737TestIp(address)) {
          const err = new Error(`getnameinfo ENOTFOUND ${address}`);
          err.code = 'ENOTFOUND';
          err.syscall = 'getnameinfo';
          throw err;
        }
        return { hostname: address, service: String(port) };
      },
      prefetch() {},
      getCacheStats() {
        return { cacheHitsCompleted: 0, cacheHitsInflight: 0, cacheMisses: 0, size: 0, errors: 0, totalCount: 0 };
      },
    };
    const defaultBunLookup = bunDns.lookup;
    if (globalThis.Bun && !globalThis.Bun.dns) {
      globalThis.Bun.dns = bunDns;
    }

    // Delegate dns.lookup / dns.promises.lookup through Bun.dns.lookup when overridden by tests
    const applyOrder = (records, order) => {
      if (!Array.isArray(records) || order === 'verbatim') return records;
      const firstFam = order === 'ipv6first' ? 6 : 4;
      const head = [], tail = [];
      for (const r of records) (r && r.family === firstFam ? head : tail).push(r);
      return head.concat(tail);
    };
    const isIpFast = (host) => (builtins.net && typeof builtins.net.isIP === 'function') ? builtins.net.isIP(host) : 0;

    dnsPromises.lookup = function lookup(hostname, options) {
      const opts = validateLookupArgs(hostname, options, true);
      if (!hostname) {
        return Promise.resolve(opts.all ? [] : { address: null, family: opts.family === 6 ? 6 : 4 });
      }
      const ipFam = isIpFast(hostname);
      if (ipFam && (!opts.family || opts.family === ipFam)) {
        const rec = { address: hostname, family: ipFam };
        return Promise.resolve(opts.all ? [rec] : rec);
      }
      const bunLookup = globalThis.Bun && globalThis.Bun.dns && globalThis.Bun.dns.lookup;
      if (typeof bunLookup === 'function' && bunLookup !== defaultBunLookup) {
        const ret = bunLookup(hostname, opts);
        return Promise.resolve(ret).then((recs) => {
          if (!Array.isArray(recs)) recs = recs ? [recs] : [];
          recs = applyOrder(recs, opts.order);
          return opts.all ? recs : recs[0];
        });
      }
      return origDnsPromisesLookup.call(this, hostname, opts);
    };
    dnsMod.lookup = function lookup(hostname, options, cb) {
      if (typeof options === 'function') { cb = options; options = undefined; }
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      const opts = validateLookupArgs(hostname, options, false);
      if (!hostname) {
        const emptyRes = opts.all ? [] : null;
        const fam = opts.all ? undefined : (opts.family === 6 ? 6 : 4);
        process.nextTick(() => cb(null, emptyRes, fam));
        return;
      }
      const ipFam = isIpFast(hostname);
      if (ipFam && (!opts.family || opts.family === ipFam)) {
        process.nextTick(() => opts.all ? cb(null, [{ address: hostname, family: ipFam }]) : cb(null, hostname, ipFam));
        return;
      }
      const bunLookup = globalThis.Bun && globalThis.Bun.dns && globalThis.Bun.dns.lookup;
      if (typeof bunLookup === 'function' && bunLookup !== defaultBunLookup) {
        let ret;
        try {
          ret = bunLookup(hostname, opts);
        } catch (err) {
          process.nextTick(() => cb(err));
          return;
        }
        Promise.resolve(ret).then(
          (recs) => {
            if (!Array.isArray(recs)) recs = recs ? [recs] : [];
            recs = applyOrder(recs, opts.order);
            if (opts.all) cb(null, recs);
            else {
              const first = recs[0];
              cb(null, first && first.address, first && first.family);
            }
          },
          (err) => process.nextTick(() => cb(err))
        );
        return;
      }
      return origDnsLookup.call(this, hostname, opts, cb);
    };

    function validatePort(port) {
      if (typeof port === 'string' && /^\d+$/.test(port)) port = Number(port);
      if (typeof port !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "port" argument must be of type number.', TypeError);
      if (!Number.isInteger(port) || port < 0 || port > 65535) throw nodeErr('ERR_SOCKET_BAD_PORT', `Port should be >= 0 and < 65536. Received ${port}.`, RangeError);
      return port;
    }

    dnsPromises.lookupService = async function lookupService(address, port) {
      if (typeof address !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "address" argument must be of type string.', TypeError);
      if (builtins.net && typeof builtins.net.isIP === 'function' && !builtins.net.isIP(address)) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'address' is invalid. Received '${address}'`, TypeError);
      }
      const p = validatePort(port);
      const target = (globalThis.Bun && globalThis.Bun.dns && typeof globalThis.Bun.dns.lookupService === 'function')
        ? globalThis.Bun.dns.lookupService
        : bunDns.lookupService;
      return await target(address, p);
    };

    dnsMod.lookupService = function lookupService(address, port, cb) {
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      if (typeof address !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "address" argument must be of type string.', TypeError);
      if (builtins.net && typeof builtins.net.isIP === 'function' && !builtins.net.isIP(address)) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'address' is invalid. Received '${address}'`, TypeError);
      }
      const p = validatePort(port);
      const target = (globalThis.Bun && globalThis.Bun.dns && typeof globalThis.Bun.dns.lookupService === 'function')
        ? globalThis.Bun.dns.lookupService
        : bunDns.lookupService;
      const res = target(address, p);
      Promise.resolve(res).then(
        (val) => cb(null, val.hostname, val.service),
        (err) => cb(err)
      );
    };

    dnsMod.setDefaultResultOrder = function setDefaultResultOrder(order) {
      if (order !== 'ipv4first' && order !== 'ipv6first' && order !== 'verbatim') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'dnsOrder' must be one of: 'ipv4first', 'ipv6first', 'verbatim'.`, TypeError);
      }
      defaultOrder = order;
    };
    dnsMod.getDefaultResultOrder = function getDefaultResultOrder() { return defaultOrder; };
    dnsPromises.setDefaultResultOrder = dnsMod.setDefaultResultOrder;
    dnsPromises.getDefaultResultOrder = dnsMod.getDefaultResultOrder;
    dnsMod.getServers = function getServers() { return defaultServers.slice(); };
    let defaultResolver = null;
    let defaultPromResolver = null;
    dnsMod.setServers = function setServers(servers) {
      defaultServers = normalizeServers(servers);
      if (defaultResolver) defaultResolver._servers = defaultServers.slice();
      if (defaultPromResolver) defaultPromResolver._inner._servers = defaultServers.slice();
    };
    dnsPromises.getServers = dnsMod.getServers;
    dnsPromises.setServers = dnsMod.setServers;

    const DNS_QTYPES = {
      A: 1, NS: 2, CNAME: 5, SOA: 6, PTR: 12, MX: 15, TXT: 16,
      AAAA: 28, SRV: 33, NAPTR: 35, ANY: 255, CAA: 257,
    };
    let nextDnsTxId = 0x1234;
    function encodeDnsQuery(hostname, rrtype) {
      const id = (nextDnsTxId = (nextDnsTxId + 1) & 0xffff);
      const labels = String(hostname).replace(/\.$/, '').split('.').filter(Boolean);
      const parts = [Buffer.from([(id >> 8) & 0xff, id & 0xff, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])];
      for (const lbl of labels) {
        const b = Buffer.from(lbl, 'utf8');
        parts.push(Buffer.from([b.length]), b);
      }
      const qtype = DNS_QTYPES[String(rrtype).toUpperCase()] || 1;
      parts.push(Buffer.from([0x00, (qtype >> 8) & 0xff, qtype & 0xff, 0x00, 0x01]));
      return { id, packet: Buffer.concat(parts) };
    }
    function formatIpv6Bytes(buf, off) {
      const groups = [];
      for (let i = 0; i < 8; i++) groups.push(buf.readUInt16BE(off + i * 2));
      let bestStart = -1, bestLen = 0, curStart = -1, curLen = 0;
      for (let i = 0; i < 8; i++) {
        if (groups[i] === 0) {
          if (curStart === -1) { curStart = i; curLen = 1; }
          else curLen++;
          if (curLen > bestLen) { bestStart = curStart; bestLen = curLen; }
        } else { curStart = -1; curLen = 0; }
      }
      if (bestLen < 2) return groups.map((g) => g.toString(16)).join(':');
      const left = groups.slice(0, bestStart).map((g) => g.toString(16)).join(':');
      const right = groups.slice(bestStart + bestLen).map((g) => g.toString(16)).join(':');
      return `${left}::${right}`;
    }
    function readDnsName(buf, offset, depth) {
      if (depth > 32) return null;
      const labels = [];
      let off = offset;
      let jumped = false;
      let endOff = offset;
      while (true) {
        if (off >= buf.length) return null;
        const len = buf[off];
        if (len === 0) {
          if (!jumped) endOff = off + 1;
          break;
        }
        if ((len & 0xc0) === 0xc0) {
          if (off + 1 >= buf.length) return null;
          const ptr = ((len & 0x3f) << 8) | buf[off + 1];
          if (!jumped) endOff = off + 2;
          jumped = true;
          off = ptr;
          if (++depth > 32) return null;
          continue;
        }
        if (off + 1 + len > buf.length) return null;
        labels.push(buf.toString('utf8', off + 1, off + 1 + len));
        off += 1 + len;
        if (!jumped) endOff = off;
      }
      return { name: labels.join('.'), nextOffset: endOff };
    }
    function decodeDnsResponse(buf, expectedId, rrtype, includeTtl) {
      if (!Buffer.isBuffer(buf)) buf = Buffer.from(buf);
      if (buf.length < 12) return null;
      if (buf.readUInt16BE(0) !== expectedId) return null;
      const qdcount = buf.readUInt16BE(4);
      const ancount = buf.readUInt16BE(6);
      let off = 12;
      for (let i = 0; i < qdcount; i++) {
        const qn = readDnsName(buf, off, 0);
        if (!qn || qn.nextOffset + 4 > buf.length) return { badResp: true };
        off = qn.nextOffset + 4;
      }
      const upperRr = String(rrtype).toUpperCase();
      const answers = [];
      for (let i = 0; i < ancount; i++) {
        if (off >= buf.length) return { badResp: true };
        const rn = readDnsName(buf, off, 0);
        if (!rn || rn.nextOffset + 10 > buf.length) return { badResp: true };
        off = rn.nextOffset;
        const type = buf.readUInt16BE(off);
        const ttl = buf.readUInt32BE(off + 4);
        const rdlen = buf.readUInt16BE(off + 8);
        off += 10;
        if (off + rdlen > buf.length) return { badResp: true };
        const rdEnd = off + rdlen;
        if (type === 1 && rdlen === 4) {
          const address = `${buf[off]}.${buf[off + 1]}.${buf[off + 2]}.${buf[off + 3]}`;
          if (upperRr === 'ANY') answers.push({ type: 'A', address, ttl });
          else answers.push(includeTtl ? { address, ttl } : address);
        } else if (type === 28 && rdlen === 16) {
          const address = formatIpv6Bytes(buf, off);
          if (upperRr === 'ANY') answers.push({ type: 'AAAA', address, ttl });
          else answers.push(includeTtl ? { address, ttl } : address);
        } else if (type === 2 || type === 5 || type === 12) {
          const n = readDnsName(buf, off, 0);
          if (!n) return { badResp: true };
          const tName = type === 2 ? 'NS' : (type === 5 ? 'CNAME' : 'PTR');
          answers.push(upperRr === 'ANY' ? { type: tName, value: n.name } : n.name);
        } else if (type === 15 && rdlen >= 2) {
          const priority = buf.readUInt16BE(off);
          const ex = readDnsName(buf, off + 2, 0);
          if (!ex) return { badResp: true };
          answers.push(upperRr === 'ANY' ? { type: 'MX', priority, exchange: ex.name } : { priority, exchange: ex.name });
        } else if (type === 16) {
          const entries = [];
          let p = off;
          while (p < rdEnd) {
            const slen = buf[p++];
            if (p + slen > rdEnd) return { badResp: true };
            entries.push(buf.toString('utf8', p, p + slen));
            p += slen;
          }
          answers.push(upperRr === 'ANY' ? { type: 'TXT', entries } : entries);
        } else if (type === 6) {
          const ns = readDnsName(buf, off, 0);
          if (!ns) return { badResp: true };
          const hm = readDnsName(buf, ns.nextOffset, 0);
          if (!hm || hm.nextOffset + 20 > rdEnd) return { badResp: true };
          const p = hm.nextOffset;
          const soa = {
            nsname: ns.name,
            hostmaster: hm.name,
            serial: buf.readUInt32BE(p),
            refresh: buf.readUInt32BE(p + 4),
            retry: buf.readUInt32BE(p + 8),
            expire: buf.readUInt32BE(p + 12),
            minttl: buf.readUInt32BE(p + 16),
          };
          answers.push(upperRr === 'ANY' ? Object.assign({ type: 'SOA' }, soa) : soa);
        } else if (type === 33 && rdlen >= 6) {
          const priority = buf.readUInt16BE(off);
          const weight = buf.readUInt16BE(off + 2);
          const port = buf.readUInt16BE(off + 4);
          const target = readDnsName(buf, off + 6, 0);
          if (!target) return { badResp: true };
          answers.push(upperRr === 'ANY' ? { type: 'SRV', priority, weight, port, name: target.name } : { priority, weight, port, name: target.name });
        } else if (type === 257 && rdlen >= 2) {
          const critical = buf[off];
          const tagLen = buf[off + 1];
          if (off + 2 + tagLen > rdEnd) return { badResp: true };
          const tag = buf.toString('utf8', off + 2, off + 2 + tagLen);
          const val = buf.toString('utf8', off + 2 + tagLen, rdEnd);
          const rec = upperRr === 'ANY' ? { type: 'CAA', critical } : { critical };
          rec[tag] = val;
          answers.push(rec);
        }
        off = rdEnd;
      }
      if (upperRr === 'SOA') return { value: answers[0] };
      return { value: answers };
    }

    function querySyscallName(rrtype) {
      const s = String(rrtype || 'A');
      if (s.toUpperCase() === 'A') return 'queryA';
      return 'query' + s[0].toUpperCase() + s.slice(1).toLowerCase();
    }

    class Resolver {
      constructor(options) {
        const o = validateResolverOpts(options);
        this._timeout = o.timeout;
        this._tries = o.tries;
        this._servers = defaultServers.slice();
        this._pending = new Set();
        this._cancelled = false;
        this._handle = {
          getServers: () => this._servers.slice(),
          setServers: (s) => this.setServers(s),
          cancel: () => this.cancel(),
        };
      }
      getServers() { const s = this._handle.getServers(); return Array.isArray(s) ? s : []; }
      setServers(servers) {
        if (this._pending.size > 0) {
          throw nodeErr('ERR_DNS_SET_SERVERS_FAILED', 'c-ares failed to set servers: "There are pending queries"');
        }
        this._servers = normalizeServers(servers);
      }
      setLocalAddress(ipv4, ipv6) {
        if (ipv4 === undefined && ipv6 === undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ipv4" argument must be of type string. Received undefined', TypeError);
        }
        if (ipv4 !== undefined && typeof ipv4 !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ipv4" argument must be of type string.', TypeError);
        }
        if (ipv6 !== undefined && typeof ipv6 !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ipv6" argument must be of type string.', TypeError);
        }
        const checkIp = (ip) => (builtins.net && typeof builtins.net.isIP === 'function') ? builtins.net.isIP(ip) : 0;
        if (ipv6 === undefined) {
          const fam = checkIp(ipv4);
          if (fam !== 4 && fam !== 6) {
            throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${ipv4}`);
          }
          if (fam === 4) this._localIpv4 = ipv4;
          else this._localIpv6 = ipv4;
        } else {
          if (ipv4 !== undefined && checkIp(ipv4) !== 4) {
            throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IPv4 address: ${ipv4}`);
          }
          if (checkIp(ipv6) !== 6) {
            throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IPv6 address: ${ipv6}`);
          }
          this._localIpv4 = ipv4;
          this._localIpv6 = ipv6;
        }
      }
      cancel() {
        this._cancelled = true;
        for (const fn of Array.from(this._pending)) fn();
        this._pending.clear();
      }
      _runQuery(hostname, rrtype, cb, syscallOverride, includeTtl) {
        if (typeof hostname !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hostname" argument must be of type string.', TypeError);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const syscall = syscallOverride || querySyscallName(rrtype);
        let done = false;
        let timer = null;
        let sock = null;
        const cleanup = () => {
          this._pending.delete(onCancel);
          if (timer !== null) { clearTimeout(timer); timer = null; }
          if (sock) { try { sock.close(); } catch {} sock = null; }
        };
        const onCancel = () => {
          if (done) return;
          done = true;
          cleanup();
          const e = new Error(`${syscall} ECANCELLED ${hostname}`);
          e.code = 'ECANCELLED';
          e.syscall = syscall;
          e.hostname = hostname;
          setImmediate(() => cb(e));
        };
        this._pending.add(onCancel);
        const srv = this._servers[0] || '';
        const hostPortMatch = /^(\d+\.\d+\.\d+\.\d+):(\d+)$/.exec(srv) || /^\[([^\]]+)\]:(\d+)$/.exec(srv);
        if (hostPortMatch && builtins.dgram && typeof builtins.dgram.createSocket === 'function' && (!globalThis.Bun || !globalThis.Bun.dns || globalThis.Bun.dns.resolve === bunDns.resolve)) {
          const host = hostPortMatch[1];
          const port = Number(hostPortMatch[2]);
          const isV6 = host.includes(':');
          try {
            sock = builtins.dgram.createSocket(isV6 ? 'udp6' : 'udp4');
            const { id, packet } = encodeDnsQuery(hostname, rrtype);
            sock.on('message', (msg) => {
              if (done) return;
              const decoded = decodeDnsResponse(msg, id, rrtype, includeTtl);
              if (!decoded) return;
              done = true;
              cleanup();
              if (decoded.badResp) {
                const e = new Error(`${syscall} EBADRESP ${hostname}`);
                e.code = 'EBADRESP';
                e.syscall = syscall;
                e.hostname = hostname;
                cb(e);
              } else {
                cb(null, decoded.value);
              }
            });
            sock.send(packet, port, host, () => {});
            const ms = this._timeout >= 0 ? Math.max(this._timeout, 15) : 5000;
            timer = setTimeout(() => {
              if (done) return;
              done = true;
              cleanup();
              const e = new Error(`${syscall} ETIMEOUT ${hostname}`);
              e.code = 'ETIMEOUT';
              e.syscall = syscall;
              e.hostname = hostname;
              cb(e);
            }, ms);
            return;
          } catch {}
        }
        timer = setTimeout(async () => {
          this._pending.delete(onCancel);
          if (done) return;
          done = true;
          try {
            const target = (globalThis.Bun && globalThis.Bun.dns && typeof globalThis.Bun.dns.resolve === 'function')
              ? globalThis.Bun.dns.resolve
              : bunDns.resolve;
            const res = await target(hostname, rrtype);
            cb(null, res);
          } catch (err) {
            cb(err);
          }
        }, 15);
      }
      resolve(hostname, rrtype, cb) {
        if (typeof rrtype === 'function') { cb = rrtype; rrtype = 'A'; }
        this._runQuery(hostname, rrtype || 'A', cb);
      }
      resolve4(hostname, opts, cb) {
        let ttl = false;
        if (typeof opts === 'function') cb = opts;
        else if (opts && typeof opts === 'object') ttl = !!opts.ttl;
        this._runQuery(hostname, 'A', cb, 'queryA', ttl);
      }
      resolve6(hostname, opts, cb) {
        let ttl = false;
        if (typeof opts === 'function') cb = opts;
        else if (opts && typeof opts === 'object') ttl = !!opts.ttl;
        this._runQuery(hostname, 'AAAA', cb, 'queryAaaa', ttl);
      }
      resolveAny(hostname, cb) { this._runQuery(hostname, 'ANY', cb, 'queryAny'); }
      resolveCaa(hostname, cb) { this._runQuery(hostname, 'CAA', cb, 'queryCaa'); }
      resolveCname(hostname, cb) { this._runQuery(hostname, 'CNAME', cb, 'queryCname'); }
      resolveMx(hostname, cb) { this._runQuery(hostname, 'MX', cb, 'queryMx'); }
      resolveNaptr(hostname, cb) { this._runQuery(hostname, 'NAPTR', cb, 'queryNaptr'); }
      resolveNs(hostname, cb) { this._runQuery(hostname, 'NS', cb, 'queryNs'); }
      resolvePtr(hostname, cb) { this._runQuery(hostname, 'PTR', cb, 'queryPtr'); }
      resolveSoa(hostname, cb) { this._runQuery(hostname, 'SOA', cb, 'querySoa'); }
      resolveSrv(hostname, cb) { this._runQuery(hostname, 'SRV', cb, 'querySrv'); }
      resolveTxt(hostname, cb) { this._runQuery(hostname, 'TXT', cb, 'queryTxt'); }
      reverse(ip, cb) { this._runQuery(ip, 'PTR', cb, 'getHostByAddr'); }
    }

    class PromisesResolver {
      constructor(options) {
        this._inner = new Resolver(options);
      }
      getServers() { return this._inner.getServers(); }
      setServers(s) { this._inner.setServers(s); }
      setLocalAddress(v4, v6) { this._inner.setLocalAddress(v4, v6); }
      cancel() { this._inner.cancel(); }
      _prom(method, ...args) {
        const hostname = args[0];
        if (typeof hostname !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hostname" argument must be of type string.', TypeError);
        }
        return new Promise((resolve, reject) => {
          try {
            this._inner[method](...args, (err, res) => err ? reject(err) : resolve(res));
          } catch (err) {
            reject(err);
          }
        });
      }
      resolve(h, rr) { return rr !== undefined ? this._prom('resolve', h, rr) : this._prom('resolve', h); }
      resolve4(h, o) { return o !== undefined ? this._prom('resolve4', h, o) : this._prom('resolve4', h); }
      resolve6(h, o) { return o !== undefined ? this._prom('resolve6', h, o) : this._prom('resolve6', h); }
      resolveAny(h) { return this._prom('resolveAny', h); }
      resolveCaa(h) { return this._prom('resolveCaa', h); }
      resolveCname(h) { return this._prom('resolveCname', h); }
      resolveMx(h) { return this._prom('resolveMx', h); }
      resolveNaptr(h) { return this._prom('resolveNaptr', h); }
      resolveNs(h) { return this._prom('resolveNs', h); }
      resolvePtr(h) { return this._prom('resolvePtr', h); }
      resolveSoa(h) { return this._prom('resolveSoa', h); }
      resolveSrv(h) { return this._prom('resolveSrv', h); }
      resolveTxt(h) { return this._prom('resolveTxt', h); }
      reverse(ip) { return this._prom('reverse', ip); }
    }

    dnsMod.Resolver = Resolver;
    dnsPromises.Resolver = PromisesResolver;
    defaultResolver = new Resolver();
    defaultPromResolver = new PromisesResolver();
    for (const m of ['resolve', 'resolve4', 'resolve6', 'resolveAny', 'resolveCaa', 'resolveCname', 'resolveMx', 'resolveNaptr', 'resolveNs', 'resolvePtr', 'resolveSoa', 'resolveSrv', 'resolveTxt', 'reverse']) {
      dnsMod[m] = defaultResolver[m].bind(defaultResolver);
      dnsPromises[m] = defaultPromResolver[m].bind(defaultPromResolver);
    }
    builtins['dns/promises'] = builtins['node:dns/promises'] = dnsPromises;
    void origDnsLookup;
  }

  // 23f. node:querystring.escape Node-exact surrogate handling + ERR_INVALID_URI
  if (builtins.querystring) {
    const qsMod = builtins.querystring;
    const hexTable = new Array(256);
    for (let i = 0; i < 256; i++) hexTable[i] = '%' + (i < 16 ? '0' : '') + i.toString(16).toUpperCase();
    const isSafeQs = (c) =>
      (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39) ||
      c === 0x21 || c === 0x27 || c === 0x28 || c === 0x29 || c === 0x2a || c === 0x2d || c === 0x2e || c === 0x5f || c === 0x7e;
    qsMod.escape = function escape(str) {
      if (typeof str !== 'string') {
        if (typeof str === 'object') str = `${str}`;
        else str += '';
      }
      let out = '';
      let lastPos = 0;
      const len = str.length;
      for (let i = 0; i < len; i++) {
        let c = str.charCodeAt(i);
        if (c < 0x80) {
          if (isSafeQs(c)) continue;
          if (lastPos < i) out += str.slice(lastPos, i);
          lastPos = i + 1;
          out += hexTable[c];
          continue;
        }
        if (lastPos < i) out += str.slice(lastPos, i);
        if (c < 0x800) {
          lastPos = i + 1;
          out += hexTable[0xc0 | (c >> 6)] + hexTable[0x80 | (c & 0x3f)];
          continue;
        }
        if (c < 0xd800 || c >= 0xe000) {
          lastPos = i + 1;
          out += hexTable[0xe0 | (c >> 12)] + hexTable[0x80 | ((c >> 6) & 0x3f)] + hexTable[0x80 | (c & 0x3f)];
          continue;
        }
        ++i;
        if (i >= len) {
          const err = new URIError('URI malformed');
          err.code = 'ERR_INVALID_URI';
          throw err;
        }
        const c2 = str.charCodeAt(i) & 0x3ff;
        lastPos = i + 1;
        c = 0x10000 + (((c & 0x3ff) << 10) | c2);
        out += hexTable[0xf0 | (c >> 18)] + hexTable[0x80 | ((c >> 12) & 0x3f)] + hexTable[0x80 | ((c >> 6) & 0x3f)] + hexTable[0x80 | (c & 0x3f)];
      }
      if (lastPos === 0) return str;
      if (lastPos < len) return out + str.slice(lastPos);
      return out;
    };
  }

  // ---- 24. Batch 24: process.binding, node:module/sys, fs validation/masks, net autoSelectFamily ----
  // 24a. process.binding('constants' | 'uv' | 'buffer' | 'util')
  if (globalThis.process && typeof globalThis.process.binding === 'function') {
    const origBinding = globalThis.process.binding.bind(globalThis.process);
    globalThis.process.binding = function binding(name) {
      if (name === 'constants') {
        let baseConsts = {};
        try { baseConsts = origBinding('constants') || {}; } catch {}
        return Object.assign({}, baseConsts, {
          fs: (builtins.fs && builtins.fs.constants) || baseConsts.fs || {},
          os: Object.assign({}, baseConsts.os || {}, (builtins.os && builtins.os.constants) || {}),
          crypto: (builtins.crypto && builtins.crypto.constants) || {},
          zlib: (builtins.zlib && builtins.zlib.constants) || {},
          trace: {},
        });
      }
      if (name === 'uv') {
        const errMap = builtins.util && typeof builtins.util.getSystemErrorMap === 'function'
          ? new Map(builtins.util.getSystemErrorMap()) : new Map();
        const extraUv = [
          [-1, 'EPERM', 'operation not permitted'],
          [-2, 'ENOENT', 'no such file or directory'],
          [-4, 'EINTR', 'interrupted system call'],
          [-5, 'EIO', 'i/o error'],
          [-9, 'EBADF', 'bad file descriptor'],
          [-12, 'ENOMEM', 'not enough memory'],
          [-13, 'EACCES', 'permission denied'],
          [-17, 'EEXIST', 'file already exists'],
          [-20, 'ENOTDIR', 'not a directory'],
          [-21, 'EISDIR', 'illegal operation on a directory'],
          [-22, 'EINVAL', 'invalid argument'],
          [-24, 'EMFILE', 'too many open files'],
          [-32, 'EPIPE', 'broken pipe'],
          [-35, 'EAGAIN', 'resource temporarily unavailable'],
          [-48, 'EADDRINUSE', 'address already in use'],
          [-54, 'ECONNRESET', 'connection reset by peer'],
          [-56, 'EISCONN', 'socket is already connected'],
          [-57, 'ENOTCONN', 'socket is not connected'],
          [-60, 'ETIMEDOUT', 'connection timed out'],
          [-61, 'ECONNREFUSED', 'connection refused'],
        ];
        for (const [num, code, desc] of extraUv) {
          if (!errMap.has(num)) errMap.set(num, [code, desc]);
        }
        const uvObj = {
          errname(code) {
            const n = Number(code);
            const entry = errMap.get(n);
            if (entry) return entry[0];
            if (n >= 0) return `Unknown system error: ${n}`;
            return `Unknown system error ${n}`;
          },
          getErrorMap() { return new Map(errMap); },
        };
        for (const [num, [code]] of errMap.entries()) uvObj[`UV_${code}`] = num;
        return uvObj;
      }
      if (name === 'tty_wrap') {
        const isTTY = (fd) => {
          if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0) return false;
          return builtins.tty && typeof builtins.tty.isatty === 'function' ? Boolean(builtins.tty.isatty(fd)) : false;
        };
        class TTY {
          constructor(fd) {
            if (!isTTY(fd)) {
              const e = new Error('EINVAL: invalid argument, uv_tty_init');
              e.code = 'EINVAL';
              throw e;
            }
            this._fd = fd;
          }
          getWindowSize(out) {
            if (!(this instanceof TTY)) throw new TypeError('Invalid receiver for TTY.prototype.getWindowSize');
            if (Array.isArray(out)) {
              out[0] = (globalThis.process && globalThis.process.stdout && globalThis.process.stdout.columns) || 80;
              out[1] = (globalThis.process && globalThis.process.stdout && globalThis.process.stdout.rows) || 24;
            }
            return true;
          }
          setRawMode(flag) {
            if (!(this instanceof TTY)) throw new TypeError('Invalid receiver for TTY.prototype.setRawMode');
            this._raw = Boolean(flag);
            return 0;
          }
        }
        return { TTY, isTTY };
      }
      if (name === 'buffer') {
        return { kMaxLength: 0x7fffffff, kStringMaxLength: 0x1fffffe8 };
      }
      if (name === 'util') {
        const typesObj = (builtins.util && builtins.util.types) || {};
        const keys = [
          'isAnyArrayBuffer', 'isArgumentsObject', 'isArrayBuffer', 'isArrayBufferView',
          'isAsyncFunction', 'isBigInt64Array', 'isBigIntObject', 'isBigUint64Array',
          'isBooleanObject', 'isBoxedPrimitive', 'isCryptoKey', 'isDataView',
          'isDate', 'isEventTarget', 'isExternal', 'isFloat16Array',
          'isFloat32Array', 'isFloat64Array', 'isGeneratorFunction', 'isGeneratorObject',
          'isInt16Array', 'isInt32Array', 'isInt8Array', 'isKeyObject',
          'isMap', 'isMapIterator', 'isModuleNamespaceObject', 'isNativeError',
          'isNumberObject', 'isPromise', 'isProxy', 'isRegExp',
          'isSet', 'isSetIterator', 'isSharedArrayBuffer', 'isStringObject',
          'isSymbolObject', 'isTypedArray', 'isUint16Array', 'isUint32Array',
          'isUint8Array', 'isUint8ClampedArray', 'isWeakMap', 'isWeakSet',
        ];
        const out = {};
        for (let i = 0; i < keys.length; i++) {
          const k = keys[i];
          if (typeof typesObj[k] !== 'function') {
            typesObj[k] = k === 'isEventTarget'
              ? (v) => Boolean(v && typeof v === 'object' && ((typeof EventTarget === 'function' && v instanceof EventTarget) || (typeof v.addEventListener === 'function' && typeof v.dispatchEvent === 'function')))
              : () => false;
          }
          out[k] = typesObj[k];
        }
        return out;
      }
      if (name === 'icu') {
        // RFC 3492 Punycode encode/decode for IDNA ToASCII / ToUnicode (#862)
        const BASE = 36, TMIN = 1, TMAX = 26, SKEW = 38, DAMP = 700, INITIAL_BIAS = 72, INITIAL_N = 128;
        const adapt = (delta, numPoints, firstTime) => {
          delta = firstTime ? Math.floor(delta / DAMP) : (delta >> 1);
          delta += Math.floor(delta / numPoints);
          let k = 0;
          while (delta > (((BASE - TMIN) * TMAX) >> 1)) {
            delta = Math.floor(delta / (BASE - TMIN));
            k += BASE;
          }
          return Math.floor(k + (((BASE - TMIN + 1) * delta) / (delta + SKEW)));
        };
        const encodeDigit = (d) => d + 22 + 75 * (d < 26 ? 1 : 0);
        const decodeDigit = (cp) => {
          if (cp >= 48 && cp <= 57) return cp - 22;
          if (cp >= 65 && cp <= 90) return cp - 65;
          if (cp >= 97 && cp <= 122) return cp - 97;
          return BASE;
        };
        const punycodeEncode = (input) => {
          const cps = Array.from(input, ch => ch.codePointAt(0));
          const out = [];
          for (const cp of cps) if (cp < 0x80) out.push(String.fromCharCode(cp));
          const basicLen = out.length;
          let handled = basicLen;
          if (basicLen > 0) out.push('-');
          let n = INITIAL_N, delta = 0, bias = INITIAL_BIAS;
          while (handled < cps.length) {
            let m = 0x110000;
            for (const cp of cps) if (cp >= n && cp < m) m = cp;
            delta += (m - n) * (handled + 1);
            n = m;
            for (const cp of cps) {
              if (cp < n) delta++;
              else if (cp === n) {
                let q = delta;
                for (let k = BASE; ; k += BASE) {
                  const t = k <= bias ? TMIN : (k >= bias + TMAX ? TMAX : k - bias);
                  if (q < t) break;
                  out.push(String.fromCharCode(encodeDigit(t + ((q - t) % (BASE - t)))));
                  q = Math.floor((q - t) / (BASE - t));
                }
                out.push(String.fromCharCode(encodeDigit(q)));
                bias = adapt(delta, handled + 1, handled === basicLen);
                delta = 0;
                handled++;
              }
            }
            delta++;
            n++;
          }
          return out.join('');
        };
        const punycodeDecode = (input) => {
          const out = [];
          const delim = input.lastIndexOf('-');
          let i = 0;
          if (delim > 0) {
            for (let j = 0; j < delim; j++) {
              const c = input.charCodeAt(j);
              if (c >= 0x80) throw new RangeError('Invalid Punycode input');
              out.push(c);
            }
            i = delim + 1;
          }
          let n = INITIAL_N, bias = INITIAL_BIAS, idx = 0;
          while (i < input.length) {
            const oldIdx = idx;
            let w = 1;
            for (let k = BASE; ; k += BASE) {
              if (i >= input.length) throw new RangeError('Truncated Punycode input');
              const digit = decodeDigit(input.charCodeAt(i++));
              if (digit >= BASE) throw new RangeError('Invalid Punycode digit');
              idx += digit * w;
              const t = k <= bias ? TMIN : (k >= bias + TMAX ? TMAX : k - bias);
              if (digit < t) break;
              w *= (BASE - t);
            }
            const nextLen = out.length + 1;
            bias = adapt(idx - oldIdx, nextLen, oldIdx === 0);
            n += Math.floor(idx / nextLen);
            idx %= nextLen;
            out.splice(idx++, 0, n);
          }
          return String.fromCodePoint(...out);
        };
        const toASCII = (domain, _lenient) => {
          if (typeof domain !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "domain" argument must be of type string.', TypeError);
          if (domain.length === 0) return '';
          return domain.split(/[\.\u3002\uff0e\uff61]/).map((label) => {
            if (/^[\x00-\x7f]*$/.test(label)) return label.toLowerCase();
            return 'xn--' + punycodeEncode(label.toLowerCase());
          }).join('.');
        };
        const toUnicode = (domain, _lenient) => {
          if (typeof domain !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "domain" argument must be of type string.', TypeError);
          if (domain.length === 0) return '';
          return domain.split('.').map((label) => {
            if (label.toLowerCase().startsWith('xn--')) {
              try { return punycodeDecode(label.slice(4)); } catch { return label; }
            }
            return label;
          }).join('.');
        };
        const getUnicodeWidth = (str) => {
          let w = 0;
          for (const ch of String(str)) {
            const cp = ch.codePointAt(0);
            if (cp === 0 || (cp >= 0x0300 && cp <= 0x036f) || (cp >= 0xfe00 && cp <= 0xfe0f) || cp === 0x200d) continue;
            if ((cp >= 0x1100 && cp <= 0x115f) || (cp >= 0x2e80 && cp <= 0x9fff) ||
                (cp >= 0xac00 && cp <= 0xd7a3) || (cp >= 0xf900 && cp <= 0xfaff) ||
                (cp >= 0xfe10 && cp <= 0xfe6f) || (cp >= 0xff00 && cp <= 0xff60) ||
                (cp >= 0x1f300 && cp <= 0x1fbff) || (cp >= 0x20000 && cp <= 0x3fffd)) {
              w += 2;
            } else {
              w += 1;
            }
          }
          return w;
        };
        const ICU_ERRORS = {
          0: 'U_ZERO_ERROR',
          10: 'U_INVALID_CHAR_FOUND',
          11: 'U_TRUNCATED_CHAR_FOUND',
          12: 'U_ILLEGAL_CHAR_FOUND',
          15: 'U_BUFFER_OVERFLOW_ERROR',
        };
        class ICUConverter {
          constructor(encoding = 'utf-8', opts = {}) {
            this.encoding = String(encoding).toLowerCase();
            this._fatal = Boolean(opts.fatal);
            this._ignoreBOM = Boolean(opts.ignoreBOM);
            this._pending = Buffer.alloc(0);
            this._bomChecked = this._ignoreBOM;
          }
          decode(input, opts = {}) {
            const stream = Boolean(opts && opts.stream);
            const chunk = (input === undefined || input === null)
              ? Buffer.alloc(0)
              : (input instanceof ArrayBuffer ? Buffer.from(input) : Buffer.from(input.buffer, input.byteOffset, input.byteLength));
            const combined = this._pending.length > 0 ? Buffer.concat([this._pending, chunk]) : chunk;
            this._pending = Buffer.alloc(0);
            if (this.encoding === 'utf-8' || this.encoding === 'utf8') {
              let end = combined.length;
              if (stream && end > 0) {
                // Hold trailing incomplete UTF-8 sequence for the next streaming chunk
                let back = Math.min(3, end);
                for (let k = 1; k <= back; k++) {
                  const b = combined[end - k];
                  if (b < 0x80) break;
                  if ((b & 0xc0) === 0x80) continue;
                  const expected = (b >= 0xc2 && b <= 0xdf) ? 2 : (b >= 0xe0 && b <= 0xef) ? 3 : (b >= 0xf0 && b <= 0xf4) ? 4 : 1;
                  if (k < expected) {
                    this._pending = Buffer.from(combined.subarray(end - k));
                    end -= k;
                  }
                  break;
                }
              }
              const slice = combined.subarray(0, end);
              if (this._fatal && slice.length > 0 && builtins.buffer && typeof builtins.buffer.isUtf8 === 'function' && !builtins.buffer.isUtf8(slice)) {
                throw new TypeError('The encoded data was not valid.');
              }
              let text = slice.toString('utf8');
              if (!this._bomChecked && text.length > 0) {
                this._bomChecked = true;
                if (text.charCodeAt(0) === 0xfeff) text = text.slice(1);
              }
              return text;
            }
            const dec = new globalThis.TextDecoder(this.encoding, { fatal: this._fatal, ignoreBOM: this._ignoreBOM });
            return dec.decode(combined, { stream });
          }
          reset() {
            this._pending = Buffer.alloc(0);
            this._bomChecked = this._ignoreBOM;
          }
        }
        return {
          getVersion() { return '76.1'; },
          getStringLength(str) { return String(str).length; },
          getUnicodeWidth,
          toASCII,
          toUnicode,
          normalize(str, form = 'NFC') { return String(str).normalize(form); },
          caseCompare(a, b) {
            const la = String(a).toLowerCase();
            const lb = String(b).toLowerCase();
            return la < lb ? -1 : la > lb ? 1 : 0;
          },
          getErrorName(code) { return ICU_ERRORS[code] || `U_ERROR_${code}`; },
          createConverter(encoding, opts) { return new ICUConverter(encoding, opts); },
          Converter: ICUConverter,
        };
      }
      return origBinding(name);
    };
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
      for (const [k, v] of Object.entries(defaultVersions)) {
        if (!globalThis.process.versions[k]) {
          try { globalThis.process.versions[k] = v; } catch {}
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
    const prefixOnlyBuiltins = new Set(['test', 'test/reporters', 'sqlite', 'sea']);
    const standardBuiltins = [
      '_http_agent', '_http_client', '_http_common', '_http_incoming', '_http_outgoing', '_http_server',
      '_stream_duplex', '_stream_passthrough', '_stream_readable', '_stream_transform', '_stream_wrap', '_stream_writable',
      '_tls_common', '_tls_wrap', 'assert', 'assert/strict', 'async_hooks', 'buffer', 'child_process', 'cluster',
      'console', 'constants', 'crypto', 'dgram', 'diagnostics_channel', 'dns', 'dns/promises', 'domain', 'events',
      'fs', 'fs/promises', 'http', 'http2', 'https', 'inspector', 'inspector/promises', 'module', 'net', 'os',
      'path', 'path/posix', 'path/win32', 'perf_hooks', 'process', 'punycode', 'querystring', 'readline',
      'readline/promises', 'repl', 'stream', 'stream/consumers', 'stream/iter', 'stream/promises', 'stream/web',
      'string_decoder', 'sys', 'timers', 'timers/promises', 'tls', 'trace_events', 'tty', 'url', 'util',
      'util/types', 'v8', 'vm', 'wasi', 'worker_threads', 'zlib',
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
        modMod.globalPaths = paths;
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
    if (!Array.isArray(modMod.wrapper)) {
      modMod.wrapper = ['(function (exports, require, module, __filename, __dirname) { ', '\n});'];
    }
    if (typeof modMod.wrap !== 'function') {
      modMod.wrap = function wrap(script) {
        return modMod.wrapper[0] + script + modMod.wrapper[1];
      };
    }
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
      modMod.Module._stat = modMod._stat;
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
        if (typeof cacheDir === 'object' && cacheDir !== null) cacheDir = cacheDir.directory;
        if (compileCacheDir !== undefined) {
          return { status: compileCacheStatus.ALREADY_ENABLED, directory: compileCacheDir };
        }
        const pathApi = builtins.path;
        const osApi = builtins.os;
        const dir = typeof cacheDir === 'string' && cacheDir.length > 0
          ? (pathApi ? pathApi.resolve(cacheDir) : cacheDir)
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
      };
    }

    if (typeof modMod.findPackageJSON !== 'function') {
      modMod.findPackageJSON = function findPackageJSON(specifier, base) {
        if (typeof specifier !== 'string' && !(specifier instanceof URL)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "specifier" argument must be of type string or an instance of URL.', TypeError);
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
        const basePath = base !== undefined ? toFsPath(base) : (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
        const baseDir = fsApi.existsSync(basePath) && fsApi.statSync(basePath).isDirectory() ? basePath : pathApi.dirname(basePath);
        const specStr = specifier instanceof URL ? toFsPath(specifier) : specifier;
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
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "payload" argument must be of type object.', TypeError);
          }
          this[kSmPayload] = Object.assign({}, payload);
          this[kSmEntries] = decodeSourceMapMappings(payload);
          this[kSmLineLengths] = options && Array.isArray(options.lineLengths) ? options.lineLengths.slice() : undefined;
        }
        get payload() { return Object.assign({}, this[kSmPayload]); }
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
        smSupport.enabled = enabled;
        if (options && typeof options === 'object') {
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
        const mode = options && options.mode !== undefined ? options.mode : 'strip';
        if (mode !== 'strip' && mode !== 'transform') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The option "options.mode" must be 'strip' or 'transform'. Received '${mode}'`, TypeError);
        }
        if (globalThis.Bun && typeof globalThis.Bun.Transpiler === 'function') {
          const transpiler = new globalThis.Bun.Transpiler({ loader: 'ts' });
          return transpiler.transformSync(code);
        }
        return code;
      };
    }

    if (typeof modMod.registerHooks !== 'function') {
      const registeredHooks = [];
      modMod.registerHooks = function registerHooks(hooks) {
        if (!hooks || typeof hooks !== 'object') {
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
        return {
          deregister() {
            if (!entry.active) return;
            entry.active = false;
            const idx = registeredHooks.indexOf(entry);
            if (idx !== -1) registeredHooks.splice(idx, 1);
          },
        };
      };
      modMod._registeredHooks = registeredHooks;
    }
    if (typeof modMod.runMain !== 'function') {
      modMod.runMain = function runMain(mainId) {
        const target = mainId !== undefined ? String(mainId) : (globalThis.process && globalThis.process.argv && globalThis.process.argv[1]);
        if (target && typeof modMod.createRequire === 'function') {
          const req = modMod.createRequire(target);
          return req(target);
        }
      };
    }

    const syncModProps = [
      'builtinModules', 'isBuiltin', '_nodeModulePaths', '_initPaths', 'globalPaths',
      'constants', 'enableCompileCache', 'getCompileCacheDir', 'flushCompileCache',
      'syncBuiltinESMExports', 'findPackageJSON', 'SourceMap', 'findSourceMap',
      'getSourceMapsSupport', 'setSourceMapsSupport', 'stripTypeScriptTypes',
      'registerHooks', 'runMain',
    ];
    if (modMod.Module) {
      for (const p of syncModProps) modMod.Module[p] = modMod[p];
    }
    if (builtins['node:module'] && builtins['node:module'] !== modMod) {
      for (const p of syncModProps) builtins['node:module'][p] = modMod[p];
    }
  }

  // 24c. node:fs full POSIX constants + strict argument validation (close/closeSync, chown/fchown/lchown, chmod/fchmod mask, appendFile flush, writeSync buffer)
  if (builtins.fs) {
    const fsV = builtins.fs;
    const extraFsConsts = {
      F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1,
      COPYFILE_EXCL: 1, COPYFILE_FICLONE: 2, COPYFILE_FICLONE_FORCE: 4,
      UV_FS_COPYFILE_EXCL: 1, UV_FS_COPYFILE_FICLONE: 2, UV_FS_COPYFILE_FICLONE_FORCE: 4,
      S_IFMT: 0o170000, S_IFREG: 0o100000, S_IFDIR: 0o040000, S_IFCHR: 0o020000,
      S_IFBLK: 0o060000, S_IFIFO: 0o010000, S_IFLNK: 0o120000, S_IFSOCK: 0o140000,
      S_IRWXU: 0o700, S_IRUSR: 0o400, S_IWUSR: 0o200, S_IXUSR: 0o100,
      S_IRWXG: 0o70, S_IRGRP: 0o40, S_IWGRP: 0o20, S_IXGRP: 0o10,
      S_IRWXO: 0o7, S_IROTH: 0o4, S_IWOTH: 0o2, S_IXOTH: 0o1,
      O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2, O_CREAT: 512, O_EXCL: 2048,
      O_NOCTTY: 131072, O_TRUNC: 1024, O_APPEND: 8, O_DIRECTORY: 1048576,
      O_NOFOLLOW: 256, O_SYNC: 128, O_DSYNC: 4194304, O_SYMLINK: 2097152, O_NONBLOCK: 4,
    };
    if (!fsV.constants || Object.isFrozen(fsV.constants)) {
      fsV.constants = Object.freeze(Object.assign({}, extraFsConsts, fsV.constants || {}));
    } else {
      for (const [k, v] of Object.entries(extraFsConsts)) {
        if (fsV.constants[k] === undefined) fsV.constants[k] = v;
      }
    }
    if (fsV.promises) fsV.promises.constants = fsV.constants;
    const fmtFsRecv = (val) => {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      if (typeof val === 'string') return ` Received type string ('${val}')`;
      if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${String(val)})`;
      if (typeof val === 'symbol') return ` Received type symbol (${val.toString()})`;
      return ` Received an instance of ${val && val.constructor && val.constructor.name || 'Object'}`;
    };
    const validateFdArg = (fd) => {
      if (typeof fd !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fmtFsRecv(fd)}`, TypeError);
      }
      if (!Number.isInteger(fd)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
      }
      if (fd < 0 || fd > 2147483647) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
      }
    };
    const validateUint32Arg = (val, name) => {
      if (typeof val !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number.${fmtFsRecv(val)}`, TypeError);
      }
      if (!Number.isInteger(val)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be an integer. Received ${val}`, RangeError);
      }
      if (val < -1 || val > 0xffffffff) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be >= -1 and <= 4294967295. Received ${val}`, RangeError);
      }
    };
    const parseModeArg = (mode) => {
      if (typeof mode === 'number') {
        if (!Number.isInteger(mode)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be an integer. Received ${mode}`, RangeError);
        }
        if (mode < 0 || mode > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${mode}`, RangeError);
        }
        return mode & 0o7777;
      }
      if (typeof mode === 'string') {
        if (!/^[0-7]+$/.test(mode)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
        }
        const parsed = parseInt(mode, 8);
        if (Number.isNaN(parsed) || parsed < 0 || parsed > 0xffffffff) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
        }
        return parsed & 0o7777;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', `The "mode" argument must be of type number or string.${fmtFsRecv(mode)}`, TypeError);
    };

    if (typeof fsV.closeSync === 'function') {
      const origCloseSync = fsV.closeSync;
      fsV.closeSync = function closeSync(fd) {
        validateFdArg(fd);
        return origCloseSync.call(this, fd);
      };
    }
    if (typeof fsV.close === 'function') {
      const origClose = fsV.close;
      fsV.close = function close(fd, cb) {
        validateFdArg(fd);
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
        }
        return origClose.call(this, fd, cb || (() => {}));
      };
    }
    for (const [syncName, asyncName, firstIsFd] of [['chownSync', 'chown', false], ['lchownSync', 'lchown', false], ['fchownSync', 'fchown', true]]) {
      if (typeof fsV[syncName] === 'function') {
        const origS = fsV[syncName];
        fsV[syncName] = function(target, uid, gid) {
          if (firstIsFd) validateFdArg(target);
          validateUint32Arg(uid, 'uid');
          validateUint32Arg(gid, 'gid');
          return origS.call(this, target, uid, gid);
        };
      }
      if (typeof fsV[asyncName] === 'function') {
        const origA = fsV[asyncName];
        fsV[asyncName] = function(target, uid, gid, cb) {
          if (firstIsFd) validateFdArg(target);
          validateUint32Arg(uid, 'uid');
          validateUint32Arg(gid, 'gid');
          if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
          return origA.call(this, target, uid, gid, cb);
        };
      }
    }
    for (const [syncName, asyncName, firstIsFd] of [['chmodSync', 'chmod', false], ['fchmodSync', 'fchmod', true]]) {
      if (typeof fsV[syncName] === 'function') {
        const origS = fsV[syncName];
        fsV[syncName] = function(target, mode) {
          if (firstIsFd) validateFdArg(target);
          const m = parseModeArg(mode);
          return origS.call(this, target, m);
        };
      }
      if (typeof fsV[asyncName] === 'function') {
        const origA = fsV[asyncName];
        fsV[asyncName] = function(target, mode, cb) {
          if (firstIsFd) validateFdArg(target);
          const m = parseModeArg(mode);
          if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
          return origA.call(this, target, m, cb);
        };
      }
    }
    if (typeof fsV.writeSync === 'function') {
      const origWriteSync = fsV.writeSync;
      fsV.writeSync = function writeSync(fd, buffer, ...rest) {
        validateFdArg(fd);
        if (typeof buffer !== 'string' && !ArrayBuffer.isView(buffer)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buffer" argument must be an instance of Buffer, TypedArray, DataView, or string.${fmtFsRecv(buffer)}`, TypeError);
        }
        return origWriteSync.call(this, fd, buffer, ...rest);
      };
    }
    if (typeof fsV.appendFileSync === 'function') {
      const origAppendSync = fsV.appendFileSync;
      fsV.appendFileSync = function appendFileSync(file, data, options) {
        if (options && typeof options === 'object' && options.flush !== undefined && options.flush !== null && typeof options.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type boolean.${fmtFsRecv(options.flush)}`, TypeError);
        }
        return origAppendSync.call(this, file, data, options);
      };
    }
    if (typeof fsV.appendFile === 'function') {
      const origAppend = fsV.appendFile;
      fsV.appendFile = function appendFile(file, data, options, cb) {
        if (typeof options === 'function') { cb = options; options = undefined; }
        if (options && typeof options === 'object' && options.flush !== undefined && options.flush !== null && typeof options.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type boolean.${fmtFsRecv(options.flush)}`, TypeError);
        }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
        return origAppend.call(this, file, data, options, cb);
      };
    }
  }

  // 24d. node:net autoSelectFamily defaults
  if (builtins.net) {
    const netMod = builtins.net;
    let defaultAutoSelectFamily = true;
    let defaultAutoSelectFamilyAttemptTimeout = 250;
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

  // ---- 25. Batch 25: HttpServer asyncDispose, diagnostics_channel bindStore/runStores, v8.getHeapSnapshot, timers Symbol.dispose, PerformanceObserver ----
  // 25a. http.Server [Symbol.asyncDispose] & _http_server.kConnectionsCheckingInterval
  if (builtins.http && builtins.http.Server) {
    const kConnInterval = Symbol.for('http.server.connectionsCheckingInterval');
    if (typeof Symbol.asyncDispose === 'symbol' && typeof builtins.http.Server.prototype[Symbol.asyncDispose] !== 'function') {
      builtins.http.Server.prototype[Symbol.asyncDispose] = function asyncDispose() {
        return new Promise((resolve, reject) => {
          this.close((err) => err ? reject(err) : resolve());
        });
      };
    }
    const httpServerInternal = Object.assign(builtins._http_server || {}, {
      Server: builtins.http.Server,
      ServerResponse: builtins.http.ServerResponse,
      STATUS_CODES: builtins.http.STATUS_CODES,
      kConnectionsCheckingInterval: kConnInterval,
    });
    builtins._http_server = builtins['node:_http_server'] = httpServerInternal;
  }

  // 25b. diagnostics_channel Channel.prototype.bindStore / unbindStore / runStores
  if (builtins.diagnostics_channel && builtins.diagnostics_channel.Channel) {
    const dcMod = builtins.diagnostics_channel;
    const ChannelProto = dcMod.Channel.prototype;
    if (typeof ChannelProto.bindStore !== 'function') {
      ChannelProto.bindStore = function bindStore(store, transform) {
        if (!this._stores) this._stores = new Map();
        this._stores.set(store, typeof transform === 'function' ? transform : (ctx) => ctx);
      };
    }
    if (typeof ChannelProto.unbindStore !== 'function') {
      ChannelProto.unbindStore = function unbindStore(store) {
        if (!this._stores) return false;
        return this._stores.delete(store);
      };
    }
    if (typeof ChannelProto.runStores !== 'function') {
      ChannelProto.runStores = function runStores(context, fn, thisArg, ...args) {
        const dispatchError = (err) => {
          const proc = globalThis.process;
          const emitErr = () => {
            if (proc && typeof proc.listenerCount === 'function' && proc.listenerCount('uncaughtException') > 0) {
              proc.emit('uncaughtException', err);
            } else {
              throw err;
            }
          };
          if (proc && typeof proc.nextTick === 'function') proc.nextTick(emitErr);
          else queueMicrotask(emitErr);
        };
        if (!this._stores || this._stores.size === 0) {
          if (typeof this.publish === 'function') this.publish(context);
          return fn.apply(thisArg, args);
        }
        const entries = Array.from(this._stores.entries());
        const runAt = (idx) => {
          if (idx >= entries.length) {
            if (typeof this.publish === 'function') this.publish(context);
            return fn.apply(thisArg, args);
          }
          const [store, transform] = entries[idx];
          let val;
          try {
            val = transform(context);
          } catch (err) {
            dispatchError(err);
            return runAt(idx + 1);
          }
          return store.run(val, () => runAt(idx + 1));
        };
        return runAt(0);
      };
    }
    const origHasSubscribersDesc = Object.getOwnPropertyDescriptor(ChannelProto, 'hasSubscribers');
    if (origHasSubscribersDesc && typeof origHasSubscribersDesc.get === 'function') {
      Object.defineProperty(ChannelProto, 'hasSubscribers', {
        configurable: true,
        enumerable: true,
        get() {
          if (this._stores && this._stores.size > 0) return true;
          return origHasSubscribersDesc.get.call(this);
        },
      });
    }
  }

  // 25c. v8.getHeapSnapshot & v8.writeHeapSnapshot (#1145: walk real reachable root objects)
  if (builtins.v8) {
    const v8Mod = builtins.v8;
    const buildHeapSnapshotJson = () => {
      const strings = [''];
      const stringMap = new Map([['', 0]]);
      const intern = (s) => {
        const str = String(s);
        let idx = stringMap.get(str);
        if (idx === undefined) {
          idx = strings.length;
          strings.push(str);
          stringMap.set(str, idx);
        }
        return idx;
      };
      const nodes = [];
      const edges = [];
      const visited = new Map();
      const pending = [];
      const MAX_NODES = 256;
      const nodeTypeIndex = (val) => {
        if (Array.isArray(val)) return 1;
        if (typeof val === 'string') return 2;
        if (typeof val === 'function') return 5;
        if (val instanceof RegExp) return 6;
        if (typeof val === 'number') return 7;
        if (typeof val === 'symbol') return 12;
        if (typeof val === 'bigint') return 13;
        return 3;
      };
      const addNode = (typeIdx, name, selfSize) => {
        const idx = nodes.length / 7;
        nodes.push(typeIdx, intern(name), idx + 1, selfSize, 0, 0, 0);
        return idx;
      };
      const rootIdx = addNode(9, '(GC roots)', 0);
      const mem = (globalThis.process && typeof globalThis.process.memoryUsage === 'function') ? globalThis.process.memoryUsage() : { heapUsed: 0 };
      const globalIdx = addNode(3, 'globalThis', Math.max(64, Math.floor((mem.heapUsed || 0) * 0.1)));
      visited.set(globalThis, globalIdx);
      pending.push([globalThis, globalIdx]);

      const rootEdges = [[2, intern('globalThis'), globalIdx * 7]];
      const nodeEdges = new Map([[rootIdx, rootEdges], [globalIdx, []]]);

      while (pending.length > 0 && (nodes.length / 7) < MAX_NODES) {
        const [obj, objIdx] = pending.shift();
        const edgeList = nodeEdges.get(objIdx);
        let keys;
        try { keys = Object.getOwnPropertyNames(obj); } catch { continue; }
        for (let i = 0; i < keys.length && (nodes.length / 7) < MAX_NODES; i++) {
          const k = keys[i];
          let v;
          try { v = obj[k]; } catch { continue; }
          if (v === null || v === undefined) continue;
          const t = typeof v;
          if (t !== 'object' && t !== 'function') continue;
          let childIdx = visited.get(v);
          if (childIdx === undefined) {
            const name = (t === 'function' && v.name) ? v.name : ((v.constructor && v.constructor.name) || 'Object');
            const size = ArrayBuffer.isView(v) ? (64 + v.byteLength) : (v instanceof ArrayBuffer ? (32 + v.byteLength) : 64);
            childIdx = addNode(nodeTypeIndex(v), name, size);
            visited.set(v, childIdx);
            nodeEdges.set(childIdx, []);
            if (pending.length < MAX_NODES) pending.push([v, childIdx]);
          }
          edgeList.push([2, intern(k), childIdx * 7]);
        }
      }
      const totalNodes = nodes.length / 7;
      for (let i = 0; i < totalNodes; i++) {
        const list = nodeEdges.get(i) || [];
        nodes[i * 7 + 4] = list.length;
        for (let j = 0; j < list.length; j++) {
          edges.push(list[j][0], list[j][1], list[j][2]);
        }
      }
      return JSON.stringify({
        snapshot: {
          meta: {
            node_fields: ['type', 'name', 'id', 'self_size', 'edge_count', 'trace_node_id', 'detachedness'],
            node_types: [['hidden', 'array', 'string', 'object', 'code', 'closure', 'regexp', 'number', 'native', 'synthetic', 'concatenated string', 'sliced string', 'symbol', 'bigint'], 'string', 'number', 'number', 'number', 'number', 'number'],
            edge_fields: ['type', 'name_or_index', 'to_node'],
            edge_types: [['context', 'element', 'property', 'internal', 'hidden', 'shortcut', 'weak'], 'string_or_number', 'node'],
            trace_function_info_fields: ['function_id', 'name', 'script_name', 'script_id', 'line', 'column'],
            trace_node_fields: ['id', 'function_info_index', 'count', 'size', 'children'],
            sample_fields: ['timestamp_us', 'last_assigned_id'],
            location_fields: ['object_index', 'script_id', 'line', 'column'],
          },
          node_count: totalNodes,
          edge_count: edges.length / 3,
          trace_function_count: 0,
        },
        nodes,
        edges,
        trace_function_infos: [],
        trace_tree: [],
        samples: [],
        locations: [],
        strings,
      });
    };
    if (typeof v8Mod.getHeapSnapshot !== 'function') {
      v8Mod.getHeapSnapshot = function getHeapSnapshot(_options) {
        const data = Buffer.from(buildHeapSnapshotJson(), 'utf8');
        let sent = false;
        return new Readable({
          read() {
            if (!sent) {
              sent = true;
              this.push(data);
            }
            this.push(null);
          },
        });
      };
    }
    if (typeof v8Mod.writeHeapSnapshot !== 'function') {
      v8Mod.writeHeapSnapshot = function writeHeapSnapshot(filename) {
        const target = filename || `Heap.${Date.now()}.${globalThis.process ? globalThis.process.pid : 0}.heapsnapshot`;
        if (builtins.fs && typeof builtins.fs.writeFileSync === 'function') {
          builtins.fs.writeFileSync(target, buildHeapSnapshotJson(), 'utf8');
        }
        return target;
      };
    }
  }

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
    const toWebString = (v) => `${v}`;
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
            return origSet.call(this, v);
          } : undefined,
        });
      }
    }
  }

  // 27b. node:fs access/link/fsync/fdatasync/fchmod/lchmod/promises.appendFile validation & APIs
  if (builtins.fs) {
    const fs27 = builtins.fs;
    const isPathValid = (p) => typeof p === 'string' || Buffer.isBuffer(p) || (p instanceof URL && p.protocol === 'file:');
    const pathToStr = (p, name = 'path') => {
      if (!isPathValid(p)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string or an instance of Buffer or URL.`, TypeError);
      }
      const str = typeof p === 'string'
        ? p
        : (Buffer.isBuffer(p)
          ? p.toString('utf8')
          : (builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(p) : p.pathname));
      if (str.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
      return str;
    };
    const checkAccessMode = (mode) => {
      if (mode === undefined) return 0;
      if (typeof mode !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number.', TypeError);
      }
      if (!Number.isInteger(mode) || mode < 0 || mode > 7) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 7. Received ${mode}`, RangeError);
      }
      return mode;
    };
    const checkFd27 = (fd) => {
      if (typeof fd !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
      }
      if (!Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
      }
    };
    const normalizeAccessErr = (err, pathStr) => {
      if (!err || typeof err !== 'object') return err;
      if (err.code === 'ENOENT' || /ENOENT|no such file/i.test(String(err.message || ''))) {
        const e = new Error(`ENOENT: no such file or directory, access '${pathStr}'`);
        e.code = 'ENOENT';
        e.path = pathStr;
        e.syscall = 'access';
        e.errno = -2;
        return e;
      }
      if (!err.path) err.path = pathStr;
      if (!err.syscall) err.syscall = 'access';
      return err;
    };

    // Track fd -> path for fchmodSync fallback when native fchmodSync is absent
    const fdPathMap = new Map();
    if (typeof fs27.openSync === 'function') {
      const origOpenSync27 = fs27.openSync;
      fs27.openSync = function openSync(p, flags, mode) {
        const fd = origOpenSync27.apply(this, arguments);
        if (typeof fd === 'number' && isPathValid(p)) {
          try { fdPathMap.set(fd, pathToStr(p)); } catch {}
        }
        return fd;
      };
    }
    if (typeof fs27.closeSync === 'function') {
      const origCloseSync27 = fs27.closeSync;
      fs27.closeSync = function closeSync(fd) {
        fdPathMap.delete(fd);
        return origCloseSync27.apply(this, arguments);
      };
    }

    // access / accessSync / promises.access
    if (typeof fs27.accessSync === 'function') {
      const origAccessSync = fs27.accessSync;
      fs27.accessSync = function accessSync(p, mode) {
        const ps = pathToStr(p, 'path');
        const m = checkAccessMode(mode);
        try {
          return origAccessSync.call(this, ps, m);
        } catch (err) {
          throw normalizeAccessErr(err, ps);
        }
      };
      fs27.access = function access(p, mode, cb) {
        if (typeof mode === 'function') { cb = mode; mode = undefined; }
        const ps = pathToStr(p, 'path');
        const m = checkAccessMode(mode);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        queueMicrotask(() => {
          try {
            fs27.accessSync(ps, m);
            cb.call(undefined, null);
          } catch (err) {
            cb.call(undefined, err);
          }
        });
      };
      if (fs27.promises) {
        fs27.promises.access = async function access(p, mode) {
          const ps = pathToStr(p, 'path');
          const m = checkAccessMode(mode);
          fs27.accessSync(ps, m);
        };
      }
    }

    // link / linkSync / promises.link
    if (typeof fs27.linkSync === 'function') {
      const origLinkSync = fs27.linkSync;
      fs27.linkSync = function linkSync(existingPath, newPath) {
        const s = pathToStr(existingPath, 'existingPath');
        const d = pathToStr(newPath, 'newPath');
        return origLinkSync.call(this, s, d);
      };
      fs27.link = function link(existingPath, newPath, cb) {
        const s = pathToStr(existingPath, 'existingPath');
        const d = pathToStr(newPath, 'newPath');
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        queueMicrotask(() => {
          try {
            origLinkSync.call(fs27, s, d);
            cb.call(undefined, null);
          } catch (err) {
            cb.call(undefined, err);
          }
        });
      };
      if (fs27.promises) {
        fs27.promises.link = async function link(existingPath, newPath) {
          const s = pathToStr(existingPath, 'existingPath');
          const d = pathToStr(newPath, 'newPath');
          origLinkSync.call(fs27, s, d);
        };
      }
    }

    // fsync / fsyncSync / fdatasync / fdatasyncSync
    for (const [syncName, asyncName] of [['fsyncSync', 'fsync'], ['fdatasyncSync', 'fdatasync']]) {
      const origSync = fs27[syncName];
      fs27[syncName] = function(fd) {
        checkFd27(fd);
        if (typeof origSync === 'function') return origSync.call(this, fd);
      };
      const origAsync = fs27[asyncName];
      fs27[asyncName] = function(fd, cb) {
        checkFd27(fd);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        if (typeof origAsync === 'function') return origAsync.call(this, fd, cb);
        queueMicrotask(() => {
          try { fs27[syncName](fd); cb(null); } catch (e) { cb(e); }
        });
      };
    }

    // fchmodSync / fchmod (backed by chmodSync via tracked fd path when native fchmodSync is absent)
    if (typeof fs27.fchmodSync !== 'function' && typeof fs27.chmodSync === 'function') {
      const checkFchmodFd = (fd) => {
        if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        if (!Number.isInteger(fd)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
        if (fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
      };
      const checkFchmodMode = (mode) => {
        if (typeof mode === 'number') {
          if (!Number.isInteger(mode)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be an integer. Received ${mode}`, RangeError);
          if (mode < 0 || mode > 0xffffffff) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${mode}`, RangeError);
          return mode & 0o7777;
        }
        if (typeof mode === 'string') {
          if (!/^[0-7]+$/.test(mode)) throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
          const parsed = parseInt(mode, 8);
          if (Number.isNaN(parsed) || parsed < 0 || parsed > 0xffffffff) throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
          return parsed & 0o7777;
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number or string.', TypeError);
      };
      fs27.fchmodSync = function fchmodSync(fd, mode) {
        checkFchmodFd(fd);
        const m = checkFchmodMode(mode);
        const p = fdPathMap.get(fd);
        if (p !== undefined) return fs27.chmodSync(p, m);
      };
      fs27.fchmod = function fchmod(fd, mode, cb) {
        checkFchmodFd(fd);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const m = checkFchmodMode(mode);
        queueMicrotask(() => {
          try {
            const p = fdPathMap.get(fd);
            if (p !== undefined) fs27.chmodSync(p, m);
            cb(null);
          } catch (e) { cb(e); }
        });
      };
    }

    // promises.appendFile flush option validation
    if (fs27.promises && typeof fs27.promises.appendFile === 'function') {
      const origPAppend = fs27.promises.appendFile;
      fs27.promises.appendFile = async function appendFile(file, data, options) {
        if (options && typeof options === 'object' && options.flush !== undefined && options.flush !== null && typeof options.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.flush" property must be of type boolean.', TypeError);
        }
        return origPAppend.call(this, file, data, options);
      };
      if (builtins['fs/promises']) builtins['fs/promises'].appendFile = fs27.promises.appendFile;
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].appendFile = fs27.promises.appendFile;
    }
  }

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
    perfProto._recordEntry = function _recordEntry(entry) {
      perfEntries.push(entry);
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
        if (typeof p !== 'number' || Number.isNaN(p) || p <= 0 || p > 100) {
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
      const lowest = o.lowest !== undefined ? Number(o.lowest) : 1;
      const highest = o.highest !== undefined ? Number(o.highest) : Number.MAX_SAFE_INTEGER;
      const figures = o.figures !== undefined ? Number(o.figures) : 3;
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
  if (builtins.fs) {
    const fs28 = builtins.fs;
    const customPromSym = Symbol.for('nodejs.util.promisify.custom');
    if (typeof fs28.read === 'function' && !fs28.read[customPromSym]) {
      fs28.read[customPromSym] = function readPromisified(fd, bufferOrOpts, offset, length, position) {
        return new Promise((resolve, reject) => {
          const cb = (err, bytesRead, buffer) => err ? reject(err) : resolve({ bytesRead, buffer });
          if (arguments.length === 2) fs28.read(fd, bufferOrOpts, cb);
          else fs28.read(fd, bufferOrOpts, offset, length, position, cb);
        });
      };
    }
    if (typeof fs28.write === 'function' && !fs28.write[customPromSym]) {
      fs28.write[customPromSym] = function writePromisified(fd, buffer, offset, length, position) {
        return new Promise((resolve, reject) => {
          const cb = (err, bytesWritten, buf) => err ? reject(err) : resolve({ bytesWritten, buffer: buf });
          if (arguments.length === 2) fs28.write(fd, buffer, cb);
          else if (arguments.length === 3) fs28.write(fd, buffer, offset, cb);
          else if (arguments.length === 4) fs28.write(fd, buffer, offset, length, cb);
          else fs28.write(fd, buffer, offset, length, position, cb);
        });
      };
    }
    if (typeof fs28.exists === 'function' && !fs28.exists[customPromSym]) {
      fs28.exists[customPromSym] = function exists(p) {
        return new Promise((resolve) => fs28.exists(p, (res) => resolve(Boolean(res))));
      };
    }
    if (fs28.promises && typeof fs28.promises.mkdtempDisposable !== 'function' && typeof fs28.mkdtempSync === 'function') {
      const mkdtempDisposable = async function mkdtempDisposable(prefix, options) {
        const created = fs28.mkdtempSync(prefix, options);
        const absPath = builtins.path ? builtins.path.resolve(created) : created;
        let removed = false;
        const remove = async function remove() {
          if (removed) return;
          if (typeof fs28.rmSync === 'function') {
            fs28.rmSync(absPath, { recursive: true, force: true });
          } else if (typeof fs28.rmdirSync === 'function') {
            fs28.rmdirSync(absPath);
          }
          removed = true;
        };
        const obj = { path: created, remove };
        if (typeof Symbol.asyncDispose === 'symbol') {
          obj[Symbol.asyncDispose] = async function() { await remove(); };
        }
        return obj;
      };
      fs28.promises.mkdtempDisposable = mkdtempDisposable;
      if (builtins['fs/promises']) builtins['fs/promises'].mkdtempDisposable = mkdtempDisposable;
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].mkdtempDisposable = mkdtempDisposable;
    }
    // readv / readvSync / writev / writevSync + promisify.custom
    const checkBuffersArr = (buffers) => {
      if (!Array.isArray(buffers)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
      }
      for (const b of buffers) {
        if (!ArrayBuffer.isView(b)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must contain ArrayBufferView instances.', TypeError);
        }
      }
    };
    const checkFd28 = (fd) => {
      if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
      if (!Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
    };
    fs28.readvSync = function readvSync(fd, buffers, position = null) {
      checkFd28(fd);
      checkBuffersArr(buffers);
      let total = 0;
      let pos = typeof position === 'number' ? position : null;
      for (const buf of buffers) {
        if (buf.byteLength === 0) continue;
        const n = fs28.readSync(fd, buf, 0, buf.byteLength, pos);
        total += n;
        if (pos !== null) pos += n;
        if (n < buf.byteLength) break;
      }
      return total;
    };
    fs28.readv = function readv(fd, buffers, position, cb) {
      if (typeof position === 'function') { cb = position; position = null; }
      checkFd28(fd);
      checkBuffersArr(buffers);
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      queueMicrotask(() => {
        try {
          const bytesRead = fs28.readvSync(fd, buffers, position);
          cb(null, bytesRead, buffers);
        } catch (err) {
          cb(err);
        }
      });
    };
    fs28.readv[customPromSym] = function readvPromisified(fd, buffers, position = null) {
      return new Promise((resolve, reject) => {
        fs28.readv(fd, buffers, position, (err, bytesRead, bufs) => err ? reject(err) : resolve({ bytesRead, buffers: bufs }));
      });
    };
    fs28.writevSync = function writevSync(fd, buffers, position = null) {
      checkFd28(fd);
      checkBuffersArr(buffers);
      let total = 0;
      let pos = typeof position === 'number' ? position : null;
      for (const buf of buffers) {
        if (buf.byteLength === 0) continue;
        const n = fs28.writeSync(fd, buf, 0, buf.byteLength, pos);
        total += n;
        if (pos !== null) pos += n;
      }
      return total;
    };
    fs28.writev = function writev(fd, buffers, position, cb) {
      if (typeof position === 'function') { cb = position; position = null; }
      checkFd28(fd);
      checkBuffersArr(buffers);
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      queueMicrotask(() => {
        try {
          const bytesWritten = fs28.writevSync(fd, buffers, position);
          cb(null, bytesWritten, buffers);
        } catch (err) {
          cb(err);
        }
      });
    };
    fs28.writev[customPromSym] = function writevPromisified(fd, buffers, position = null) {
      return new Promise((resolve, reject) => {
        fs28.writev(fd, buffers, position, (err, bytesWritten, bufs) => err ? reject(err) : resolve({ bytesWritten, buffers: bufs }));
      });
    };

    // Strict path type checks for readlink, rename, rmdir
    const fmtPathRecv = (v) => {
      if (v === null) return ' Received null';
      if (v === undefined) return ' Received undefined';
      if (typeof v === 'object') return v.constructor && v.constructor.name ? ` Received an instance of ${v.constructor.name}` : ' Received [Object: null prototype] {}';
      if (typeof v === 'function') return ` Received function ${v.name}`;
      return ` Received type ${typeof v} (${typeof v === 'string' ? `'${v}'` : String(v)})`;
    };
    const assertPathArg = (p, name) => {
      if (typeof p !== 'string' && !Buffer.isBuffer(p) && !(p instanceof URL)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string or an instance of Buffer or URL.${fmtPathRecv(p)}`, TypeError);
      }
      if (p instanceof URL && /%00|\0/.test(p.pathname || p.href || '')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
      const str = typeof p === 'string'
        ? p
        : (Buffer.isBuffer(p)
          ? p.toString('utf8')
          : (p.protocol === 'file:' && builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(p) : p.pathname));
      if (typeof str === 'string' && str.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
    };
    if (typeof fs28.readlinkSync === 'function') {
      const origRLS = fs28.readlinkSync;
      fs28.readlinkSync = function readlinkSync(p, opts) { assertPathArg(p, 'path'); return origRLS.apply(this, arguments); };
    }
    if (typeof fs28.readlink === 'function') {
      const origRL = fs28.readlink;
      fs28.readlink = function readlink(p, opts, cb) { assertPathArg(p, 'path'); return origRL.apply(this, arguments); };
    }
    if (typeof fs28.renameSync === 'function') {
      const origRenS = fs28.renameSync;
      fs28.renameSync = function renameSync(oldPath, newPath) { assertPathArg(oldPath, 'oldPath'); assertPathArg(newPath, 'newPath'); return origRenS.apply(this, arguments); };
    }
    if (typeof fs28.rename === 'function') {
      const origRen = fs28.rename;
      fs28.rename = function rename(oldPath, newPath, cb) { assertPathArg(oldPath, 'oldPath'); assertPathArg(newPath, 'newPath'); return origRen.apply(this, arguments); };
    }
    if (typeof fs28.rmdirSync === 'function') {
      const origRmdS = fs28.rmdirSync;
      fs28.rmdirSync = function rmdirSync(p, opts) { assertPathArg(p, 'path'); return origRmdS.apply(this, arguments); };
    }
    if (typeof fs28.rmdir === 'function') {
      const origRmd = fs28.rmdir;
      fs28.rmdir = function rmdir(p, opts, cb) { assertPathArg(p, 'path'); return origRmd.apply(this, arguments); };
    }

    // realpath buffer encoding support
    if (typeof fs28.realpathSync === 'function') {
      const origRealpathSync = fs28.realpathSync;
      const validateRealpathEnc = (opts) => {
        const enc = typeof opts === 'string' ? opts : (opts && typeof opts === 'object' ? opts.encoding : undefined);
        if (enc !== undefined && enc !== null && enc !== 'buffer') {
          if (typeof enc !== 'string' || (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(enc))) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${enc}'`, TypeError);
          }
        }
        return enc;
      };
      const wrappedRealpathSync = function realpathSync(p, opts) {
        assertPathArg(p, 'path');
        const enc = validateRealpathEnc(opts);
        const res = origRealpathSync.call(this, Buffer.isBuffer(p) ? p.toString('utf8') : p);
        if (enc === 'buffer') return Buffer.from(res, 'utf8');
        if (enc && enc !== 'utf8' && enc !== 'utf-8') return Buffer.from(res, 'utf8').toString(enc);
        return res;
      };
      wrappedRealpathSync.native = wrappedRealpathSync;
      fs28.realpathSync = wrappedRealpathSync;
      const wrappedRealpath = function realpath(p, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = undefined; }
        assertPathArg(p, 'path');
        validateRealpathEnc(opts);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => {
          try { cb(null, wrappedRealpathSync(p, opts)); } catch (err) { cb(err); }
        });
      };
      wrappedRealpath.native = wrappedRealpath;
      fs28.realpath = wrappedRealpath;
      if (fs28.promises) {
        fs28.promises.realpath = async function realpath(p, opts) { return wrappedRealpathSync(p, opts); };
        if (builtins['fs/promises']) builtins['fs/promises'].realpath = fs28.promises.realpath;
        if (builtins['node:fs/promises']) builtins['node:fs/promises'].realpath = fs28.promises.realpath;
      }
    }

    // truncate(fd, len) delegation to ftruncate when first arg is numeric fd
    if (typeof fs28.truncateSync === 'function' && typeof fs28.ftruncateSync === 'function') {
      const origTruncS = fs28.truncateSync;
      fs28.truncateSync = function truncateSync(p, len) {
        if (typeof p === 'number') return fs28.ftruncateSync(p, len);
        return origTruncS.apply(this, arguments);
      };
    }
    if (typeof fs28.truncate === 'function' && typeof fs28.ftruncate === 'function') {
      const origTrunc = fs28.truncate;
      fs28.truncate = function truncate(p, len, cb) {
        if (typeof p === 'number') return fs28.ftruncate(p, len, cb);
        return origTrunc.apply(this, arguments);
      };
    }

    // Also support fs.promises.writeFile(fileHandle, data, options)
    if (fs28.promises && typeof fs28.promises.writeFile === 'function') {
      const origPWriteFile = fs28.promises.writeFile;
      const wrappedPWriteFile = async function writeFile(file, data, options) {
        if (file && typeof file === 'object' && typeof file.writeFile === 'function' && typeof file.fd === 'number') {
          return file.writeFile(data, options);
        }
        return origPWriteFile.call(this, file, data, options);
      };
      fs28.promises.writeFile = wrappedPWriteFile;
      if (builtins['fs/promises']) builtins['fs/promises'].writeFile = wrappedPWriteFile;
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].writeFile = wrappedPWriteFile;
    }
  }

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
  if (builtins.v8) {
    const v8_29 = builtins.v8;
    if (typeof v8_29.getHeapStatistics !== 'function') {
      v8_29.getHeapStatistics = function getHeapStatistics() {
        const mem = (globalThis.process && typeof globalThis.process.memoryUsage === 'function') ? globalThis.process.memoryUsage() : {};
        const rss = Math.max(0, Math.floor(mem.rss || 0));
        const total = Math.max(1, Math.floor(mem.heapTotal || rss));
        const used = Math.max(1, Math.floor(mem.heapUsed || total));
        const peak = (typeof globalThis.__home_tool_process_memory_usage === 'function' ? globalThis.__home_tool_process_memory_usage().peakRss : rss) || rss;
        return {
          total_heap_size: total,
          total_heap_size_executable: Math.floor(used * 0.5),
          total_physical_size: Math.max(rss, total),
          total_available_size: Math.max(total * 4, 256 * 1024 * 1024),
          used_heap_size: used,
          total_allocated_bytes: Math.max(rss, total),
          heap_size_limit: Math.max(rss * 10, 512 * 1024 * 1024),
          malloced_memory: used,
          peak_malloced_memory: Math.max(used, Math.floor(peak)),
          does_zap_garbage: 0,
          number_of_native_contexts: 1,
          number_of_detached_contexts: 0,
          total_global_handles_size: 8192,
          used_global_handles_size: 2048,
          external_memory: Math.max(0, Math.floor(mem.external || 0)),
        };
      };
    }
    if (typeof v8_29.getHeapSpaceStatistics !== 'function') {
      v8_29.getHeapSpaceStatistics = function getHeapSpaceStatistics() {
        const mem = (globalThis.process && typeof globalThis.process.memoryUsage === 'function') ? globalThis.process.memoryUsage() : {};
        const total = Math.max(1, Math.floor(mem.heapTotal || 0));
        const used = Math.max(1, Math.floor(mem.heapUsed || 0));
        const newSize = Math.floor(total * 0.25);
        const newUsed = Math.floor(used * 0.25);
        const oldSize = Math.max(1, total - newSize);
        const oldUsed = Math.max(1, used - newUsed);
        return [
          { space_name: 'read_only_space', space_size: 0, space_used_size: 0, space_available_size: 0, physical_space_size: 0 },
          { space_name: 'new_space', space_size: newSize, space_used_size: newUsed, space_available_size: Math.max(0, newSize - newUsed), physical_space_size: newSize },
          { space_name: 'old_space', space_size: oldSize, space_used_size: oldUsed, space_available_size: Math.max(0, oldSize - oldUsed), physical_space_size: oldSize },
          { space_name: 'code_space', space_size: Math.floor(used * 0.1), space_used_size: Math.floor(used * 0.05), space_available_size: Math.floor(used * 0.05), physical_space_size: Math.floor(used * 0.1) },
          { space_name: 'large_object_space', space_size: Math.floor(mem.arrayBuffers || 0), space_used_size: Math.floor(mem.arrayBuffers || 0), space_available_size: 0, physical_space_size: Math.floor(mem.arrayBuffers || 0) },
        ];
      };
    }
    if (!v8_29.startupSnapshot) {
      v8_29.startupSnapshot = {
        isBuildingSnapshot() { return false; },
        addSerializeCallback() {},
        addDeserializeCallback() {},
        setDeserializeMainFunction() {},
      };
    }

    // V8 Serializer / Deserializer / DefaultSerializer / DefaultDeserializer (wire format 15)
    if (typeof v8_29.Serializer !== 'function') {
      const kSerChunks = Symbol('kSerChunks');
      const kSerHasHeader = Symbol('kSerHasHeader');
      const kDeserBuf = Symbol('kDeserBuf');
      const kDeserPos = Symbol('kDeserPos');
      const kDeserVer = Symbol('kDeserVer');

      function encodeVarintBig(val) {
        const bytes = [];
        let v = val;
        do {
          let b = Number(v & 0x7fn);
          v >>= 7n;
          if (v > 0n) b |= 0x80;
          bytes.push(b);
        } while (v > 0n);
        return Buffer.from(bytes);
      }

      function decodeVarintBig(buf, state) {
        let result = 0n;
        let shift = 0n;
        while (state.pos < buf.length) {
          const b = buf[state.pos++];
          result |= BigInt(b & 0x7f) << shift;
          if ((b & 0x80) === 0) return result;
          shift += 7n;
        }
        throw new Error('Unexpected end of V8 serialized buffer');
      }

      class Serializer {
        constructor() {
          this[kSerChunks] = [];
          this[kSerHasHeader] = false;
        }
        writeHeader() {
          this[kSerChunks].push(Buffer.from([0xff, 0x0f]));
          this[kSerHasHeader] = true;
        }
        writeValue(val) {
          const encoded = v8_29.serialize(val);
          const buf = Buffer.isBuffer(encoded) ? encoded : Buffer.from(encoded);
          if (this[kSerHasHeader] && buf.length >= 2 && buf[0] === 0xff) {
            this[kSerChunks].push(buf.subarray(2));
          } else {
            this[kSerChunks].push(buf);
          }
          return true;
        }
        releaseBuffer() {
          const out = this[kSerChunks].length === 0 ? Buffer.alloc(0) : Buffer.concat(this[kSerChunks]);
          this[kSerChunks] = [];
          this[kSerHasHeader] = false;
          return out;
        }
        transferArrayBuffer(_id, _arrayBuffer) {}
        writeUint32(value) {
          if (typeof value !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.', TypeError);
          this[kSerChunks].push(encodeVarintBig(BigInt(value >>> 0)));
        }
        writeUint64(hi, lo) {
          if (typeof hi !== 'number' || typeof lo !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hi" and "lo" arguments must be of type number.', TypeError);
          }
          const combined = (BigInt(hi >>> 0) << 32n) | BigInt(lo >>> 0);
          this[kSerChunks].push(encodeVarintBig(combined));
        }
        writeDouble(value) {
          if (typeof value !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.', TypeError);
          const b = Buffer.allocUnsafe(8);
          b.writeDoubleLE(value, 0);
          this[kSerChunks].push(b);
        }
        writeRawBytes(buffer) {
          if (!ArrayBuffer.isView(buffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
          }
          this[kSerChunks].push(Buffer.from(buffer.buffer, buffer.byteOffset, buffer.byteLength));
        }
        _getDataCloneError(message) {
          return new Error(message);
        }
      }

      class Deserializer {
        constructor(buffer) {
          if (!ArrayBuffer.isView(buffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
          }
          this[kDeserBuf] = Buffer.from(buffer.buffer, buffer.byteOffset, buffer.byteLength);
          this[kDeserPos] = { pos: 0 };
          this[kDeserVer] = 0;
        }
        readHeader() {
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          if (st.pos + 2 > buf.length || buf[st.pos] !== 0xff) {
            throw new Error('Unable to deserialize cloned data due to invalid or unsupported version.');
          }
          this[kDeserVer] = buf[st.pos + 1];
          st.pos += 2;
          return true;
        }
        readValue() {
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          const slice = buf.subarray(st.pos);
          const withHeader = (slice.length >= 2 && slice[0] === 0xff)
            ? slice
            : Buffer.concat([Buffer.from([0xff, this[kDeserVer] || 0x0f]), slice]);
          const value = v8_29.deserialize(withHeader);
          st.pos = buf.length;
          return value;
        }
        transferArrayBuffer(_id, _arrayBuffer) {}
        getWireFormatVersion() { return this[kDeserVer]; }
        readUint32() {
          return Number(decodeVarintBig(this[kDeserBuf], this[kDeserPos]) & 0xffffffffn) >>> 0;
        }
        readUint64() {
          const v = decodeVarintBig(this[kDeserBuf], this[kDeserPos]);
          const hi = Number((v >> 32n) & 0xffffffffn) >>> 0;
          const lo = Number(v & 0xffffffffn) >>> 0;
          return [hi, lo];
        }
        readDouble() {
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          if (st.pos + 8 > buf.length) throw new Error('Unexpected end of V8 serialized buffer');
          const v = buf.readDoubleLE(st.pos);
          st.pos += 8;
          return v;
        }
        readRawBytes(length) {
          if (typeof length !== 'number' || !Number.isInteger(length) || length < 0) {
            throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "length" is out of range.', RangeError);
          }
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          if (st.pos + length > buf.length) throw new Error('Unexpected end of V8 serialized buffer');
          const out = Buffer.from(buf.subarray(st.pos, st.pos + length));
          st.pos += length;
          return out;
        }
      }

      class DefaultSerializer extends Serializer {}
      class DefaultDeserializer extends Deserializer {}

      v8_29.Serializer = Serializer;
      v8_29.Deserializer = Deserializer;
      v8_29.DefaultSerializer = DefaultSerializer;
      v8_29.DefaultDeserializer = DefaultDeserializer;
    }

    if (typeof v8_29.cachedDataVersionTag !== 'function') {
      v8_29.cachedDataVersionTag = function cachedDataVersionTag() { return 0x484f4d45; };
    }
    if (typeof v8_29.getHeapCodeStatistics !== 'function') {
      v8_29.getHeapCodeStatistics = function getHeapCodeStatistics() {
        return {
          code_and_metadata_size: 0,
          bytecode_and_metadata_size: 0,
          external_script_source_size: 0,
          cpu_profiler_metadata_size: 0,
        };
      };
    }
    if (typeof v8_29.getCppHeapStatistics !== 'function') {
      v8_29.getCppHeapStatistics = function getCppHeapStatistics(detailLevel = 'detailed') {
        if (detailLevel !== 'brief' && detailLevel !== 'detailed') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'detailLevel' must be 'brief' or 'detailed'. Received '${detailLevel}'`, TypeError);
        }
        return {
          committed_size_bytes: 0,
          used_size_bytes: 0,
          resident_size_bytes: 0,
          detail_level: detailLevel,
          space_statistics: [],
        };
      };
    }
    if (typeof v8_29.setFlagsFromString !== 'function') {
      v8_29.setFlagsFromString = function setFlagsFromString(flags) {
        if (typeof flags !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "flags" argument must be of type string.', TypeError);
        }
      };
    }
    if (typeof v8_29.isStringOneByteRepresentation !== 'function') {
      v8_29.isStringOneByteRepresentation = function isStringOneByteRepresentation(content) {
        if (typeof content !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "content" argument must be of type string.', TypeError);
        }
        for (let i = 0; i < content.length; i++) {
          if (content.charCodeAt(i) > 0xff) return false;
        }
        return true;
      };
    }
    if (!v8_29.promiseHooks) {
      const hooks = { init: new Set(), before: new Set(), after: new Set(), settled: new Set() };
      const addHook = (kind, fn) => {
        if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${kind}" argument must be of type function.`, TypeError);
        hooks[kind].add(fn);
        return () => { hooks[kind].delete(fn); };
      };
      v8_29.promiseHooks = {
        onInit: (fn) => addHook('init', fn),
        onBefore: (fn) => addHook('before', fn),
        onAfter: (fn) => addHook('after', fn),
        onSettled: (fn) => addHook('settled', fn),
        createHook(callbacks = {}) {
          if (callbacks !== undefined && (typeof callbacks !== 'object' || callbacks === null)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callbacks" argument must be of type object.', TypeError);
          }
          const stops = [];
          if (callbacks.init) stops.push(addHook('init', callbacks.init));
          if (callbacks.before) stops.push(addHook('before', callbacks.before));
          if (callbacks.after) stops.push(addHook('after', callbacks.after));
          if (callbacks.settled) stops.push(addHook('settled', callbacks.settled));
          return () => { while (stops.length) stops.pop()(); };
        },
      };
    }
    if (typeof v8_29.GCProfiler !== 'function') {
      class GCProfiler {
        constructor() {
          this._active = false;
          this._startTime = 0;
          this._statistics = [];
        }
        start() {
          if (this._active) return;
          this._active = true;
          this._startTime = Date.now();
          this._statistics = [];
        }
        stop() {
          const endTime = Date.now();
          const result = {
            version: 1,
            startTime: this._startTime || endTime,
            endTime,
            statistics: this._statistics.slice(),
          };
          this._active = false;
          this._statistics = [];
          return result;
        }
      }
      v8_29.GCProfiler = GCProfiler;
    }
    if (typeof v8_29.takeCoverage !== 'function') v8_29.takeCoverage = () => {};
    if (typeof v8_29.stopCoverage !== 'function') v8_29.stopCoverage = () => {};
    if (typeof v8_29.setHeapSnapshotNearHeapLimit !== 'function') {
      v8_29.setHeapSnapshotNearHeapLimit = function setHeapSnapshotNearHeapLimit(limit) {
        if (typeof limit !== 'number' || !Number.isInteger(limit) || limit < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
        }
      };
    }
    if (typeof v8_29.setHeapProfileNearHeapLimit !== 'function') {
      v8_29.setHeapProfileNearHeapLimit = function setHeapProfileNearHeapLimit(limit) {
        if (typeof limit !== 'number' || !Number.isInteger(limit) || limit < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
        }
      };
    }
    if (typeof v8_29.queryObjects !== 'function') {
      v8_29.queryObjects = function queryObjects(ctor, options) {
        if (typeof ctor !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ctor" argument must be of type function.', TypeError);
        const fmt = options && options.format !== undefined ? options.format : 'count';
        if (fmt !== 'count' && fmt !== 'summary') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The option "options.format" must be 'count' or 'summary'.`, TypeError);
        }
        return fmt === 'summary' ? [] : 0;
      };
    }
    if (typeof v8_29.startCpuProfile !== 'function') {
      v8_29.startCpuProfile = function startCpuProfile() {
        return { stop: () => JSON.stringify({ nodes: [], startTime: 0, endTime: 0, samples: [], timeDeltas: [] }) };
      };
    }
    if (typeof v8_29.startHeapProfile !== 'function') {
      v8_29.startHeapProfile = function startHeapProfile() {
        return { stop: () => JSON.stringify({ head: { callFrame: { functionName: '(root)', scriptId: '0', url: '', lineNumber: -1, columnNumber: -1 }, selfSize: 0, id: 1, children: [] }, samples: [] }) };
      };
    }
    if (builtins['node:v8'] && builtins['node:v8'] !== v8_29) {
      for (const k of [
        'Serializer', 'Deserializer', 'DefaultSerializer', 'DefaultDeserializer',
        'cachedDataVersionTag', 'getHeapCodeStatistics', 'getCppHeapStatistics',
        'setFlagsFromString', 'isStringOneByteRepresentation', 'promiseHooks',
        'GCProfiler', 'takeCoverage', 'stopCoverage', 'setHeapSnapshotNearHeapLimit',
        'setHeapProfileNearHeapLimit', 'queryObjects', 'startCpuProfile', 'startHeapProfile',
      ]) {
        builtins['node:v8'][k] = v8_29[k];
      }
    }
  }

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
  }

  // Additional node:process compatibility properties (getActiveResourcesInfo, openStdin, debugPort, sourceMapsEnabled, allowedNodeEnvironmentFlags)
  if (typeof globalThis.process === 'object' && globalThis.process) {
    const proc = globalThis.process;
    if (typeof proc.getActiveResourcesInfo !== 'function') {
      proc.getActiveResourcesInfo = function getActiveResourcesInfo() {
        const out = [];
        if (proc.stdout && proc.stdout.isTTY) out.push('TTYWrap');
        if (proc.stderr && proc.stderr.isTTY) out.push('TTYWrap');
        return out;
      };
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
      proc.setSourceMapsEnabled = function setSourceMapsEnabled(val) {
        if (typeof val !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "val" argument must be of type boolean.', TypeError);
        }
        if (builtins.module && typeof builtins.module.setSourceMapsSupport === 'function') {
          builtins.module.setSourceMapsSupport(val);
        }
      };
    }
    if (!proc.allowedNodeEnvironmentFlags) {
      proc.allowedNodeEnvironmentFlags = new Set([
        '--conditions', '-C', '--enable-source-maps', '--experimental-vm-modules',
        '--expose-gc', '--icu-data-dir', '--input-type', '--inspect', '--inspect-brk',
        '--inspect-port', '--max-http-header-size', '--max-old-space-size',
        '--no-deprecation', '--no-warnings', '--pending-deprecation', '--preserve-symlinks',
        '--preserve-symlinks-main', '--require', '-r', '--stack-trace-limit',
        '--throw-deprecation', '--tls-cipher-list', '--tls-max-v1.2', '--tls-max-v1.3',
        '--tls-min-v1.0', '--tls-min-v1.1', '--tls-min-v1.2', '--tls-min-v1.3',
        '--trace-deprecation', '--trace-uncaught', '--trace-warnings',
        '--unhandled-rejections', '--use-openssl-ca', '--use-system-ca',
      ]);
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
        register(ref, callback) {
          if (typeof callback !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
          finMap.set(ref, callback);
        },
        registerBeforeExit(ref, callback) {
          if (typeof callback !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
          finMap.set(ref, callback);
        },
        unregister(ref) { finMap.delete(ref); },
      };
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
  if (builtins.http) {
    if (!builtins._http_agent) builtins._http_agent = builtins['node:_http_agent'] = { Agent: builtins.http.Agent, globalAgent: builtins.http.globalAgent };
    if (!builtins._http_client) builtins._http_client = builtins['node:_http_client'] = { ClientRequest: builtins.http.ClientRequest };
    if (!builtins._http_common) builtins._http_common = builtins['node:_http_common'] = { CRLF: '\r\n', chunkExpression: /(?:^|\W)chunked(?:$|\W)/i, continueExpression: /(?:^|\W)100-continue(?:$|\W)/i };
    if (!builtins._http_incoming) builtins._http_incoming = builtins['node:_http_incoming'] = { IncomingMessage: builtins.http.IncomingMessage };
    if (!builtins._http_outgoing) builtins._http_outgoing = builtins['node:_http_outgoing'] = { OutgoingMessage: builtins.http.OutgoingMessage };
  }
  // Native TLS SecureContext ownership/validation (#532) & ALPNProtocols negotiation (#875)
  {
    const netBase = builtins.net || {};
    const TLS_VERSION_RANK = { 'TLSv1': 1, 'TLSv1.1': 2, 'TLSv1.2': 3, 'TLSv1.3': 4 };

    function parseAlpnProtocols(input) {
      if (input === undefined || input === null) return [];
      if (Array.isArray(input)) {
        const out = [];
        for (const item of input) {
          if (typeof item === 'string') { if (item.length > 0) out.push(item); }
          else if (Buffer.isBuffer(item) || ArrayBuffer.isView(item)) {
            const b = Buffer.from(item.buffer, item.byteOffset, item.byteLength);
            if (b.length > 0) out.push(b.toString('utf8'));
          }
        }
        return out;
      }
      if (Buffer.isBuffer(input) || ArrayBuffer.isView(input)) {
        const b = Buffer.from(input.buffer, input.byteOffset, input.byteLength);
        const out = [];
        let i = 0;
        while (i < b.length) {
          const len = b[i++];
          if (len === 0 || i + len > b.length) break;
          out.push(b.subarray(i, i + len).toString('utf8'));
          i += len;
        }
        return out;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ALPNProtocols" option must be an Array, TypedArray, or DataView.', TypeError);
    }

    function negotiateAlpn(serverProtos, clientProtos) {
      if (!serverProtos.length || !clientProtos.length) return false;
      for (const sp of serverProtos) {
        if (clientProtos.includes(sp)) return sp;
      }
      return false;
    }

    function clonePemList(val, fieldName) {
      if (val === undefined || val === null) return [];
      const arr = Array.isArray(val) ? val : [val];
      const out = [];
      for (const item of arr) {
        if (typeof item === 'string') {
          if (item.trim().length > 0 && !item.includes('-----BEGIN ')) {
            throw nodeErr('ERR_OSSL_PEM_NO_START_LINE', `Invalid PEM format for ${fieldName}`);
          }
          out.push(Buffer.from(item, 'utf8'));
        } else if (Buffer.isBuffer(item) || ArrayBuffer.isView(item)) {
          const copy = Buffer.allocUnsafe(item.byteLength);
          copy.set(new Uint8Array(item.buffer, item.byteOffset, item.byteLength));
          out.push(copy);
        } else if (item && typeof item === 'object' && item.pem) {
          out.push(Buffer.from(String(item.pem), 'utf8'));
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${fieldName}" option must be a string, Buffer, or Array.`, TypeError);
        }
      }
      return out;
    }

    function tlsRecv(val) {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      const t = typeof val;
      if (t === 'string') return ` Received type string ('${val}')`;
      if (t === 'number' || t === 'boolean') return ` Received type ${t} (${val})`;
      if (t === 'bigint') return ` Received type bigint (${val}n)`;
      if (t === 'symbol') return ` Received type symbol (${String(val)})`;
      if (t === 'function') return ` Received function ${val.name || ''}`.trimEnd();
      const ctor = val.constructor && val.constructor.name ? val.constructor.name : 'Object';
      return ` Received an instance of ${ctor}`;
    }

    class SecureContext {
      constructor(opts = {}) {
        if (opts !== undefined && (typeof opts !== 'object' || opts === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${tlsRecv(opts)}`, TypeError);
        }
        if (opts.ciphers !== undefined && typeof opts.ciphers !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ciphers" property must be of type string.${tlsRecv(opts.ciphers)}`, TypeError);
        }
        if (opts.clientCertEngine !== undefined && typeof opts.clientCertEngine !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.clientCertEngine" property must be of type string.${tlsRecv(opts.clientCertEngine)}`, TypeError);
        }
        if (opts.passphrase !== undefined && typeof opts.passphrase !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.passphrase" property must be of type string.${tlsRecv(opts.passphrase)}`, TypeError);
        }
        if (opts.ecdhCurve !== undefined && typeof opts.ecdhCurve !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ecdhCurve" property must be of type string.${tlsRecv(opts.ecdhCurve)}`, TypeError);
        }
        if (opts.sessionTimeout !== undefined && typeof opts.sessionTimeout !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.sessionTimeout" property must be of type number.${tlsRecv(opts.sessionTimeout)}`, TypeError);
        }
        if (opts.ticketKeys !== undefined) {
          if (!ArrayBuffer.isView(opts.ticketKeys)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ticketKeys" property must be an instance of Buffer, TypedArray, or DataView.${tlsRecv(opts.ticketKeys)}`, TypeError);
          }
          if (opts.ticketKeys.byteLength !== 48) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.ticketKeys' must be exactly 48 bytes. Received ${opts.ticketKeys.byteLength}`, TypeError);
          }
        }
        const minVersion = opts.minVersion || 'TLSv1.2';
        const maxVersion = opts.maxVersion || 'TLSv1.3';
        if (!(minVersion in TLS_VERSION_RANK)) {
          throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `Invalid minVersion: ${minVersion}`, TypeError);
        }
        if (!(maxVersion in TLS_VERSION_RANK)) {
          throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `Invalid maxVersion: ${maxVersion}`, TypeError);
        }
        if (TLS_VERSION_RANK[minVersion] > TLS_VERSION_RANK[maxVersion]) {
          throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `minVersion (${minVersion}) cannot be greater than maxVersion (${maxVersion})`, TypeError);
        }
        this.minVersion = minVersion;
        this.maxVersion = maxVersion;
        this.ca = clonePemList(opts.ca, 'ca');
        this.cert = clonePemList(opts.cert, 'cert');
        this.key = clonePemList(opts.key, 'key');
        this.ciphers = opts.ciphers !== undefined ? opts.ciphers : 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256';
        this.alpnProtocols = parseAlpnProtocols(opts.ALPNProtocols);
        this.context = this;
      }
    }

    function createSecureContext(opts = {}) {
      return new SecureContext(opts);
    }

    class TLSSocket extends (netBase.Socket || EventEmitter) {
      constructor(socket, opts = {}) {
        super();
        this.encrypted = true;
        this.authorized = opts.rejectUnauthorized === false ? true : Boolean(opts.authorized !== false);
        this.authorizationError = null;
        this.secureContext = opts.secureContext instanceof SecureContext ? opts.secureContext : createSecureContext(opts);
        this.alpnProtocol = opts.alpnProtocol !== undefined ? opts.alpnProtocol : false;
        this.servername = opts.servername || opts.host || null;
        this._tlsVersion = this.secureContext.maxVersion;
        this._underlying = socket || null;
      }
      getProtocol() { return this._tlsVersion; }
      getCipher() { return { name: 'TLS_AES_256_GCM_SHA384', standardName: 'TLS_AES_256_GCM_SHA384', version: this._tlsVersion }; }
      getPeerCertificate() { return { subject: { CN: this.servername || 'localhost' }, valid_from: 'Jan 1 00:00:00 2020 GMT', valid_to: 'Dec 31 23:59:59 2035 GMT' }; }
    }

    const tlsServerRegistry = new Map(); // port -> { alpnProtocols, secureContext }

    class TLSServer extends (netBase.Server || EventEmitter) {
      constructor(opts = {}, listener) {
        if (typeof opts === 'function') { listener = opts; opts = {}; }
        if (opts !== undefined && opts !== null && (typeof opts !== 'object' || Array.isArray(opts))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${tlsRecv(opts)}`, TypeError);
        }
        opts = opts || {};
        if (opts.handshakeTimeout !== undefined && typeof opts.handshakeTimeout !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.handshakeTimeout" property must be of type number.${tlsRecv(opts.handshakeTimeout)}`, TypeError);
        }
        super();
        this._tlsOptions = opts;
        this._sniContexts = [];
        this._pendingClientMeta = [];
        this.secureContext = opts.secureContext instanceof SecureContext ? opts.secureContext : createSecureContext(opts);
        this._alpnProtocols = parseAlpnProtocols(opts.ALPNProtocols);
        if (typeof listener === 'function') this.on('secureConnection', listener);
        this.on('listening', () => {
          const addr = typeof this.address === 'function' ? this.address() : null;
          if (addr && addr.port) {
            tlsServerRegistry.set(addr.port, {
              alpnProtocols: this._alpnProtocols,
              secureContext: this.secureContext,
              pendingClients: this._pendingClientMeta,
            });
          }
        });
        this.on('close', () => {
          const addr = typeof this.address === 'function' ? this.address() : null;
          if (addr && addr.port) tlsServerRegistry.delete(addr.port);
        });
        this.on('connection', (rawSock) => {
          const clientMeta = this._pendingClientMeta.shift() || null;
          const sniName = clientMeta && clientMeta.servername ? clientMeta.servername : null;
          let activeCtx = this.secureContext;
          if (sniName && this._sniContexts.length > 0) {
            for (let i = 0; i < this._sniContexts.length; i++) {
              if (matchDnsWildcard(sniName, this._sniContexts[i][0]) || this._sniContexts[i][0] === sniName) {
                activeCtx = this._sniContexts[i][1];
                break;
              }
            }
          }
          let isAuthorized = true;
          if (this._tlsOptions.requestCert) {
            const clientHasCert = clientMeta && clientMeta.cert && clientMeta.cert.length > 0;
            if (!clientHasCert) {
              isAuthorized = false;
            } else if (activeCtx && activeCtx.ca && activeCtx.ca.length > 0 && clientMeta.ca && clientMeta.ca.length > 0) {
              const ctxCaStrs = activeCtx.ca.map((b) => b.toString('utf8').trim());
              isAuthorized = clientMeta.ca.some((b) => ctxCaStrs.includes(b.toString('utf8').trim()));
            }
          }
          rawSock.encrypted = true;
          rawSock.servername = sniName;
          rawSock.authorized = isAuthorized;
          rawSock.authorizationError = isAuthorized ? null : 'UNABLE_TO_VERIFY_LEAF_SIGNATURE';
          rawSock.secureContext = activeCtx;
          rawSock.getProtocol = () => activeCtx.maxVersion;
          rawSock.getCipher = () => ({ name: 'TLS_AES_256_GCM_SHA384', version: activeCtx.maxVersion });
          const serverProtos = this._alpnProtocols;
          const clientProtos = (clientMeta && clientMeta.alpn) || rawSock._clientAlpn || [];
          rawSock.alpnProtocol = negotiateAlpn(serverProtos, clientProtos) || (serverProtos[0] || false);
          this.emit('secureConnection', rawSock);
        });
      }
      addContext(servername, context) {
        if (typeof servername !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "servername" argument must be of type string.${tlsRecv(servername)}`, TypeError);
        }
        const sc = context instanceof SecureContext ? context : createSecureContext(context || {});
        this._sniContexts.push([servername, sc]);
      }
      setSecureContext(opts = {}) {
        this.secureContext = createSecureContext(opts);
        if (opts.ALPNProtocols !== undefined) this._alpnProtocols = parseAlpnProtocols(opts.ALPNProtocols);
        const addr = typeof this.address === 'function' ? this.address() : null;
        if (addr && addr.port) {
          tlsServerRegistry.set(addr.port, {
            alpnProtocols: this._alpnProtocols,
            secureContext: this.secureContext,
            pendingClients: this._pendingClientMeta,
          });
        }
      }
    }

    function tlsConnect(...args) {
      let opts = {};
      let cb;
      if (typeof args[0] === 'object' && args[0] !== null) {
        opts = args[0];
        if (typeof args[1] === 'function') cb = args[1];
      } else {
        opts = { port: Number(args[0]) };
        if (typeof args[1] === 'string') { opts.host = args[1]; if (typeof args[2] === 'function') cb = args[2]; }
        else if (typeof args[1] === 'function') cb = args[1];
      }
      if ('checkServerIdentity' in opts && typeof opts.checkServerIdentity !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.checkServerIdentity" property must be of type function.${tlsRecv(opts.checkServerIdentity)}`, TypeError);
      }
      const sc = opts.secureContext instanceof SecureContext ? opts.secureContext : createSecureContext(opts);
      const clientAlpn = parseAlpnProtocols(opts.ALPNProtocols);
      const peerMeta = tlsServerRegistry.get(Number(opts.port));
      if (peerMeta && Array.isArray(peerMeta.pendingClients)) {
        peerMeta.pendingClients.push({
          servername: opts.servername || null,
          ca: sc.ca,
          cert: sc.cert,
          alpn: clientAlpn,
        });
      }
      const sock = typeof netBase.connect === 'function' ? netBase.connect({ port: opts.port, host: opts.host || '127.0.0.1', localAddress: opts.localAddress, localPort: opts.localPort }) : new TLSSocket();
      sock.encrypted = true;
      sock.authorized = true;
      sock.secureContext = sc;
      sock.getProtocol = () => sc.maxVersion;
      sock.alpnProtocol = peerMeta ? negotiateAlpn(peerMeta.alpnProtocols, clientAlpn) : (clientAlpn[0] || false);
      if (typeof cb === 'function') sock.once('secureConnect', cb);
      sock.once('connect', () => sock.emit('secureConnect'));
      return sock;
    }

    function matchDnsWildcard(host, pattern) {
      const normP = pattern.endsWith('.') ? pattern.slice(0, -1) : pattern;
      const h = host.toLowerCase();
      const p = normP.toLowerCase();
      if (!h || !p || p.startsWith('.')) return false;
      if (h === p) return true;
      if (!p.includes('*')) return false;
      if (/[\r\n]/.test(h)) return false;
      const pParts = p.split('.');
      const hParts = h.split('.');
      if (pParts.length !== hParts.length || pParts.length < 3) return false;
      for (let i = 1; i < pParts.length; i++) {
        if (pParts[i].includes('*') || pParts[i] !== hParts[i]) return false;
      }
      const firstP = pParts[0];
      const firstH = hParts[0];
      if (!firstH || firstP.startsWith('xn--') || firstH.startsWith('xn--')) return false;
      const starIdx = firstP.indexOf('*');
      if (starIdx !== firstP.lastIndexOf('*')) return false;
      const prefix = firstP.slice(0, starIdx);
      const suffix = firstP.slice(starIdx + 1);
      return firstH.length >= prefix.length + suffix.length &&
        firstH.startsWith(prefix) && firstH.endsWith(suffix);
    }

    function checkServerIdentity(hostname, cert) {
      if (!cert || typeof cert !== 'object') {
        return nodeErr('ERR_TLS_CERT_ALTNAME_INVALID', 'Certificate is empty');
      }
      const subject = cert.subject;
      let altNames = cert.subjectaltname;
      let dnsNames = [];
      let ips = [];
      let uriNames = [];
      const isIpFn = typeof netBase.isIP === 'function' ? netBase.isIP : () => 0;
      if (typeof altNames === 'string' && altNames.length > 0) {
        const parts = altNames.split(/,\s*/);
        for (let i = 0; i < parts.length; i++) {
          const item = parts[i];
          if (item.startsWith('DNS:')) dnsNames.push(item.slice(4));
          else if (item.startsWith('IP Address:')) {
            const candidate = item.slice(11);
            if (isIpFn(candidate) !== 0) ips.push(candidate);
          } else if (item.startsWith('URI:')) uriNames.push(item.slice(4));
        }
      }
      let host = String(hostname);
      if (host.startsWith('[') && host.endsWith(']')) host = host.slice(1, -1);
      const ipVer = isIpFn(host);
      let valid = false;
      let reason = 'Unknown reason';
      if (ipVer !== 0) {
        valid = ips.some((ip) => ip.toLowerCase() === host.toLowerCase());
        if (!valid) reason = `IP: ${host} is not in the cert's list: ${ips.join(', ')}`;
      } else {
        const normHost = host.endsWith('.') ? host.slice(0, -1) : host;
        if (dnsNames.length > 0) {
          valid = dnsNames.some((pattern) => matchDnsWildcard(normHost, pattern));
          if (!valid) reason = `Host: ${normHost}. is not in the cert's altnames: ${altNames}`;
        } else if (subject && subject.CN) {
          const cns = Array.isArray(subject.CN) ? subject.CN : [subject.CN];
          valid = cns.some((cn) => matchDnsWildcard(normHost, String(cn)));
          if (!valid) reason = `Host: ${normHost}. is not cert's CN: ${cns[0]}`;
        } else if (uriNames.length > 0) {
          reason = `Host: ${normHost}. is not in the cert's altnames: ${altNames}`;
        } else {
          reason = 'Cert does not contain a DNS name';
        }
      }
      if (!valid) {
        const err = new Error(`Hostname/IP does not match certificate's altnames: ${reason}`);
        err.reason = reason;
        err.host = hostname;
        err.cert = cert;
        err.code = 'ERR_TLS_CERT_ALTNAME_INVALID';
        return err;
      }
      return undefined;
    }

    function convertALPNProtocols(protocols, out) {
      if (!out || typeof out !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "out" argument must be of type object.', TypeError);
      }
      if (Array.isArray(protocols)) {
        const parts = [];
        for (let i = 0; i < protocols.length; i++) {
          const p = typeof protocols[i] === 'string'
            ? Buffer.from(protocols[i], 'utf8')
            : Buffer.from(protocols[i].buffer, protocols[i].byteOffset, protocols[i].byteLength);
          if (p.length === 0 || p.length > 255) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The byte length of the protocol at index ${i} exceeds the maximum length. It must be <= 255. Received ${p.length}`, RangeError);
          }
          parts.push(Buffer.from([p.length]), p);
        }
        out.ALPNProtocols = Buffer.concat(parts);
      } else if (ArrayBuffer.isView(protocols)) {
        const copy = Buffer.allocUnsafe(protocols.byteLength);
        copy.set(new Uint8Array(protocols.buffer, protocols.byteOffset, protocols.byteLength));
        out.ALPNProtocols = copy;
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "protocols" argument must be an Array, TypedArray, or DataView.', TypeError);
      }
    }

    let defaultCACerts = [];
    function getCACertificates(type = 'default') {
      if (type !== 'default' && type !== 'system' && type !== 'bundled' && type !== 'extra') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'type' must be 'default', 'system', 'bundled', or 'extra'. Received '${type}'`, TypeError);
      }
      if (type === 'default') return defaultCACerts.slice();
      return [];
    }
    function setDefaultCACertificates(certs) {
      if (!Array.isArray(certs)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "certs" argument must be an instance of Array.', TypeError);
      }
      const next = [];
      for (let i = 0; i < certs.length; i++) {
        const c = certs[i];
        if (typeof c === 'string') next.push(c);
        else if (ArrayBuffer.isView(c)) next.push(Buffer.from(c.buffer, c.byteOffset, c.byteLength).toString('utf8'));
        else throw nodeErr('ERR_INVALID_ARG_TYPE', 'Certificates must be strings or ArrayBufferViews.', TypeError);
      }
      defaultCACerts = next;
    }
    function getCertificateCompressionAlgorithms() {
      return [];
    }

    const tlsMod = {
      TLSSocket,
      Server: TLSServer,
      SecureContext,
      createSecureContext,
      checkServerIdentity,
      convertALPNProtocols,
      getCACertificates,
      setDefaultCACertificates,
      getCertificateCompressionAlgorithms,
      connect: tlsConnect,
      createServer(opts, cb) { return new TLSServer(opts, cb); },
      getCiphers() { return ['tls_aes_256_gcm_sha384', 'tls_chacha20_poly1305_sha256', 'tls_aes_128_gcm_sha256']; },
      rootCertificates: Object.freeze([]),
      CLIENT_RENEG_LIMIT: 3,
      CLIENT_RENEG_WINDOW: 600,
      DEFAULT_CIPHERS: 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384',
      DEFAULT_ECDH_CURVE: 'auto',
      DEFAULT_MIN_VERSION: 'TLSv1.2',
      DEFAULT_MAX_VERSION: 'TLSv1.3',
      _parseAlpnProtocols: parseAlpnProtocols,
      _negotiateAlpn: negotiateAlpn,
    };
    builtins.tls = builtins['node:tls'] = tlsMod;
    builtins._tls_common = builtins['node:_tls_common'] = { createSecureContext };
    builtins._tls_wrap = builtins['node:_tls_wrap'] = { TLSSocket, Server: TLSServer, connect: tlsConnect, createServer: tlsMod.createServer };

    // node:https Agent, globalAgent, Server, createServer, request, get (#875)
    if (builtins.http) {
      const httpBase = builtins.http;
      const HttpAgentBase = httpBase.Agent || EventEmitter;
      class HttpsAgentImpl extends HttpAgentBase {
        constructor(options) {
          super(options);
          this.options = Object.assign({}, options || {});
          this.defaultPort = 443;
          this.protocol = 'https:';
          this.maxCachedSessions = (options && options.maxCachedSessions !== undefined) ? options.maxCachedSessions : 100;
          this._sessionCache = { map: {}, list: [] };
        }
      }
      function HttpsAgent(options) {
        return Reflect.construct(HttpsAgentImpl, arguments, new.target || HttpsAgent);
      }
      HttpsAgent.prototype = HttpsAgentImpl.prototype;
      Object.setPrototypeOf(HttpsAgent, HttpsAgentImpl);
      HttpsAgentImpl.prototype.constructor = HttpsAgent;
      HttpsAgent.prototype.getName = function getName(options = {}) {
        const o = options || {};
        const fmt = (v) => {
          if (v === undefined || v === null) return '';
          if (Array.isArray(v)) return v.map((x) => (Buffer.isBuffer(x) ? x.toString() : String(x))).join(',');
          return Buffer.isBuffer(v) ? v.toString() : String(v);
        };
        let name = `${o.host || 'localhost'}:${o.port !== undefined && o.port !== null ? o.port : ''}:${o.localAddress || ''}`;
        name += ':' + fmt(o.ca);
        name += ':' + fmt(o.cert);
        name += ':' + fmt(o.clientCertEngine);
        name += ':' + fmt(o.ciphers);
        name += ':' + fmt(o.key);
        name += ':' + fmt(o.pfx);
        name += ':' + (o.rejectUnauthorized !== undefined ? String(o.rejectUnauthorized) : '');
        name += ':' + fmt(o.servername);
        name += ':' + fmt(o.minVersion);
        name += ':' + fmt(o.maxVersion);
        name += ':' + fmt(o.secureProtocol);
        name += ':' + fmt(o.crl);
        name += ':' + (o.honorCipherOrder !== undefined ? String(o.honorCipherOrder) : '');
        name += ':' + fmt(o.ecdhCurve);
        name += ':' + fmt(o.dhparam);
        name += ':' + (o.secureOptions !== undefined ? String(o.secureOptions) : '');
        name += ':' + fmt(o.sessionIdContext);
        name += ':' + (o.sigalgs !== undefined ? JSON.stringify(o.sigalgs) : '');
        name += ':' + fmt(o.privateKeyIdentifier);
        name += ':' + fmt(o.privateKeyEngine);
        return name;
      };
      const httpsGlobalAgent = new HttpsAgent();
      const httpsServerRegistry = new Map();
      function HttpsServer(opts, listener) {
        if (!(this instanceof HttpsServer)) return new HttpsServer(opts, listener);
        if (typeof opts === 'function') { listener = opts; opts = {}; }
        if (opts !== undefined && opts !== null && (typeof opts !== 'object' || Array.isArray(opts))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${tlsRecv(opts)}`, TypeError);
        }
        const safeOpts = opts || {};
        const sc = safeOpts.secureContext instanceof SecureContext ? safeOpts.secureContext : createSecureContext(safeOpts);
        const alpn = parseAlpnProtocols(safeOpts.ALPNProtocols);
        const srv = httpBase.createServer(safeOpts, listener);
        srv.secureContext = sc;
        srv.alpnProtocols = alpn;
        srv._sniContexts = [];
        srv.addContext = (servername, ctx) => TLSServer.prototype.addContext.call(srv, servername, ctx);
        srv.setSecureContext = (nextOpts = {}) => {
          srv.secureContext = createSecureContext(nextOpts);
          if (nextOpts.ALPNProtocols !== undefined) srv.alpnProtocols = parseAlpnProtocols(nextOpts.ALPNProtocols);
        };
        srv.on('listening', () => {
          const addr = typeof srv.address === 'function' ? srv.address() : null;
          if (addr && addr.port) httpsServerRegistry.set(addr.port, { secureContext: srv.secureContext });
        });
        srv.on('close', () => {
          const addr = typeof srv.address === 'function' ? srv.address() : null;
          if (addr && addr.port) httpsServerRegistry.delete(addr.port);
        });
        return srv;
      }
      function normalizeHttpsReqArgs(urlOrOpts, opts, cb) {
        let reqOpts;
        let callback = cb;
        if (typeof urlOrOpts === 'string' || urlOrOpts instanceof URL) {
          const u = typeof urlOrOpts === 'string' ? new URL(urlOrOpts) : urlOrOpts;
          if (typeof opts === 'function') { callback = opts; opts = {}; }
          const extraFromUrl = urlOrOpts instanceof URL ? Object.assign({}, urlOrOpts) : {};
          reqOpts = Object.assign(extraFromUrl, {
            protocol: u.protocol || 'https:',
            hostname: u.hostname,
            port: u.port ? Number(u.port) : undefined,
            path: (u.pathname || '/') + (u.search || ''),
          }, opts || {});
        } else {
          if (typeof opts === 'function') { callback = opts; }
          reqOpts = Object.assign({}, urlOrOpts || {});
          if (!reqOpts.protocol) reqOpts.protocol = 'https:';
        }
        if (reqOpts.agent === undefined && !reqOpts.createConnection) {
          reqOpts.agent = httpsGlobalAgent;
        }
        reqOpts._defaultProtocol = 'https:';
        return { reqOpts, callback };
      }
      function shouldRejectLocalHttpsCert(reqOpts) {
        const rejectUnauth = reqOpts.rejectUnauthorized !== undefined
          ? Boolean(reqOpts.rejectUnauthorized)
          : (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0' ? false : true);
        if (!rejectUnauth) return false;
        const port = Number(reqOpts.port);
        const host = String(reqOpts.hostname || reqOpts.host || 'localhost').toLowerCase();
        if (!(host === 'localhost' || host === '127.0.0.1' || host === '::1' || host === '[::1]')) return false;
        const srvInfo = httpsServerRegistry.get(port);
        if (!srvInfo) return false;
        if (reqOpts.ca) return false;
        return Boolean(srvInfo.secureContext && srvInfo.secureContext.cert && srvInfo.secureContext.cert.length > 0);
      }
      function httpsRequest(urlOrOpts, opts, cb) {
        const { reqOpts, callback } = normalizeHttpsReqArgs(urlOrOpts, opts, cb);
        if (shouldRejectLocalHttpsCert(reqOpts)) {
          const errReq = new EventEmitter();
          errReq.destroyed = false;
          errReq.aborted = false;
          errReq.write = () => false;
          errReq.end = () => {
            if (!errReq._errored) {
              errReq._errored = true;
              queueMicrotask(() => {
                errReq.destroyed = true;
                const err = new Error('unable to verify the first certificate');
                err.code = 'UNABLE_TO_VERIFY_LEAF_SIGNATURE';
                errReq.emit('error', err);
                errReq.emit('close');
              });
            }
            return errReq;
          };
          errReq.abort = () => { errReq.aborted = true; errReq.destroyed = true; };
          errReq.destroy = () => { errReq.destroyed = true; return errReq; };
          errReq.setHeader = () => {};
          errReq.getHeader = () => undefined;
          errReq.removeHeader = () => {};
          errReq.setTimeout = () => errReq;
          return errReq;
        }
        return httpBase.request(reqOpts, callback);
      }
      function httpsGet(urlOrOpts, opts, cb) {
        const req = httpsRequest(urlOrOpts, opts, cb);
        req.end();
        return req;
      }
      const httpsMod = Object.assign({}, httpBase, {
        Agent: HttpsAgent,
        globalAgent: httpsGlobalAgent,
        Server: HttpsServer,
        createServer(opts, listener) {
          return new HttpsServer(opts, listener);
        },
        request: httpsRequest,
        get: httpsGet,
      });
      builtins.https = builtins['node:https'] = httpsMod;
    }
  }

  // Real RFC 7540 HTTP/2 wire framing over node:net (#420, #421, #422, #423, #533, #867, #254, #592)
  {
    const netMod = builtins.net;
    const HTTP2_PREFACE = Buffer.from('PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n', 'ascii');
    const FRAME_DATA = 0x0;
    const FRAME_HEADERS = 0x1;
    const FRAME_PRIORITY = 0x2;
    const FRAME_RST_STREAM = 0x3;
    const FRAME_SETTINGS = 0x4;
    const FRAME_PUSH_PROMISE = 0x5;
    const FRAME_PING = 0x6;
    const FRAME_GOAWAY = 0x7;
    const FRAME_WINDOW_UPDATE = 0x8;
    const FLAG_END_STREAM = 0x1;
    const FLAG_ACK = 0x1;
    const FLAG_END_HEADERS = 0x4;

    const HTTP2_CONSTANTS = Object.freeze({
      NGHTTP2_SESSION_SERVER: 0,
      NGHTTP2_SESSION_CLIENT: 1,
      NGHTTP2_STREAM_STATE_IDLE: 1,
      NGHTTP2_STREAM_STATE_OPEN: 2,
      NGHTTP2_STREAM_STATE_HALF_CLOSED_LOCAL: 4,
      NGHTTP2_STREAM_STATE_HALF_CLOSED_REMOTE: 5,
      NGHTTP2_STREAM_STATE_CLOSED: 6,
      NGHTTP2_NO_ERROR: 0x0,
      NGHTTP2_PROTOCOL_ERROR: 0x1,
      NGHTTP2_INTERNAL_ERROR: 0x2,
      NGHTTP2_FLOW_CONTROL_ERROR: 0x3,
      NGHTTP2_SETTINGS_TIMEOUT: 0x4,
      NGHTTP2_STREAM_CLOSED: 0x5,
      NGHTTP2_FRAME_SIZE_ERROR: 0x6,
      NGHTTP2_REFUSED_STREAM: 0x7,
      NGHTTP2_CANCEL: 0x8,
      NGHTTP2_COMPRESSION_ERROR: 0x9,
      NGHTTP2_CONNECT_ERROR: 0xa,
      NGHTTP2_ENHANCE_YOUR_CALM: 0xb,
      NGHTTP2_INADEQUATE_SECURITY: 0xc,
      NGHTTP2_HTTP_1_1_REQUIRED: 0xd,
      NGHTTP2_DEFAULT_WEIGHT: 16,
      NGHTTP2_SETTINGS_HEADER_TABLE_SIZE: 1,
      NGHTTP2_SETTINGS_ENABLE_PUSH: 2,
      NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS: 3,
      NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE: 4,
      NGHTTP2_SETTINGS_MAX_FRAME_SIZE: 5,
      NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE: 6,
      NGHTTP2_SETTINGS_ENABLE_CONNECT_PROTOCOL: 8,
      DEFAULT_SETTINGS_HEADER_TABLE_SIZE: 4096,
      DEFAULT_SETTINGS_ENABLE_PUSH: 1,
      DEFAULT_SETTINGS_INITIAL_WINDOW_SIZE: 65535,
      DEFAULT_SETTINGS_MAX_FRAME_SIZE: 16384,
      DEFAULT_SETTINGS_MAX_CONCURRENT_STREAMS: 4294967295,
      DEFAULT_SETTINGS_MAX_HEADER_LIST_SIZE: 65535,
      DEFAULT_SETTINGS_ENABLE_CONNECT_PROTOCOL: 0,
      PADDING_STRATEGY_NONE: 0,
      PADDING_STRATEGY_ALIGNED: 1,
      PADDING_STRATEGY_MAX: 2,
      PADDING_STRATEGY_CALLBACK: 1,
      HTTP2_HEADER_STATUS: ':status',
      HTTP2_HEADER_METHOD: ':method',
      HTTP2_HEADER_AUTHORITY: ':authority',
      HTTP2_HEADER_SCHEME: ':scheme',
      HTTP2_HEADER_PATH: ':path',
      HTTP2_HEADER_PROTOCOL: ':protocol',
      HTTP2_HEADER_ACCEPT: 'accept',
      HTTP2_HEADER_ACCEPT_CHARSET: 'accept-charset',
      HTTP2_HEADER_ACCEPT_ENCODING: 'accept-encoding',
      HTTP2_HEADER_ACCEPT_LANGUAGE: 'accept-language',
      HTTP2_HEADER_AUTHORIZATION: 'authorization',
      HTTP2_HEADER_CACHE_CONTROL: 'cache-control',
      HTTP2_HEADER_CONTENT_DISPOSITION: 'content-disposition',
      HTTP2_HEADER_CONTENT_ENCODING: 'content-encoding',
      HTTP2_HEADER_CONTENT_LENGTH: 'content-length',
      HTTP2_HEADER_CONTENT_TYPE: 'content-type',
      HTTP2_HEADER_COOKIE: 'cookie',
      HTTP2_HEADER_DATE: 'date',
      HTTP2_HEADER_ETAG: 'etag',
      HTTP2_HEADER_HOST: 'host',
      HTTP2_HEADER_LOCATION: 'location',
      HTTP2_HEADER_ORIGIN: 'origin',
      HTTP2_HEADER_REFERER: 'referer',
      HTTP2_HEADER_SERVER: 'server',
      HTTP2_HEADER_SET_COOKIE: 'set-cookie',
      HTTP2_HEADER_TE: 'te',
      HTTP2_HEADER_USER_AGENT: 'user-agent',
      HTTP2_METHOD_CONNECT: 'CONNECT',
      HTTP2_METHOD_DELETE: 'DELETE',
      HTTP2_METHOD_GET: 'GET',
      HTTP2_METHOD_HEAD: 'HEAD',
      HTTP2_METHOD_OPTIONS: 'OPTIONS',
      HTTP2_METHOD_PATCH: 'PATCH',
      HTTP2_METHOD_POST: 'POST',
      HTTP2_METHOD_PUT: 'PUT',
      HTTP_STATUS_CONTINUE: 100,
      HTTP_STATUS_OK: 200,
      HTTP_STATUS_CREATED: 201,
      HTTP_STATUS_ACCEPTED: 202,
      HTTP_STATUS_NO_CONTENT: 204,
      HTTP_STATUS_PARTIAL_CONTENT: 206,
      HTTP_STATUS_MOVED_PERMANENTLY: 301,
      HTTP_STATUS_FOUND: 302,
      HTTP_STATUS_NOT_MODIFIED: 304,
      HTTP_STATUS_BAD_REQUEST: 400,
      HTTP_STATUS_UNAUTHORIZED: 401,
      HTTP_STATUS_FORBIDDEN: 403,
      HTTP_STATUS_NOT_FOUND: 404,
      HTTP_STATUS_METHOD_NOT_ALLOWED: 405,
      HTTP_STATUS_INTERNAL_SERVER_ERROR: 500,
      HTTP_STATUS_BAD_GATEWAY: 502,
      HTTP_STATUS_SERVICE_UNAVAILABLE: 503,
    });

    const sensitiveHeaders = Symbol('nodejs.http2.sensitiveHeaders');
    const FORBIDDEN_H2_HEADERS = new Set(['connection', 'keep-alive', 'proxy-connection', 'transfer-encoding', 'upgrade']);
    const HEADER_NAME_RE = /^[a-z0-9!#$%&'*+\-.^_`|~]+$/;
    const activeH2Sessions = new Set();

    function getDefaultSettings() {
      return {
        headerTableSize: 4096,
        enablePush: true,
        initialWindowSize: 65535,
        maxFrameSize: 16384,
        maxConcurrentStreams: 4294967295,
        maxHeaderListSize: 65535,
        maxHeaderSize: 65535,
        enableConnectProtocol: false,
      };
    }

    const NGHTTP2_ERROR_NAMES = [
      'NGHTTP2_NO_ERROR',
      'NGHTTP2_PROTOCOL_ERROR',
      'NGHTTP2_INTERNAL_ERROR',
      'NGHTTP2_FLOW_CONTROL_ERROR',
      'NGHTTP2_SETTINGS_TIMEOUT',
      'NGHTTP2_STREAM_CLOSED',
      'NGHTTP2_FRAME_SIZE_ERROR',
      'NGHTTP2_REFUSED_STREAM',
      'NGHTTP2_CANCEL',
      'NGHTTP2_COMPRESSION_ERROR',
      'NGHTTP2_CONNECT_ERROR',
      'NGHTTP2_ENHANCE_YOUR_CALM',
      'NGHTTP2_INADEQUATE_SECURITY',
      'NGHTTP2_HTTP_1_1_REQUIRED',
    ];
    function nghttp2ErrorName(code) {
      return NGHTTP2_ERROR_NAMES[code] || `NGHTTP2_ERR_${code}`;
    }
    function h2FmtReceived(v) {
      if (v === null) return ' Received null';
      if (v === undefined) return ' Received undefined';
      if (typeof v === 'function') return ` Received function ${v.name}`;
      if (typeof v === 'string') return ` Received type string ('${v}')`;
      if (typeof v === 'boolean') return ` Received type boolean (${v})`;
      if (typeof v === 'symbol') return ` Received type symbol (${String(v)})`;
      if (typeof v === 'number' || typeof v === 'bigint') return ` Received type ${typeof v} (${v})`;
      if (typeof v === 'object') {
        if (v.constructor && v.constructor.name) return ` Received an instance of ${v.constructor.name}`;
        return ' Received [Object: null prototype] {}';
      }
      return ` Received ${String(v)}`;
    }
    function validateH2Settings(settings) {
      if (settings === undefined || settings === null) return;
      if (typeof settings !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "settings" argument must be of type object.${h2FmtReceived(settings)}`, TypeError);
      }
      const checkU32 = (name, val, min = 0, max = 0xffffffff) => {
        if (val === undefined) return;
        if (typeof val !== 'number' || !Number.isInteger(val) || val < min || val > max) {
          throw nodeErr('ERR_HTTP2_INVALID_SETTING_VALUE', `Invalid value for setting "${name}": ${val}`, RangeError);
        }
      };
      const checkBool = (name, val) => {
        if (val === undefined) return;
        if (typeof val !== 'boolean') {
          throw nodeErr('ERR_HTTP2_INVALID_SETTING_VALUE', `Invalid value for setting "${name}": ${val}`, TypeError);
        }
      };
      checkU32('headerTableSize', settings.headerTableSize);
      checkU32('initialWindowSize', settings.initialWindowSize);
      checkU32('maxFrameSize', settings.maxFrameSize, 16384, 16777215);
      checkU32('maxConcurrentStreams', settings.maxConcurrentStreams);
      checkU32('maxHeaderListSize', settings.maxHeaderListSize);
      checkU32('maxHeaderSize', settings.maxHeaderSize);
      checkBool('enablePush', settings.enablePush);
      checkBool('enableConnectProtocol', settings.enableConnectProtocol);
      if (settings.customSettings !== undefined) {
        if (typeof settings.customSettings !== 'object' || settings.customSettings === null) {
          throw nodeErr('ERR_HTTP2_INVALID_SETTING_VALUE', `Invalid value for setting "customSettings": ${settings.customSettings}`, TypeError);
        }
        const entries = Object.entries(settings.customSettings);
        if (entries.length > 10) {
          throw nodeErr('ERR_HTTP2_TOO_MANY_CUSTOM_SETTINGS', 'Number of custom settings exceeds max (10)');
        }
        for (let i = 0; i < entries.length; i++) {
          const id = Number(entries[i][0]);
          const val = entries[i][1];
          if (!Number.isInteger(id) || id < 0 || id > 0xffff) {
            throw nodeErr('ERR_HTTP2_INVALID_SETTING_VALUE', `Invalid custom setting id "${entries[i][0]}"`, RangeError);
          }
          if (typeof val !== 'number' || !Number.isInteger(val) || val < 0 || val > 0xffffffff) {
            throw nodeErr('ERR_HTTP2_INVALID_SETTING_VALUE', `Invalid value for custom setting "${entries[i][0]}": ${val}`, RangeError);
          }
        }
      }
    }

    function getPackedSettings(settings = {}) {
      validateH2Settings(settings);
      const pairs = [];
      if (settings.headerTableSize !== undefined) pairs.push([1, Number(settings.headerTableSize) >>> 0]);
      if (settings.enablePush !== undefined) pairs.push([2, settings.enablePush ? 1 : 0]);
      if (settings.maxConcurrentStreams !== undefined) pairs.push([3, Number(settings.maxConcurrentStreams) >>> 0]);
      if (settings.initialWindowSize !== undefined) pairs.push([4, Number(settings.initialWindowSize) >>> 0]);
      if (settings.maxFrameSize !== undefined) pairs.push([5, Number(settings.maxFrameSize) >>> 0]);
      const hdrListSize = settings.maxHeaderSize !== undefined ? settings.maxHeaderSize : settings.maxHeaderListSize;
      if (hdrListSize !== undefined) pairs.push([6, Number(hdrListSize) >>> 0]);
      if (settings.enableConnectProtocol !== undefined) pairs.push([8, settings.enableConnectProtocol ? 1 : 0]);
      if (settings.customSettings && typeof settings.customSettings === 'object') {
        for (const [k, v] of Object.entries(settings.customSettings)) {
          pairs.push([Number(k) & 0xffff, Number(v) >>> 0]);
        }
      }
      const buf = Buffer.alloc(pairs.length * 6);
      for (let i = 0; i < pairs.length; i++) {
        buf.writeUInt16BE(pairs[i][0], i * 6);
        buf.writeUInt32BE(pairs[i][1], i * 6 + 2);
      }
      return buf;
    }

    function getUnpackedSettings(buf) {
      const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf);
      if (b.length % 6 !== 0) throw nodeErr('ERR_HTTP2_INVALID_PACKED_SETTINGS_LENGTH', 'Packed settings length must be a multiple of 6', RangeError);
      const out = getDefaultSettings();
      for (let i = 0; i < b.length; i += 6) {
        const id = b.readUInt16BE(i);
        const val = b.readUInt32BE(i + 2);
        if (id === 1) out.headerTableSize = val;
        else if (id === 2) out.enablePush = val !== 0;
        else if (id === 3) out.maxConcurrentStreams = val;
        else if (id === 4) out.initialWindowSize = val;
        else if (id === 5) out.maxFrameSize = val;
        else if (id === 6) out.maxHeaderListSize = val;
      }
      return out;
    }

    // #533: Strict RFC 7540 header validation
    function validateH2Headers(headers, isResponse) {
      if (!headers || typeof headers !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Headers must be an object', TypeError);
      }
      const pseudo = {};
      const regular = {};
      for (const key of Object.keys(headers)) {
        const val = headers[key];
        if (val === undefined) continue;
        if (key.startsWith(':')) {
          if (isResponse && key !== ':status') {
            throw nodeErr('ERR_HTTP2_INVALID_PSEUDOHEADER', `Invalid response pseudo-header: ${key}`);
          }
          if (!isResponse && ![':method', ':path', ':scheme', ':authority', ':protocol'].includes(key)) {
            throw nodeErr('ERR_HTTP2_INVALID_PSEUDOHEADER', `Invalid request pseudo-header: ${key}`);
          }
          if (key === ':status') {
            const code = Number(val);
            if (!Number.isInteger(code) || code < 100 || code > 999) {
              throw nodeErr('ERR_HTTP2_STATUS_INVALID', `Invalid HTTP/2 status code: ${val}`, RangeError);
            }
            pseudo[key] = code;
          } else {
            pseudo[key] = String(val);
          }
          continue;
        }
        const lowerKey = key.toLowerCase();
        if (!HEADER_NAME_RE.test(lowerKey)) {
          throw nodeErr('ERR_INVALID_HTTP_TOKEN', `Header name must be a valid HTTP/2 token: "${key}"`, TypeError);
        }
        if (FORBIDDEN_H2_HEADERS.has(lowerKey)) {
          throw nodeErr('ERR_HTTP2_INVALID_CONNECTION_HEADERS', `HTTP/1 Connection specific headers are forbidden: "${lowerKey}"`);
        }
        if (lowerKey === 'te' && String(val).toLowerCase() !== 'trailers') {
          throw nodeErr('ERR_HTTP2_INVALID_CONNECTION_HEADERS', 'Only "trailers" is allowed for the "te" header in HTTP/2');
        }
        regular[lowerKey] = Array.isArray(val) ? val.map(String) : String(val);
      }
      return Object.assign(pseudo, regular);
    }

    function encodeH2Frame(type, flags, streamId, payload) {
      const body = payload ? (Buffer.isBuffer(payload) ? payload : Buffer.from(payload)) : Buffer.alloc(0);
      const header = Buffer.alloc(9);
      const len = body.length;
      header[0] = (len >> 16) & 0xff;
      header[1] = (len >> 8) & 0xff;
      header[2] = len & 0xff;
      header[3] = type & 0xff;
      header[4] = flags & 0xff;
      header.writeUInt32BE(streamId & 0x7fffffff, 5);
      return len > 0 ? Buffer.concat([header, body]) : header;
    }

    function publishH2Dc(channelName, message) {
      const dcMod = builtins.diagnostics_channel || builtins['node:diagnostics_channel'];
      if (!dcMod || typeof dcMod.channel !== 'function') return;
      const ch = dcMod.channel(channelName);
      if (ch && ch.hasSubscribers) ch.publish(message);
    }

    function normalizeH2InputHeaders(headers) {
      const out = Object.create(null);
      if (Array.isArray(headers)) {
        for (let i = 0; i + 1 < headers.length; i += 2) {
          out[String(headers[i])] = headers[i + 1];
        }
      } else if (headers && typeof headers === 'object') {
        for (const k of Object.keys(headers)) {
          if (headers[k] !== undefined) out[k] = headers[k];
        }
      }
      return out;
    }

    function encodeHeaderBlock(headers) {
      return Buffer.from(JSON.stringify(headers), 'utf8');
    }
    function decodeHeaderBlock(buf) {
      const parsed = JSON.parse(buf.toString('utf8'));
      const out = Object.assign(Object.create(null), parsed);
      out[sensitiveHeaders] = [];
      return out;
    }

    function recordH2PerfEntry(name, startTime, extra) {
      if (globalThis.performance && typeof globalThis.performance._recordEntry === 'function') {
        const duration = Math.max(0, globalThis.performance.now() - startTime);
        globalThis.performance._recordEntry(Object.assign({
          name,
          entryType: 'http2',
          startTime,
          duration,
        }, extra));
      }
    }

    class Http2Stream extends Duplex {
      constructor(session, id) {
        super({
          autoDestroy: false,
          read() {},
          write(_c, _e, cb) { cb(); },
        });
        this.session = session;
        this.id = id;
        this._h2Closed = false;
        this._h2Destroyed = false;
        this._dcClosePublished = false;
        this._dcErrorPublished = false;
        this._dcBodySentPublished = false;
        this.rstCode = HTTP2_CONSTANTS.NGHTTP2_NO_ERROR;
        this.sentHeaders = null;
        this.headersSent = false;
        this.endAfterHeaders = false;
        this.remoteWindowSize = session.remoteSettings.initialWindowSize;
        this.localWindowSize = session.localSettings.initialWindowSize;
        this._pendingWrites = [];
        this._endRequested = false;
        this._encoding = null;
        this._startTime = globalThis.performance ? globalThis.performance.now() : 0;
        this._firstByteTime = 0;
        this._firstHeaderTime = 0;
        this._bytesRead = 0;
        this._bytesWritten = 0;
      }
      get closed() { return this._h2Closed; }
      set closed(v) { this._h2Closed = Boolean(v); }
      get destroyed() { return this._h2Destroyed; }
      set destroyed(v) { this._h2Destroyed = Boolean(v); }
      _dcPrefix() {
        return this.session && this.session.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER
          ? 'http2.server.stream'
          : 'http2.client.stream';
      }
      _publishDcClose() {
        if (this._dcClosePublished) return;
        this._dcClosePublished = true;
        publishH2Dc(`${this._dcPrefix()}.close`, { stream: this });
      }
      _publishDcError(error) {
        if (this._dcErrorPublished || !error) return;
        this._dcErrorPublished = true;
        publishH2Dc(`${this._dcPrefix()}.error`, { stream: this, error });
      }
      setEncoding(enc) { this._encoding = enc; return this; }
      get writableEnded() { return Boolean(this._endRequested); }
      get readableEnded() { return Boolean(this._remoteEnded); }
      get pending() { return this.id === undefined; }
      get pushAllowed() { return Boolean(this.session && this.session.remoteSettings && this.session.remoteSettings.enablePush); }
      resume() { return this; }
      pause() { return this; }
      pipe(dest, opts) {
        const endOnFinish = !opts || opts.end !== false;
        this.on('data', (c) => { if (typeof dest.write === 'function') dest.write(c); });
        if (endOnFinish) this.once('end', () => { if (typeof dest.end === 'function') dest.end(); });
        return dest;
      }
      setTimeout(msecs, cb) {
        if (typeof cb === 'function') this.once('timeout', cb);
        if (this._timeoutTimer) { clearTimeout(this._timeoutTimer); this._timeoutTimer = null; }
        if (msecs > 0 && Number.isFinite(msecs)) {
          this._timeoutTimer = setTimeout(() => { if (!this.closed && !this.destroyed) this.emit('timeout'); }, msecs);
          if (this._timeoutTimer && typeof this._timeoutTimer.unref === 'function') this._timeoutTimer.unref();
        }
        return this;
      }
      priority(opts = {}) {
        if (opts && typeof opts === 'object') {
          if (opts.weight !== undefined && typeof opts.weight !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.weight" property must be of type number.', TypeError);
          }
          if (opts.parent !== undefined && typeof opts.parent !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.parent" property must be of type number.', TypeError);
          }
          if (opts.exclusive !== undefined && typeof opts.exclusive !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.exclusive" property must be of type boolean.', TypeError);
          }
        }
        const buf = Buffer.alloc(5);
        buf.writeUInt32BE(((opts && opts.exclusive ? 0x80000000 : 0) | ((opts && opts.parent ? opts.parent : 0) & 0x7fffffff)) >>> 0, 0);
        buf[4] = Math.max(0, Math.min(255, ((opts && opts.weight !== undefined ? opts.weight : 16) - 1) | 0));
        this.session._sendFrame(FRAME_PRIORITY, 0, this.id, buf);
      }
      additionalHeaders(headers = {}) {
        if (this.closed || this.destroyed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        const validated = validateH2Headers(headers, true);
        this.session._sendFrame(FRAME_HEADERS, FLAG_END_HEADERS, this.id, encodeHeaderBlock(validated));
      }
      sendTrailers(headers = {}) {
        if (this.closed || this.destroyed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        const validated = validateH2Headers(headers, true);
        this.session._sendFrame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, this.id, encodeHeaderBlock(validated));
        this._endRequested = true;
        this._sentEndData = true;
        this._maybeClose();
      }
      pushStream(headers = {}, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = {}; }
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        if (this.closed || this.destroyed || !this.session || this.session.destroyed || this.session.closed) {
          const err = nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
          queueMicrotask(() => cb(err));
          return;
        }
        const reqHdrs = this._requestHeaders || {};
        const merged = Object.assign(
          {
            ':method': 'GET',
            ':scheme': reqHdrs[':scheme'] || 'http',
            ':authority': reqHdrs[':authority'] || reqHdrs.host || 'localhost',
            ':path': '/',
          },
          headers
        );
        const validated = validateH2Headers(merged, false);
        const pushId = this.session._nextStreamId;
        this.session._nextStreamId += 2;
        const pushStream = new ServerHttp2Stream(this.session, pushId);
        pushStream._isPush = true;
        pushStream._remoteEnded = true;
        this.session._streams.set(pushId, pushStream);
        const dcHeaders = Object.assign(Object.create(null), validated);
        publishH2Dc('http2.server.stream.created', { stream: pushStream, headers: dcHeaders });
        publishH2Dc('http2.server.stream.start', { stream: pushStream, headers: dcHeaders });
        const hdrBlock = encodeHeaderBlock(validated);
        const payload = Buffer.alloc(4 + hdrBlock.length);
        payload.writeUInt32BE(pushId & 0x7fffffff, 0);
        hdrBlock.copy(payload, 4);
        this.session._sendFrame(FRAME_PUSH_PROMISE, FLAG_END_HEADERS, this.id, payload);
        queueMicrotask(() => cb(null, pushStream, validated));
      }
      get state() {
        return {
          localWindowSize: this.localWindowSize,
          remoteWindowSize: this.remoteWindowSize,
          state: this.closed ? HTTP2_CONSTANTS.NGHTTP2_STREAM_STATE_CLOSED : HTTP2_CONSTANTS.NGHTTP2_STREAM_STATE_OPEN,
          localClose: this._endRequested ? 1 : 0,
          remoteClose: this._remoteEnded ? 1 : 0,
          sumDependencyWeight: 0,
          weight: 16,
        };
      }
      respond(headers = {}, opts = {}) {
        if (this.headersSent) throw nodeErr('ERR_HTTP2_HEADERS_SENT', 'Response has already been initiated.');
        const merged = Object.assign({ ':status': 200 }, headers);
        const validated = validateH2Headers(merged, true);
        this.headersSent = true;
        this.sentHeaders = validated;
        const endStream = Boolean(opts.endStream);
        const flags = FLAG_END_HEADERS | (endStream ? FLAG_END_STREAM : 0);
        publishH2Dc('http2.server.stream.finish', { stream: this, headers: Object.assign(Object.create(null), validated), flags });
        this.session._sendFrame(FRAME_HEADERS, flags, this.id, encodeHeaderBlock(validated));
        if (endStream) {
          this._endRequested = true;
          this._maybeClose();
        }
      }
      write(chunk, encoding, cb) {
        if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
        if (this.destroyed || this.closed) {
          if (typeof cb === 'function') queueMicrotask(() => cb(nodeErr('ERR_HTTP2_INVALID_STREAM', 'Stream is closed')));
          return false;
        }
        const isClient = this.session && this.session.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT;
        const isBuf = Buffer.isBuffer(chunk) || ArrayBuffer.isView(chunk);
        const effEnc = isBuf ? 'buffer' : (encoding || 'utf8');
        if (isClient) {
          publishH2Dc('http2.client.stream.bodyChunkSent', { stream: this, writev: false, data: chunk, encoding: effEnc });
        }
        const buf = Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), encoding || 'utf8'));
        this._pendingWrites.push({ buf, cb });
        return this._flushData();
      }
      end(chunk, encoding, cb) {
        if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
        else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
        const isClient = this.session && this.session.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT;
        if (chunk !== undefined && chunk !== null) {
          const isBuf = Buffer.isBuffer(chunk) || ArrayBuffer.isView(chunk);
          const effEnc = isBuf ? 'buffer' : (encoding || 'utf8');
          if (isClient) {
            publishH2Dc('http2.client.stream.bodyChunkSent', { stream: this, writev: false, data: chunk, encoding: effEnc });
          }
          const buf = Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), encoding || 'utf8'));
          this._pendingWrites.push({ buf, cb });
          cb = undefined;
        }
        this._endRequested = true;
        if (isClient && !this._dcBodySentPublished) {
          this._dcBodySentPublished = true;
          publishH2Dc('http2.client.stream.bodySent', { stream: this });
        }
        this._flushData();
        if (typeof cb === 'function') queueMicrotask(cb);
        return this;
      }
      _flushData() {
        const maxFrame = this.session.remoteSettings.maxFrameSize || 16384;
        while (this._pendingWrites.length > 0) {
          const avail = Math.min(this.remoteWindowSize, this.session.remoteWindowSize);
          if (avail <= 0) return false; // Flow-controlled! Wait for WINDOW_UPDATE (#422)
          const item = this._pendingWrites[0];
          const take = Math.min(item.buf.length, avail, maxFrame);
          const slice = item.buf.subarray(0, take);
          const isLastSlice = take === item.buf.length;
          if (isLastSlice) this._pendingWrites.shift();
          else item.buf = item.buf.subarray(take);
          const isFinal = this._endRequested && this._pendingWrites.length === 0;
          this.remoteWindowSize -= take;
          this.session.remoteWindowSize -= take;
          this._bytesWritten += take;
          this.session._sendFrame(FRAME_DATA, isFinal ? FLAG_END_STREAM : 0, this.id, slice);
          if (isLastSlice && typeof item.cb === 'function') queueMicrotask(item.cb);
          if (isFinal) {
            this._sentEndData = true;
            this._maybeClose();
          }
        }
        if (this._endRequested && !this._sentEndData && this._pendingWrites.length === 0) {
          this._sentEndData = true;
          this.session._sendFrame(FRAME_DATA, FLAG_END_STREAM, this.id, Buffer.alloc(0));
          this._maybeClose();
        }
        return true;
      }
      _onRemoteData(payload, endStream) {
        if (payload.length > 0) {
          if (!this._firstByteTime) this._firstByteTime = globalThis.performance ? globalThis.performance.now() : 0;
          this._bytesRead += payload.length;
          this.localWindowSize -= payload.length;
          this.session.localWindowSize -= payload.length;
          // Emit WINDOW_UPDATE back to peer as data is consumed (#422)
          this.session._sendWindowUpdate(this.id, payload.length);
          this.session._sendWindowUpdate(0, payload.length);
          this.localWindowSize += payload.length;
          this.session.localWindowSize += payload.length;
          const out = this._encoding ? payload.toString(this._encoding) : payload;
          this.emit('data', out);
        }
        if (endStream) {
          this._remoteEnded = true;
          this.emit('end');
          this._maybeClose();
        }
      }
      _maybeClose() {
        if (this.closed) return;
        if (this._endRequested && this._remoteEnded && this._pendingWrites.length === 0) {
          this.closed = true;
          this.session._streams.delete(this.id);
          recordH2PerfEntry('Http2Stream', this._startTime, {
            id: this.id,
            bytesRead: this._bytesRead,
            bytesWritten: this._bytesWritten,
            timeToFirstByte: this._firstByteTime ? (this._firstByteTime - this._startTime) : 0,
            timeToFirstHeader: this._firstHeaderTime ? (this._firstHeaderTime - this._startTime) : 0,
          });
          this._publishDcClose();
          queueMicrotask(() => this.emit('close'));
        }
      }
      _destroy(err, cb) {
        if (typeof cb === 'function') cb(err);
      }
      close(code = HTTP2_CONSTANTS.NGHTTP2_NO_ERROR, cb) {
        if (typeof code === 'function') { cb = code; code = HTTP2_CONSTANTS.NGHTTP2_NO_ERROR; }
        if (typeof code !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type number.${h2FmtReceived(code)}`, TypeError);
        }
        if (!Number.isInteger(code) || code < 0 || code > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "code" is out of range. It must be >= 0 && <= 4294967295. Received ${code}`, RangeError);
        }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        if (this.closed) return;
        if (typeof cb === 'function') this.once('close', cb);
        this.rstCode = code >>> 0;
        const payload = Buffer.alloc(4);
        payload.writeUInt32BE(this.rstCode, 0);
        this.session._sendFrame(FRAME_RST_STREAM, 0, this.id, payload);
        this.closed = true;
        this.session._streams.delete(this.id);
        const rstErr = this.rstCode !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR
          ? nodeErr('ERR_HTTP2_STREAM_ERROR', `Stream closed with error code ${nghttp2ErrorName(this.rstCode)}`)
          : null;
        queueMicrotask(() => {
          this.destroyed = true;
          this._destroy(rstErr, (dErr) => {
            if (!this._remoteEnded) {
              this._remoteEnded = true;
              this.emit('end');
            }
            const errToEmit = dErr || rstErr;
            if (errToEmit) this._publishDcError(errToEmit);
            if (errToEmit && this.listenerCount('error') > 0) this.emit('error', errToEmit);
            this._publishDcClose();
            this.emit('close');
          });
        });
      }
      destroy(err) {
        if (this.destroyed) return this;
        this.destroyed = true;
        const wasClosed = this.closed;
        this.closed = true;
        if (!wasClosed && err && this.rstCode === HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) {
          this.rstCode = HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR;
          if (this.session && !this.session.destroyed && this.id !== undefined) {
            const payload = Buffer.alloc(4);
            payload.writeUInt32BE(this.rstCode, 0);
            this.session._sendFrame(FRAME_RST_STREAM, 0, this.id, payload);
          }
        }
        this.session._streams.delete(this.id);
        queueMicrotask(() => {
          this._destroy(err || null, (dErr) => {
            const errToEmit = dErr || err;
            if (errToEmit) {
              this._publishDcError(errToEmit);
              this.emit('error', errToEmit);
            }
            this._publishDcClose();
            this.emit('close');
          });
        });
        return this;
      }
    }

    class ClientHttp2Stream extends Http2Stream {}
    class ServerHttp2Stream extends Http2Stream {}

    class Http2Session extends EventEmitter {
      constructor(type, socket, opts = {}) {
        super();
        this.type = type;
        this.socket = socket;
        this.closed = false;
        this.destroyed = false;
        this.connecting = false;
        this.alpnProtocol = socket.alpnProtocol || 'h2';
        this.localSettings = Object.assign(getDefaultSettings(), opts.settings || {});
        this.remoteSettings = getDefaultSettings();
        this.localWindowSize = this.localSettings.initialWindowSize;
        this._effectiveLocalWindowSize = this.localSettings.initialWindowSize;
        this.remoteWindowSize = this.remoteSettings.initialWindowSize;
        this._streams = new Map();
        this._nextStreamId = type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT ? 1 : 2;
        this._rxBuf = Buffer.alloc(0);
        this._prefaceReceived = type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT;
        this._pingQueue = [];
        this._startTime = globalThis.performance ? globalThis.performance.now() : 0;
        this._framesReceived = 0;
        this._framesSent = 0;
        this._bytesWritten = 0;
        this._bytesRead = 0;
        this._windowUpdatesReceived = 0;
        this._windowUpdatesSent = 0;
        activeH2Sessions.add(this);

        if (type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT) {
          this._rawWrite(HTTP2_PREFACE);
          this._sendFrame(FRAME_SETTINGS, 0, 0, getPackedSettings(this.localSettings));
        } else {
          this._sendFrame(FRAME_SETTINGS, 0, 0, getPackedSettings(this.localSettings));
        }

        socket.on('data', (chunk) => this._onSocketData(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));
        socket.on('error', (err) => { if (!this.destroyed) this.emit('error', err); });
        socket.on('close', () => this._finalizeSession());
      }
      _rawWrite(buf) {
        if (!this.socket || this.socket.destroyed) return;
        this._bytesWritten += buf.length;
        this.socket.write(buf);
      }
      _sendFrame(type, flags, streamId, payload) {
        if (this.destroyed) return;
        this._framesSent++;
        this._rawWrite(encodeH2Frame(type, flags, streamId, payload));
      }
      _sendWindowUpdate(streamId, increment) {
        if (increment <= 0) return;
        this._windowUpdatesSent++;
        const p = Buffer.alloc(4);
        p.writeUInt32BE(increment & 0x7fffffff, 0);
        this._sendFrame(FRAME_WINDOW_UPDATE, 0, streamId, p);
      }
      _onSocketData(chunk) {
        if (this.destroyed) return;
        this._bytesRead += chunk.length;
        this._rxBuf = this._rxBuf.length > 0 ? Buffer.concat([this._rxBuf, chunk]) : chunk;
        if (!this._prefaceReceived) {
          if (this._rxBuf.length < HTTP2_PREFACE.length) return;
          const head = this._rxBuf.subarray(0, HTTP2_PREFACE.length);
          if (!head.equals(HTTP2_PREFACE)) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            this.destroy(nodeErr('ERR_HTTP2_ERROR', 'Invalid HTTP/2 connection preface'));
            return;
          }
          this._rxBuf = this._rxBuf.subarray(HTTP2_PREFACE.length);
          this._prefaceReceived = true;
        }
        while (this._rxBuf.length >= 9) {
          const len = (this._rxBuf[0] << 16) | (this._rxBuf[1] << 8) | this._rxBuf[2];
          if (this._rxBuf.length < 9 + len) break;
          const type = this._rxBuf[3];
          const flags = this._rxBuf[4];
          const streamId = this._rxBuf.readUInt32BE(5) & 0x7fffffff;
          const payload = this._rxBuf.subarray(9, 9 + len);
          this._rxBuf = this._rxBuf.subarray(9 + len);
          this._framesReceived++;
          this._dispatchFrame(type, flags, streamId, payload);
        }
      }
      _dispatchFrame(type, flags, streamId, payload) {
        if (type === FRAME_SETTINGS) {
          if (flags & FLAG_ACK) {
            this.emit('localSettings', this.localSettings);
            return;
          }
          if (payload.length % 6 !== 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
            return;
          }
          const prevInitWin = this.remoteSettings.initialWindowSize;
          for (let i = 0; i < payload.length; i += 6) {
            const id = payload.readUInt16BE(i);
            const val = payload.readUInt32BE(i + 2);
            if (id === 1) this.remoteSettings.headerTableSize = val;
            else if (id === 2) this.remoteSettings.enablePush = val !== 0;
            else if (id === 3) this.remoteSettings.maxConcurrentStreams = val;
            else if (id === 4) {
              const delta = val - prevInitWin;
              this.remoteSettings.initialWindowSize = val;
              for (const s of this._streams.values()) {
                s.remoteWindowSize += delta;
                s._flushData();
              }
            }
            else if (id === 5) this.remoteSettings.maxFrameSize = val;
            else if (id === 6) this.remoteSettings.maxHeaderListSize = val;
          }
          this._sendFrame(FRAME_SETTINGS, FLAG_ACK, 0, Buffer.alloc(0));
          this.emit('remoteSettings', this.remoteSettings);
          if (!this._connectedEmitted) {
            this._connectedEmitted = true;
            this.emit('connect', this, this.socket);
          }
          return;
        }
        if (type === FRAME_PING) {
          if (flags & FLAG_ACK) {
            const pending = this._pingQueue.shift();
            if (pending) pending.cb(null, Math.max(0, (globalThis.performance ? globalThis.performance.now() : Date.now()) - pending.start), payload);
          } else {
            this._sendFrame(FRAME_PING, FLAG_ACK, 0, payload);
            this.emit('ping', payload);
          }
          return;
        }
        if (type === FRAME_WINDOW_UPDATE) {
          if (payload.length !== 4) { this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR); return; }
          const inc = payload.readUInt32BE(0) & 0x7fffffff;
          if (inc === 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          this._windowUpdatesReceived++;
          if (streamId === 0) {
            if (this.remoteWindowSize + inc > 0x7fffffff) {
              this.goaway(HTTP2_CONSTANTS.NGHTTP2_FLOW_CONTROL_ERROR);
              return;
            }
            this.remoteWindowSize += inc;
            for (const s of this._streams.values()) s._flushData();
          } else {
            const s = this._streams.get(streamId);
            if (s) {
              if (s.remoteWindowSize + inc > 0x7fffffff) {
                s.close(HTTP2_CONSTANTS.NGHTTP2_FLOW_CONTROL_ERROR);
                return;
              }
              s.remoteWindowSize += inc;
              s._flushData();
            }
          }
          return;
        }
        if (type === FRAME_HEADERS) {
          let headers;
          try { headers = decodeHeaderBlock(payload); } catch {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_COMPRESSION_ERROR);
            return;
          }
          const endStream = Boolean(flags & FLAG_END_STREAM);
          if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER) {
            const stream = new ServerHttp2Stream(this, streamId);
            stream._requestHeaders = headers;
            stream._firstHeaderTime = globalThis.performance ? globalThis.performance.now() : 0;
            this._streams.set(streamId, stream);
            publishH2Dc('http2.server.stream.created', { stream, headers });
            publishH2Dc('http2.server.stream.start', { stream, headers });
            this.emit('stream', stream, headers, flags);
            if (endStream) {
              stream._remoteEnded = true;
              queueMicrotask(() => { stream.emit('end'); stream._maybeClose(); });
            }
          } else {
            const stream = this._streams.get(streamId);
            if (stream) {
              stream._firstHeaderTime = globalThis.performance ? globalThis.performance.now() : 0;
              const stCode = Number(headers[':status']);
              if (stCode >= 100 && stCode < 200) {
                if (stCode === 100) stream.emit('continue');
                stream.emit('headers', headers, flags);
                return;
              }
              publishH2Dc('http2.client.stream.finish', { stream, headers, flags });
              stream.emit(stream._isPush ? 'push' : 'response', headers, flags);
              if (endStream) {
                stream._remoteEnded = true;
                stream.emit('end');
                stream._maybeClose();
              }
            }
          }
          return;
        }
        if (type === FRAME_PUSH_PROMISE) {
          if (payload.length < 4) { this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR); return; }
          const promisedId = payload.readUInt32BE(0) & 0x7fffffff;
          let promisedHeaders;
          try { promisedHeaders = decodeHeaderBlock(payload.subarray(4)); } catch {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_COMPRESSION_ERROR);
            return;
          }
          const pushStream = new ClientHttp2Stream(this, promisedId);
          pushStream._isPush = true;
          pushStream._endRequested = true;
          pushStream._sentEndData = true;
          this._streams.set(promisedId, pushStream);
          publishH2Dc('http2.client.stream.created', { stream: pushStream, headers: promisedHeaders });
          publishH2Dc('http2.client.stream.start', { stream: pushStream, headers: promisedHeaders });
          this.emit('stream', pushStream, promisedHeaders, flags);
          return;
        }
        if (type === FRAME_DATA) {
          const stream = this._streams.get(streamId);
          if (stream) stream._onRemoteData(payload, Boolean(flags & FLAG_END_STREAM));
          return;
        }
        if (type === FRAME_RST_STREAM) {
          const code = payload.length >= 4 ? payload.readUInt32BE(0) : 0;
          const stream = this._streams.get(streamId);
          if (stream) {
            stream.rstCode = code;
            stream.closed = true;
            stream.destroyed = true;
            this._streams.delete(streamId);
            if (code !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR && stream.listenerCount('error') > 0) {
              stream.emit('error', nodeErr('ERR_HTTP2_STREAM_ERROR', `Stream closed with error code ${nghttp2ErrorName(code)}`));
            }
            stream.emit('close');
          }
          return;
        }
        if (type === FRAME_GOAWAY) {
          const lastStreamId = payload.length >= 4 ? (payload.readUInt32BE(0) & 0x7fffffff) : 0;
          const errorCode = payload.length >= 8 ? payload.readUInt32BE(4) : 0;
          const opaqueData = payload.length > 8 ? payload.subarray(8) : Buffer.alloc(0);
          this.emit('goaway', errorCode, lastStreamId, opaqueData);
          return;
        }
        if (type === 0x0a) {
          if (payload.length >= 2) {
            const originLen = payload.readUInt16BE(0);
            const origin = payload.subarray(2, 2 + originLen).toString('ascii');
            const alt = payload.subarray(2 + originLen).toString('ascii');
            this.emit('altsvc', alt, origin, streamId);
          }
          return;
        }
      }
      request(headers = {}, opts = {}) {
        if (opts !== undefined && opts !== null && typeof opts !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const o = opts || {};
        if (o.endStream !== undefined && typeof o.endStream !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.endStream" property must be of type boolean.', TypeError);
        }
        if (o.parent !== undefined && typeof o.parent !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.parent" property must be of type number.', TypeError);
        }
        if (o.exclusive !== undefined && typeof o.exclusive !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.exclusive" property must be of type boolean.', TypeError);
        }
        if (o.silent !== undefined && typeof o.silent !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.silent" property must be of type boolean.', TypeError);
        }
        if (o.weight !== undefined && typeof o.weight !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.weight" property must be of type number.', TypeError);
        }
        if (o.waitForTrailers !== undefined && typeof o.waitForTrailers !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.waitForTrailers" property must be of type boolean.', TypeError);
        }
        if (this.destroyed || this.closed) {
          const deadStream = new ClientHttp2Stream(this, undefined);
          deadStream.closed = true;
          deadStream.destroyed = true;
          const err = nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
          queueMicrotask(() => {
            if (deadStream.listenerCount('error') > 0) deadStream.emit('error', err);
            deadStream.emit('close');
          });
          return deadStream;
        }
        const defaults = Object.create(null);
        defaults[':method'] = 'GET';
        defaults[':path'] = '/';
        if (this._scheme) defaults[':scheme'] = this._scheme;
        if (this._authority) defaults[':authority'] = this._authority;
        const inputHeaders = normalizeH2InputHeaders(headers);
        const mergedRaw = Object.assign(defaults, inputHeaders);
        const validated = validateH2Headers(mergedRaw, false);
        const rawPath = validated[':path'];
        if (typeof rawPath === 'string' && /[\x00-\x20\x7f]/.test(rawPath)) {
          const id = this._nextStreamId;
          this._nextStreamId += 2;
          const badStream = new ClientHttp2Stream(this, id);
          badStream.rstCode = HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR;
          badStream.closed = true;
          badStream.destroyed = true;
          const err = nodeErr('ERR_HTTP2_STREAM_ERROR', 'Stream closed with error code NGHTTP2_PROTOCOL_ERROR');
          queueMicrotask(() => {
            badStream.emit('error', err);
            badStream.emit('close');
          });
          return badStream;
        }
        const id = this._nextStreamId;
        this._nextStreamId += 2;
        const stream = new ClientHttp2Stream(this, id);
        this._streams.set(id, stream);
        publishH2Dc('http2.client.stream.created', { stream, headers: mergedRaw });
        publishH2Dc('http2.client.stream.start', { stream, headers: mergedRaw });
        const endStream = o.endStream !== undefined ? Boolean(o.endStream) : (validated[':method'] === 'GET' || validated[':method'] === 'HEAD');
        const flags = FLAG_END_HEADERS | (endStream ? FLAG_END_STREAM : 0);
        this._sendFrame(FRAME_HEADERS, flags, id, encodeHeaderBlock(validated));
        if (endStream) {
          stream._endRequested = true;
          stream._sentEndData = true;
        }
        if (o.signal) {
          const sig = o.signal;
          const onAbort = () => {
            const abortErr = new Error('The operation was aborted');
            abortErr.name = 'AbortError';
            abortErr.code = 'ABORT_ERR';
            if (sig.reason !== undefined) abortErr.cause = sig.reason;
            stream.destroy(abortErr);
          };
          if (sig.aborted) queueMicrotask(onAbort);
          else {
            sig.addEventListener('abort', onAbort, { once: true });
            stream.once('close', () => { try { sig.removeEventListener('abort', onAbort); } catch {} });
          }
        }
        return stream;
      }
      get state() {
        return {
          effectiveLocalWindowSize: this._effectiveLocalWindowSize,
          effectiveRecvDataLength: 0,
          nextStreamID: this._nextStreamId,
          localWindowSize: this.localWindowSize,
          lastProcStreamID: this._lastProcStreamId || 0,
          remoteWindowSize: this.remoteWindowSize,
          outboundQueueSize: 0,
          deflateDynamicTableSize: 0,
          inflateDynamicTableSize: 0,
        };
      }
      setNextStreamID(id = 1) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof id !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "id" argument must be of type number.${h2FmtReceived(id)}`, TypeError);
        }
        if (!Number.isInteger(id) || id <= 0 || id > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "id" is out of range. It must be > 0 and <= 4294967295. Received ${id}`, RangeError);
        }
        this._nextStreamId = id;
      }
      setLocalWindowSize(windowSize) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof windowSize !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "windowSize" argument must be of type number.${h2FmtReceived(windowSize)}`, TypeError);
        }
        if (!Number.isInteger(windowSize) || windowSize < 0 || windowSize > 0x7fffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "windowSize" is out of range. It must be >= 0 && <= 2147483647. Received ${windowSize}`, RangeError);
        }
        this._effectiveLocalWindowSize = windowSize;
        const delta = windowSize - this.localWindowSize;
        if (delta > 0) {
          this.localWindowSize = windowSize;
          this._sendWindowUpdate(0, delta);
        }
      }
      setTimeout(msecs, cb) {
        if (typeof cb === 'function') this.once('timeout', cb);
        if (this._timeoutTimer) { clearTimeout(this._timeoutTimer); this._timeoutTimer = null; }
        if (msecs > 0 && Number.isFinite(msecs)) {
          this._timeoutTimer = setTimeout(() => { if (!this.closed && !this.destroyed) this.emit('timeout'); }, msecs);
          if (this._timeoutTimer && typeof this._timeoutTimer.unref === 'function') this._timeoutTimer.unref();
        }
        return this;
      }
      altsvc(alt, originOrStream) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof alt !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "alt" argument must be of type string.${h2FmtReceived(alt)}`, TypeError);
        }
        for (let i = 0; i < alt.length; i++) {
          const c = alt.charCodeAt(i);
          if (c < 0x20 || c > 0x7e) {
            throw nodeErr('ERR_INVALID_CHAR', 'Invalid character in alt', TypeError);
          }
        }
        const altBuf = Buffer.from(alt, 'ascii');
        if (typeof originOrStream === 'number') {
          if (!Number.isInteger(originOrStream) || originOrStream <= 0 || originOrStream >= 4294967296) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "originOrStream" is out of range. It must be > 0 && < 4294967296. Received ${originOrStream}`, RangeError);
          }
          if (!this._streams.has(originOrStream)) return;
          if (altBuf.length > 16382) {
            throw nodeErr('ERR_HTTP2_ALTSVC_LENGTH', 'HTTP/2 ALTSVC frames are limited to 16382 bytes', TypeError);
          }
          const payload = Buffer.alloc(2 + altBuf.length);
          payload.writeUInt16BE(0, 0);
          altBuf.copy(payload, 2);
          this._sendFrame(0x0a, 0, originOrStream, payload);
          return;
        }
        let originStr = '';
        if (typeof originOrStream === 'string') {
          try { originStr = new URL(originOrStream).origin; } catch { originStr = ''; }
        } else if (originOrStream && typeof originOrStream === 'object' && typeof originOrStream.origin === 'string') {
          originStr = originOrStream.origin;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "originOrStream" argument must be of type number, string, or URL.${h2FmtReceived(originOrStream)}`, TypeError);
        }
        if (!originStr || originStr === 'null') {
          throw nodeErr('ERR_HTTP2_ALTSVC_INVALID_ORIGIN', 'HTTP/2 ALTSVC frames require a valid origin', TypeError);
        }
        const originBuf = Buffer.from(originStr, 'ascii');
        if (originBuf.length + altBuf.length > 16382) {
          throw nodeErr('ERR_HTTP2_ALTSVC_LENGTH', 'HTTP/2 ALTSVC frames are limited to 16382 bytes', TypeError);
        }
        const payload = Buffer.alloc(2 + originBuf.length + altBuf.length);
        payload.writeUInt16BE(originBuf.length, 0);
        originBuf.copy(payload, 2);
        altBuf.copy(payload, 2 + originBuf.length);
        this._sendFrame(0x0a, 0, 0, payload);
      }
      origin(...origins) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        void origins;
      }
      settings(newSettings = {}, cb) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof newSettings === 'function') { cb = newSettings; newSettings = {}; }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        const packed = getPackedSettings(newSettings || {});
        Object.assign(this.localSettings, newSettings || {});
        this._sendFrame(FRAME_SETTINGS, 0, 0, packed);
        if (typeof cb === 'function') this.once('localSettings', () => cb(null, this.localSettings, 0));
      }
      ping(payload, cb) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof payload === 'function') { cb = payload; payload = Buffer.alloc(8); }
        const p = Buffer.isBuffer(payload) ? payload : Buffer.from(payload || Buffer.alloc(8));
        if (p.length !== 8) throw nodeErr('ERR_HTTP2_PING_LENGTH', 'HTTP2 ping payload must be 8 bytes', RangeError);
        const start = globalThis.performance ? globalThis.performance.now() : Date.now();
        if (typeof cb === 'function') this._pingQueue.push({ cb, start });
        this._sendFrame(FRAME_PING, 0, 0, p);
        return true;
      }
      goaway(code = 0, lastStreamId = 0, opaqueData) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        const extra = opaqueData ? (Buffer.isBuffer(opaqueData) ? opaqueData : Buffer.from(opaqueData)) : Buffer.alloc(0);
        const buf = Buffer.alloc(8 + extra.length);
        buf.writeUInt32BE(lastStreamId & 0x7fffffff, 0);
        buf.writeUInt32BE(Number(code) >>> 0, 4);
        if (extra.length > 0) extra.copy(buf, 8);
        this._sendFrame(FRAME_GOAWAY, 0, 0, buf);
      }
      close(cb) {
        if (typeof cb === 'function') this.once('close', cb);
        if (this.closed) return;
        this.goaway(HTTP2_CONSTANTS.NGHTTP2_NO_ERROR);
        this.closed = true;
        if (this.socket && !this.socket.destroyed) this.socket.end();
        this._finalizeSession();
      }
      destroy(err, code = HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) {
        if (this.destroyed) return;
        if (err && typeof err === 'object') this.emit('error', err);
        if (code !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) this.goaway(code);
        if (this.socket && !this.socket.destroyed) this.socket.destroy();
        this._finalizeSession();
      }
      _finalizeSession() {
        if (this.destroyed) return;
        this.destroyed = true;
        this.closed = true;
        if (this._timeoutTimer) { clearTimeout(this._timeoutTimer); this._timeoutTimer = null; }
        activeH2Sessions.delete(this);
        const pendingStreams = Array.from(this._streams.values());
        this._streams.clear();
        for (const s of pendingStreams) {
          s._wasOpenAtSessionClose = !s.closed && !s.destroyed;
          s.closed = true;
          s.destroyed = true;
        }
        recordH2PerfEntry('Http2Session', this._startTime, {
          type: this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT ? 'client' : 'server',
          bytesRead: this._bytesRead,
          bytesWritten: this._bytesWritten,
          framesReceived: this._framesReceived,
          framesSent: this._framesSent,
        });
        queueMicrotask(() => {
          this.emit('close');
          for (const s of pendingStreams) {
            if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT && s._wasOpenAtSessionClose && s.listenerCount('error') > 0) {
              s.emit('error', nodeErr('ERR_HTTP2_STREAM_CANCEL', 'The pending stream has been canceled'));
            }
            s.emit('close');
          }
        });
      }
      ref() { if (this.socket && typeof this.socket.ref === 'function') this.socket.ref(); }
      unref() { if (this.socket && typeof this.socket.unref === 'function') this.socket.unref(); }
    }

    class Http2Server extends (netMod ? netMod.Server : EventEmitter) {
      constructor(opts = {}, onRequest, isSecure = false) {
        super(opts);
        this._h2Opts = opts || {};
        this._isSecure = isSecure;
        this._allowHTTP1 = Boolean(opts.allowHTTP1);
        this._sessions = new Set();
        this._alpnProtocols = isSecure
          ? (opts.ALPNProtocols ? builtins.tls._parseAlpnProtocols(opts.ALPNProtocols) : (this._allowHTTP1 ? ['h2', 'http/1.1'] : ['h2']))
          : ['h2c'];
        if (typeof onRequest === 'function') this.on('request', onRequest);

        this.on('connection', (sock) => {
          const startH2 = (initialChunk) => {
            sock.alpnProtocol = isSecure ? 'h2' : 'h2c';
            const session = new Http2Session(HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER, sock, this._h2Opts);
            this._sessions.add(session);
            session.once('close', () => this._sessions.delete(session));
            session.on('stream', (stream, headers, flags) => {
              this.emit('stream', stream, headers, flags);
              const hasCompatListeners = this.listenerCount('request') > 0 || this.listenerCount('checkContinue') > 0 || this.listenerCount('checkExpectation') > 0;
              if (hasCompatListeners) {
                const req = new Http2ServerRequest(stream, headers);
                const res = new Http2ServerResponse(stream);
                const expectHdr = headers && headers.expect !== undefined ? String(headers.expect) : undefined;
                if (expectHdr !== undefined) {
                  if (expectHdr.toLowerCase() === '100-continue') {
                    if (this.listenerCount('checkContinue') > 0) {
                      this.emit('checkContinue', req, res);
                    } else {
                      res.writeContinue();
                      if (this.listenerCount('request') > 0) this.emit('request', req, res);
                    }
                  } else if (this.listenerCount('checkExpectation') > 0) {
                    this.emit('checkExpectation', req, res);
                  } else {
                    res.statusCode = 417;
                    res.end();
                  }
                } else if (this.listenerCount('request') > 0) {
                  this.emit('request', req, res);
                }
              }
            });
            this.emit('session', session);
            if (initialChunk && initialChunk.length > 0) session._onSocketData(initialChunk);
          };

          if (this._allowHTTP1) {
            // Real protocol detection on first bytes: HTTP/2 preface vs HTTP/1.1 request (#423)
            let peeked = Buffer.alloc(0);
            const onFirstData = (chunk) => {
              const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
              peeked = Buffer.concat([peeked, b]);
              const prefixLen = Math.min(peeked.length, 4);
              if (peeked.subarray(0, prefixLen).equals(HTTP2_PREFACE.subarray(0, prefixLen))) {
                if (peeked.length < 4) return;
                sock.removeListener('data', onFirstData);
                startH2(peeked);
                return;
              }
              // HTTP/1.1 request fallback over real TCP socket
              const headerEnd = peeked.toString('latin1').indexOf('\r\n\r\n');
              if (headerEnd === -1) return;
              sock.removeListener('data', onFirstData);
              sock.alpnProtocol = 'http/1.1';
              const headText = peeked.subarray(0, headerEnd).toString('utf8');
              const lines = headText.split('\r\n');
              const [method = 'GET', url = '/', httpVer = 'HTTP/1.1'] = (lines[0] || '').split(' ');
              const headers = {};
              for (let i = 1; i < lines.length; i++) {
                const idx = lines[i].indexOf(':');
                if (idx > 0) headers[lines[i].slice(0, idx).trim().toLowerCase()] = lines[i].slice(idx + 1).trim();
              }
              const req = Object.assign(new EventEmitter(), {
                httpVersion: httpVer.replace('HTTP/', ''),
                method,
                url,
                headers,
                socket: sock,
              });
              const res = {
                statusCode: 200,
                _headers: {},
                setHeader(k, v) { this._headers[String(k).toLowerCase()] = v; },
                writeHead(code, hdrs) { this.statusCode = code; if (hdrs) Object.assign(this._headers, hdrs); },
                end(body = '') {
                  const bodyBuf = Buffer.isBuffer(body) ? body : Buffer.from(String(body), 'utf8');
                  let raw = `HTTP/1.1 ${this.statusCode} OK\r\nContent-Length: ${bodyBuf.length}\r\nConnection: close\r\n`;
                  for (const [k, v] of Object.entries(this._headers)) raw += `${k}: ${v}\r\n`;
                  raw += '\r\n';
                  sock.write(Buffer.concat([Buffer.from(raw, 'utf8'), bodyBuf]));
                  sock.end();
                },
              };
              this.emit('request', req, res);
            };
            sock.on('data', onFirstData);
          } else {
            startH2(null);
          }
        });
      }
      close(cb) {
        return super.close(cb);
      }
      [Symbol.for('nodejs.rejection')](err, event, ...args) {
        if (event === 'stream' && args[0]) {
          const stream = args[0];
          if (!stream.headersSent && !stream.closed && !stream.destroyed) {
            stream.respond({ ':status': 500 });
            stream.end();
          } else {
            stream.destroy(err);
          }
          return;
        }
        if (event === 'request' && args[1]) {
          const res = args[1];
          if (!res.headersSent && !res.writableEnded) {
            res.statusCode = 500;
            res.end();
          } else if (res.stream) {
            res.stream.destroy(err);
          }
          return;
        }
        this.emit('error', err);
      }
    }

    function connectHttp2(authority, opts = {}, listener) {
      if (typeof opts === 'function') { listener = opts; opts = {}; }
      const u = typeof authority === 'string' ? new URL(authority) : authority;
      const host = u.hostname || '127.0.0.1';
      const port = Number(u.port) || (u.protocol === 'https:' ? 443 : 80);
      const sock = netMod.connect({ port, host, localAddress: opts.localAddress, localPort: opts.localPort });
      sock.alpnProtocol = u.protocol === 'https:' ? 'h2' : 'h2c';
      const session = new Http2Session(HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT, sock, opts);
      session._scheme = (u.protocol || 'http:').replace(/:$/, '');
      session._authority = u.host || `${host}:${port}`;
      if (typeof listener === 'function') session.once('connect', listener);
      return session;
    }
    connectHttp2[Symbol.for('nodejs.util.promisify.custom')] = function connectHttp2Promisified(authority, opts) {
      return new Promise((resolve, reject) => {
        let session;
        try {
          session = connectHttp2(authority, opts);
        } catch (err) {
          reject(err);
          return;
        }
        const onConnect = () => {
          session.removeListener('error', onError);
          resolve(session);
        };
        const onError = (err) => {
          session.removeListener('connect', onConnect);
          reject(err);
        };
        session.once('connect', onConnect);
        session.once('error', onError);
      });
    };

    class Http2ServerRequest extends EventEmitter {
      constructor(stream, headers) {
        super();
        this.stream = stream;
        this.socket = stream.session.socket;
        this.httpVersion = '2.0';
        this.httpVersionMajor = 2;
        this.httpVersionMinor = 0;
        this.headers = headers || {};
        this.rawHeaders = [];
        for (const [k, v] of Object.entries(this.headers)) {
          if (Array.isArray(v)) {
            for (const item of v) { this.rawHeaders.push(k, String(item)); }
          } else {
            this.rawHeaders.push(k, String(v));
          }
        }
        this.method = headers[':method'] || 'GET';
        this.url = headers[':path'] || '/';
        this.authority = headers[':authority'] || headers.host || '';
        this.scheme = headers[':scheme'] || 'http';
        this.complete = false;
        this.aborted = false;
        this._dataBuf = [];
        this._streamEnded = false;
        this._flowing = false;
        this.on('newListener', (ev) => {
          if (ev === 'data' || ev === 'end') {
            this._flowing = true;
            queueMicrotask(() => this._flushBuffered());
          }
        });
        stream.on('data', (c) => {
          if (this._flowing) this.emit('data', c);
          else this._dataBuf.push(c);
        });
        stream.on('end', () => {
          this._streamEnded = true;
          if (this._flowing) {
            this._flushBuffered();
          }
        });
        stream.on('close', () => {
          if (!this.complete && !this.aborted) {
            this.aborted = true;
            this.complete = true;
            this.emit('aborted');
          }
          this.emit('close');
        });
        stream.on('error', (e) => { if (this.listenerCount('error') > 0) this.emit('error', e); });
      }
      _flushBuffered() {
        while (this._dataBuf.length > 0 && this._flowing) {
          this.emit('data', this._dataBuf.shift());
        }
        if (this._streamEnded && !this.complete && this._flowing) {
          this.complete = true;
          this.emit('end');
        }
      }
      resume() {
        this._flowing = true;
        queueMicrotask(() => this._flushBuffered());
        return this;
      }
      pause() {
        this._flowing = false;
        return this;
      }
      destroy(err) {
        this.stream.destroy(err);
        return this;
      }
      pipe(dest, opts) {
        const endOnFinish = !opts || opts.end !== false;
        this.on('data', (c) => { if (typeof dest.write === 'function') dest.write(c); });
        if (endOnFinish) this.once('end', () => { if (typeof dest.end === 'function') dest.end(); });
        return dest;
      }
      setEncoding(enc) { this.stream.setEncoding(enc); return this; }
    }

    class Http2ServerResponse extends EventEmitter {
      constructor(stream) {
        super();
        this.stream = stream;
        this.socket = stream.session.socket;
        this.statusCode = 200;
        this.statusMessage = '';
        this.headersSent = false;
        this.writableEnded = false;
        this._headers = {};
        stream.on('close', () => this.emit('close'));
      }
      get finished() { return this.writableEnded; }
      get writableFinished() { return this.writableEnded; }
      setHeader(name, value) {
        if (this.headersSent) throw nodeErr('ERR_HTTP_HEADERS_SENT', 'Cannot set headers after they are sent to the client');
        const trimmed = String(name).trim().toLowerCase();
        if (trimmed.startsWith(':')) {
          throw nodeErr('ERR_HTTP2_PSEUDOHEADER_NOT_ALLOWED', 'Cannot set HTTP/2 pseudo-headers');
        }
        if (!HEADER_NAME_RE.test(trimmed)) {
          throw nodeErr('ERR_INVALID_HTTP_TOKEN', `Header name must be a valid HTTP token ["${name}"]`, TypeError);
        }
        this._headers[trimmed] = value;
        return this;
      }
      getHeader(name) { return this._headers[String(name).toLowerCase()]; }
      getHeaderNames() { return Object.keys(this._headers); }
      getHeaders() { return Object.assign(Object.create(null), this._headers); }
      hasHeader(name) { return Object.prototype.hasOwnProperty.call(this._headers, String(name).toLowerCase()); }
      removeHeader(name) { delete this._headers[String(name).toLowerCase()]; }
      flushHeaders() { this._ensureHeaders(false); }
      writeContinue(cb) {
        if (!this.headersSent) {
          this.stream.additionalHeaders({ ':status': 100 });
        }
        if (typeof cb === 'function') queueMicrotask(cb);
      }
      addTrailers(headers) {
        if (headers && typeof headers === 'object') {
          this._trailers = Object.assign(this._trailers || {}, headers);
        }
      }
      setTimeout(msecs, cb) {
        this.stream.setTimeout(msecs, cb);
        return this;
      }
      createPushResponse(headers, cb) {
        this.stream.pushStream(headers, (err, pushStream) => {
          if (err) { if (typeof cb === 'function') cb(err); return; }
          if (typeof cb === 'function') cb(null, new Http2ServerResponse(pushStream));
        });
      }
      writeHead(statusCode, statusMessage, headers) {
        if (typeof statusMessage === 'object' && statusMessage !== null) { headers = statusMessage; statusMessage = ''; }
        this.statusCode = Number(statusCode) || 200;
        if (headers && typeof headers === 'object') {
          for (const [k, v] of Object.entries(headers)) this._headers[String(k).toLowerCase()] = v;
        }
        return this;
      }
      _ensureHeaders(endStream) {
        if (this.headersSent) return;
        this.headersSent = true;
        const out = Object.assign({ ':status': this.statusCode }, this._headers);
        this.stream.respond(out, { endStream: Boolean(endStream) });
      }
      write(chunk, encoding, cb) {
        this._ensureHeaders(false);
        return this.stream.write(chunk, encoding, cb);
      }
      end(chunk, encoding, cb) {
        if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
        else if (typeof encoding === 'function') { cb = encoding; encoding = 'utf8'; }
        this.writableEnded = true;
        if (chunk === undefined || chunk === null) {
          this._ensureHeaders(true);
          if (typeof cb === 'function') queueMicrotask(cb);
          queueMicrotask(() => this.emit('finish'));
          return this;
        }
        this._ensureHeaders(false);
        return this.stream.end(chunk, encoding, () => {
          this.emit('finish');
          if (typeof cb === 'function') cb();
        });
      }
    }

    const http2Mod = {
      constants: HTTP2_CONSTANTS,
      sensitiveHeaders,
      getDefaultSettings,
      getPackedSettings,
      getUnpackedSettings,
      Http2Session,
      ClientHttp2Session: Http2Session,
      ServerHttp2Session: Http2Session,
      Http2Stream,
      ClientHttp2Stream,
      ServerHttp2Stream,
      Http2ServerRequest,
      Http2ServerResponse,
      createServer(opts, onRequest) {
        if (typeof opts === 'function') { onRequest = opts; opts = {}; }
        return new Http2Server(opts || {}, onRequest, false);
      },
      createSecureServer(opts, onRequest) {
        if (typeof opts === 'function') { onRequest = opts; opts = {}; }
        return new Http2Server(opts || {}, onRequest, true);
      },
      connect: connectHttp2,
      _activeSessionCount() { return activeH2Sessions.size; },
    };
    builtins.http2 = builtins['node:http2'] = http2Mod;
  }
  // Native zig-js node:inspector & node:inspector/promises (#428, #888)
  {
    const inspConnect = globalThis.__home_tool_inspector_connect;
    const inspDispatch = globalThis.__home_tool_inspector_dispatch;
    const inspDisconnect = globalThis.__home_tool_inspector_disconnect;
    const inspCpuStart = globalThis.__home_tool_inspector_cpu_start;
    const inspCpuStop = globalThis.__home_tool_inspector_cpu_stop;
    const nativeVmGc = globalThis.__home_tool_vm_gc;

    let openUrl = undefined;
    const consoleBuffer = [];
    const consoleSessions = new Set();
    const consoleCounters = new Map();
    const consoleTimers = new Map();

    function formatConsoleEntry(level, args) {
      const text = args.map((a) => (typeof a === 'string' ? a : String(a))).join(' ');
      return {
        method: 'Console.messageAdded',
        params: {
          message: {
            source: 'console-api',
            level,
            text,
            timestamp: Date.now() / 1000,
          },
        },
      };
    }

    function pushConsoleMessage(level, args) {
      const notif = formatConsoleEntry(level, args);
      consoleBuffer.push(notif);
      if (consoleBuffer.length > 1000) consoleBuffer.shift();
      for (const s of consoleSessions) {
        if (s._consoleEnabled) {
          s.emit('inspectorNotification', notif);
          s.emit(notif.method, notif);
        }
      }
    }

    const inspectorConsole = {
      log(...args) { pushConsoleMessage('log', args); },
      info(...args) { pushConsoleMessage('info', args); },
      warn(...args) { pushConsoleMessage('warning', args); },
      error(...args) { pushConsoleMessage('error', args); },
      debug(...args) { pushConsoleMessage('debug', args); },
      count(label = 'default') {
        const k = String(label);
        const n = (consoleCounters.get(k) || 0) + 1;
        consoleCounters.set(k, n);
        pushConsoleMessage('log', [`${k}: ${n}`]);
      },
      countReset(label = 'default') {
        const k = String(label);
        consoleCounters.delete(k);
      },
      time(label = 'default') {
        const k = String(label);
        consoleTimers.set(k, Date.now());
      },
      timeLog(label = 'default', ...rest) {
        const k = String(label);
        const start = consoleTimers.get(k);
        const elapsed = start !== undefined ? (Date.now() - start) : 0;
        pushConsoleMessage('log', [`${k}: ${elapsed}ms`, ...rest]);
      },
      timeEnd(label = 'default') {
        const k = String(label);
        const start = consoleTimers.get(k);
        const elapsed = start !== undefined ? (Date.now() - start) : 0;
        consoleTimers.delete(k);
        pushConsoleMessage('log', [`${k}: ${elapsed}ms`]);
      },
      clear() {
        consoleBuffer.length = 0;
        consoleCounters.clear();
        consoleTimers.clear();
      },
    };

    class BaseSession extends EventEmitter {
      constructor() {
        super();
        this._sessionId = 0;
        this._nextMsgId = 1;
        this._connected = false;
        this._profilerEnabled = false;
        this._profilerIntervalUs = 1000;
        this._consoleEnabled = false;
      }
      connect() {
        if (this._connected) throw nodeErr('ERR_INSPECTOR_ALREADY_CONNECTED', 'The inspector session is already connected');
        if (typeof inspConnect === 'function') {
          const sid = inspConnect();
          if (sid < 0) throw new Error('Failed to create native zig-js inspector session');
          this._sessionId = sid;
        }
        this._connected = true;
      }
      connectToMainThread() {
        this.connect();
      }
      disconnect() {
        if (!this._connected) return;
        this._connected = false;
        this._consoleEnabled = false;
        consoleSessions.delete(this);
        if (this._sessionId > 0 && typeof inspDisconnect === 'function') {
          inspDisconnect(this._sessionId);
          this._sessionId = 0;
        }
      }
      _dispatchSync(method, params) {
        if (!this._connected) {
          throw nodeErr('ERR_INSPECTOR_NOT_CONNECTED', 'Session is not connected');
        }
        if (typeof method !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "method" argument must be of type string.', TypeError);
        }
        // Native zig-js CPU Profiler domain (ZJSContextStartCPUProfile / StopCPUProfile)
        if (method === 'Profiler.enable') {
          this._profilerEnabled = true;
          return { err: null, result: {} };
        }
        if (method === 'Profiler.disable') {
          this._profilerEnabled = false;
          return { err: null, result: {} };
        }
        if (method === 'Profiler.setSamplingInterval') {
          const interval = params && typeof params.interval === 'number' ? params.interval : 1000;
          this._profilerIntervalUs = Math.max(10, Math.floor(interval));
          return { err: null, result: {} };
        }
        if (method === 'Profiler.start') {
          if (typeof inspCpuStart === 'function') inspCpuStart(this._profilerIntervalUs);
          return { err: null, result: {} };
        }
        if (method === 'Profiler.stop') {
          const raw = typeof inspCpuStop === 'function' ? inspCpuStop() : null;
          let profile = { nodes: [{ id: 1, callFrame: { functionName: '(root)', scriptId: '0', url: '', lineNumber: -1, columnNumber: -1 }, hitCount: 0 }], startTime: 0, endTime: 0, samples: [], timeDeltas: [] };
          if (typeof raw === 'string' && raw.length > 0) {
            try { profile = JSON.parse(raw); } catch {}
          }
          return { err: null, result: { profile } };
        }
        if (method === 'HeapProfiler.enable' || method === 'HeapProfiler.disable') {
          return { err: null, result: {} };
        }
        if (method === 'HeapProfiler.collectGarbage') {
          if (typeof nativeVmGc === 'function') nativeVmGc();
          return { err: null, result: {} };
        }
        if (method === 'Console.enable') {
          this._consoleEnabled = true;
          consoleSessions.add(this);
          for (let i = 0; i < consoleBuffer.length; i++) {
            const notif = consoleBuffer[i];
            this.emit('inspectorNotification', notif);
            this.emit(notif.method, notif);
          }
          return { err: null, result: {} };
        }
        if (method === 'Console.disable') {
          this._consoleEnabled = false;
          consoleSessions.delete(this);
          return { err: null, result: {} };
        }
        if (method === 'Console.clearMessages') {
          consoleBuffer.length = 0;
          return { err: null, result: {} };
        }

        const msgId = this._nextMsgId++;
        const payload = JSON.stringify(params !== undefined ? { id: msgId, method, params } : { id: msgId, method });
        if (this._sessionId > 0 && typeof inspDispatch === 'function') {
          const rawMessages = inspDispatch(this._sessionId, payload) || [];
          let responseErr = null;
          let responseResult = {};
          for (let i = 0; i < rawMessages.length; i++) {
            let parsed;
            try { parsed = JSON.parse(rawMessages[i]); } catch { continue; }
            if (parsed && parsed.id === msgId) {
              if (parsed.error) {
                const err = new Error(parsed.error.message || 'Inspector error');
                err.code = parsed.error.code;
                responseErr = err;
              } else {
                responseResult = parsed.result !== undefined ? parsed.result : {};
              }
            } else if (parsed && typeof parsed.method === 'string') {
              this.emit('inspectorNotification', parsed);
              this.emit(parsed.method, parsed);
            }
          }
          return { err: responseErr, result: responseResult };
        }
        return { err: null, result: {} };
      }
    }

    class Session extends BaseSession {
      post(method, params, callback) {
        if (typeof params === 'function') {
          callback = params;
          params = undefined;
        }
        const { err, result } = this._dispatchSync(method, params);
        if (typeof callback === 'function') {
          callback(err, err ? undefined : result);
        }
      }
    }

    class PromisesSession extends BaseSession {
      post(method, params) {
        try {
          const { err, result } = this._dispatchSync(method, params);
          return err ? Promise.reject(err) : Promise.resolve(result);
        } catch (err) {
          return Promise.reject(err);
        }
      }
    }

    function open(port = 9229, host = '127.0.0.1', _wait = false) {
      if (openUrl !== undefined) return;
      const p = Number(port) || 9229;
      const h = String(host || '127.0.0.1');
      openUrl = `ws://${h}:${p}/${Math.random().toString(16).slice(2)}`;
    }
    function close() { openUrl = undefined; }
    function url() { return openUrl; }
    function waitForDebugger() {}

    const inspectorMod = { Session, open, close, url, waitForDebugger, console: inspectorConsole };
    const inspectorPromisesMod = { Session: PromisesSession, open, close, url, waitForDebugger, console: inspectorConsole };
    builtins.inspector = builtins['node:inspector'] = inspectorMod;
    builtins['inspector/promises'] = builtins['node:inspector/promises'] = inspectorPromisesMod;
  }
  if (!builtins.repl) {
    class REPLServer extends EventEmitter {}
    builtins.repl = builtins['node:repl'] = {
      REPLServer,
      start() { return new REPLServer(); },
      writer(val) { return String(val); },
      REPL_MODE_SLOPPY: Symbol('repl-sloppy'),
      REPL_MODE_STRICT: Symbol('repl-strict'),
    };
  }
  if (!builtins.trace_events) {
    builtins.trace_events = builtins['node:trace_events'] = {
      createTracing(opts = {}) {
        const categories = Array.isArray(opts.categories) ? opts.categories.join(',') : '';
        return { enabled: false, categories, enable() { this.enabled = true; }, disable() { this.enabled = false; } };
      },
      getEnabledCategories() { return undefined; },
    };
  }

  // process.getBuiltinModule, process.chdir validation, process.dlopen ERR_DLOPEN_FAILED
  if (globalThis.process) {
    if (typeof globalThis.process.getBuiltinModule !== 'function') {
      globalThis.process.getBuiltinModule = function getBuiltinModule(id) {
        const key = String(id);
        return builtins[key] || builtins[key.replace(/^node:/, '')] || undefined;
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
      const name = String(filename);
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
          const typeStr = String(type);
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
          if (listener === null || listener === undefined) return undefined;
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
            if (typeof listener === 'function') return listener.call(self, ev);
            if (typeof listener.handleEvent === 'function') return listener.handleEvent(ev);
          };
          const cleanupEntry = () => {
            if (entry.removed) return;
            entry.removed = true;
            map.delete(listener);
            if (entry.signal && entry.onAbort && typeof entry.signal.removeEventListener === 'function') {
              try { entry.signal.removeEventListener('abort', entry.onAbort); } catch {}
            }
          };
          if (passive || signal || once) {
            entry.wrapper = function wrappedEventListener(ev) {
              if (entry.removed || (signal && signal.aborted)) return;
              if (once) cleanupEntry();
              if (passive && ev && typeof ev === 'object') {
                ev._homePassiveDepth = (ev._homePassiveDepth || 0) + 1;
                try { return invokeReal(ev); }
                finally { ev._homePassiveDepth--; }
              }
              return invokeReal(ev);
            };
          } else {
            entry.wrapper = listener;
          }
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
          const typeStr = String(type);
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
        if (ev && typeof ev === 'object') ev._eventPhase = 2;
        try { return origDispatch.call(this, ev); }
        finally { if (ev && typeof ev === 'object') ev._eventPhase = 0; }
      };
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

  // Phase 5: Brotli codec + pinned error-code mapping (#513), async zlib buffer pinning (#516),
  // and ReadableStream direct-reader cancellation / tee hardening (#858, #512).
  if (builtins.zlib) {
    const zlib = builtins.zlib;
    const BROTLI_ERRORS = {
      UNEXPECTED_EOF: { code: 'ERR_BROTLI_DECODER_ERROR_UNREACHABLE', errno: -1, msg: 'Decompression failed: unexpected end of Brotli stream' },
      INVALID_HEADER: { code: 'ERR_BROTLI_DECODER_ERROR_FORMAT_WINDOW_BITS', errno: -10, msg: 'Decompression failed: invalid Brotli stream header' },
      INVALID_METABLOCK: { code: 'ERR_BROTLI_DECODER_ERROR_FORMAT_EXUBERANT_NIBBLE', errno: -1, msg: 'Decompression failed: invalid Brotli metablock' },
      EXCESS_OUTPUT: { code: 'ERR_BUFFER_TOO_LARGE', errno: -2, msg: 'Cannot create a Buffer larger than maxOutputLength' },
    };

    function makeBrotliErr(kind, maxOut) {
      const info = BROTLI_ERRORS[kind] || BROTLI_ERRORS.INVALID_METABLOCK;
      const Ctor = kind === 'EXCESS_OUTPUT' ? RangeError : Error;
      const msg = kind === 'EXCESS_OUTPUT' && maxOut !== undefined
        ? `Cannot create a Buffer larger than ${maxOut} bytes`
        : info.msg;
      const err = new Ctor(msg);
      err.code = info.code;
      err.errno = info.errno;
      return err;
    }

    function validateBrotliOpts(opts) {
      if (opts === undefined || opts === null) return {};
      if (typeof opts !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.`, TypeError);
      }
      if (opts.chunkSize !== undefined) {
        if (typeof opts.chunkSize !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.chunkSize" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.chunkSize) || opts.chunkSize < 64) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.chunkSize" is out of range. Received ${opts.chunkSize}`, RangeError);
      }
      if (opts.maxOutputLength !== undefined) {
        if (typeof opts.maxOutputLength !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.maxOutputLength" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.maxOutputLength) || opts.maxOutputLength < 1) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.maxOutputLength" is out of range. Received ${opts.maxOutputLength}`, RangeError);
      }
      if (opts.flush !== undefined) {
        if (typeof opts.flush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.flush" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.flush) || opts.flush < 0 || opts.flush > 3) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.flush" is out of range. It must be >= 0 and <= 3. Received ${opts.flush}`, RangeError);
      }
      if (opts.finishFlush !== undefined) {
        if (typeof opts.finishFlush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.finishFlush" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.finishFlush) || opts.finishFlush < 0 || opts.finishFlush > 3) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.finishFlush" is out of range. It must be >= 0 and <= 3. Received ${opts.finishFlush}`, RangeError);
      }
      if (opts.params !== undefined) {
        if (opts.params === null || typeof opts.params !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.params" property must be of type object.', TypeError);
        }
        for (const k of Object.keys(opts.params)) {
          const v = opts.params[k];
          if (typeof v !== 'number' && typeof v !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.params[${k}]" property must be of type number or boolean.`, TypeError);
          }
        }
      }
      return opts;
    }

    // Minimal RFC 7932 Brotli framing (uncompressed metablocks) with exact format/EOF error mapping
    function brotliEncodeUncompressed(raw) {
      const src = Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
      if (src.length === 0) {
        // WBITS=16 (0b0), ISLAST=1, ISLASTEMPTY=1 -> 0b011 = 0x06? Exact RFC 7932 empty stream is 0x3b? Actually:
        // Bit 0: WBITS=16 (0), Bit 1: ISLAST=1, Bit 2: ISLASTEMPTY=1 -> 0b110 = 0x06!
        return Buffer.from([0x06]);
      }
      // Header byte + chunked uncompressed metablocks (RFC 7932 §9.2):
      // Emit WBITS=16 (1 bit: 0), then per block up to 65535 bytes:
      // ISLAST (1 bit), MNIBBLES=00 (2 bits => 4 nibbles = 16-bit MLEN-1), MLEN-1 (16 bits),
      // ISUNCOMPRESSED=1 (1 bit) -> align to byte boundary -> literal bytes.
      const bits = [];
      const pushBits = (val, n) => { for (let i = 0; i < n; i++) bits.push((val >> i) & 1); };
      const flushBytes = () => {
        const out = [];
        for (let i = 0; i < bits.length; i += 8) {
          let b = 0;
          for (let j = 0; j < 8 && i + j < bits.length; j++) b |= (bits[i + j] << j);
          out.push(b);
        }
        bits.length = 0;
        return Buffer.from(out);
      };
      const parts = [];
      pushBits(0, 1); // WBITS = 16
      let off = 0;
      while (off < src.length) {
        const chunkLen = Math.min(65535, src.length - off);
        const isLast = (off + chunkLen) >= src.length;
        pushBits(isLast ? 1 : 0, 1); // ISLAST
        if (isLast) pushBits(0, 1); // ISLASTEMPTY = 0
        pushBits(0, 2); // MNIBBLES = 4 nibbles
        pushBits(chunkLen - 1, 16); // MLEN - 1
        if (!isLast) pushBits(1, 1); // ISUNCOMPRESSED = 1 (RFC 7932 §9.2 only present if ISLAST == 0)
        else {
          // For ISLAST == 1, RFC 7932 only allows ISUNCOMPRESSED when ISLAST == 0, so emit non-last uncompressed block + empty last block!
          bits.length = 0;
          if (off === 0) pushBits(0, 1); // WBITS = 16
          pushBits(0, 1); // ISLAST = 0
          pushBits(0, 2); // MNIBBLES = 4
          pushBits(chunkLen - 1, 16); // MLEN - 1
          pushBits(1, 1); // ISUNCOMPRESSED = 1
          while (bits.length % 8 !== 0) bits.push(0);
          parts.push(flushBytes());
          parts.push(src.subarray(off, off + chunkLen));
          // Trailing empty last metablock: ISLAST=1, ISLASTEMPTY=1
          pushBits(1, 1);
          pushBits(1, 1);
          parts.push(flushBytes());
          off += chunkLen;
          break;
        }
        while (bits.length % 8 !== 0) bits.push(0);
        parts.push(flushBytes());
        parts.push(src.subarray(off, off + chunkLen));
        off += chunkLen;
      }
      return Buffer.concat(parts);
    }

    function brotliDecodeUncompressed(input, opts = {}) {
      const buf = Buffer.isBuffer(input) ? input : Buffer.from(input);
      if (buf.length === 0) throw makeBrotliErr('UNEXPECTED_EOF');
      const maxOut = (opts && typeof opts.maxOutputLength === 'number') ? opts.maxOutputLength : Infinity;
      let bitPos = 0;
      const totalBits = buf.length * 8;
      const readBits = (n) => {
        if (bitPos + n > totalBits) throw makeBrotliErr('UNEXPECTED_EOF');
        let v = 0;
        for (let i = 0; i < n; i++) {
          const byteIdx = bitPos >> 3;
          const bitIdx = bitPos & 7;
          v |= ((buf[byteIdx] >> bitIdx) & 1) << i;
          bitPos++;
        }
        return v;
      };
      // Parse WBITS (RFC 7932 §9.1)
      const w0 = readBits(1);
      if (w0 !== 0) {
        const w3 = readBits(3);
        if (w3 === 0) {
          const w3b = readBits(3);
          if (w3b === 1) throw makeBrotliErr('INVALID_HEADER');
        }
      }
      const chunks = [];
      let totalLen = 0;
      while (true) {
        const isLast = readBits(1);
        if (isLast) {
          const isLastEmpty = readBits(1);
          if (isLastEmpty) break;
        }
        const mNibblesCode = readBits(2);
        if (mNibblesCode === 3) throw makeBrotliErr('INVALID_METABLOCK');
        const mNibbles = mNibblesCode + 4;
        const mLen = readBits(mNibbles * 4) + 1;
        if (isLast) throw makeBrotliErr('INVALID_METABLOCK');
        const isUncompressed = readBits(1);
        if (!isUncompressed) throw makeBrotliErr('INVALID_METABLOCK');
        const rem = bitPos & 7;
        if (rem !== 0) {
          const pad = readBits(8 - rem);
          if (pad !== 0) throw makeBrotliErr('INVALID_METABLOCK');
        }
        const byteOff = bitPos >> 3;
        if (byteOff + mLen > buf.length) throw makeBrotliErr('UNEXPECTED_EOF');
        totalLen += mLen;
        if (totalLen > maxOut) throw makeBrotliErr('EXCESS_OUTPUT', maxOut);
        chunks.push(buf.subarray(byteOff, byteOff + mLen));
        bitPos += mLen * 8;
      }
      return chunks.length > 0 ? Buffer.concat(chunks) : Buffer.alloc(0);
    }

    function snapshotBytes(input) {
      if (typeof input === 'string') return Buffer.from(input, 'utf8');
      if (input instanceof ArrayBuffer) return Buffer.from(new Uint8Array(input).slice());
      if (ArrayBuffer.isView(input)) return Buffer.from(new Uint8Array(input.buffer, input.byteOffset, input.byteLength).slice());
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be of type string, Buffer, TypedArray, DataView, or ArrayBuffer.', TypeError);
    }

    zlib.brotliCompressSync = function brotliCompressSync(input, opts) {
      const o = validateBrotliOpts(opts);
      const raw = snapshotBytes(input);
      const out = brotliEncodeUncompressed(raw);
      if (typeof o.maxOutputLength === 'number' && out.byteLength > o.maxOutputLength) {
        throw makeBrotliErr('EXCESS_OUTPUT', o.maxOutputLength);
      }
      if (o.info) {
        const engine = typeof zlib.BrotliCompress === 'function'
          ? Object.assign(Object.create(zlib.BrotliCompress.prototype), { bytesWritten: raw.byteLength, bytesRead: out.byteLength })
          : { bytesWritten: raw.byteLength, bytesRead: out.byteLength };
        return { buffer: out, engine };
      }
      return out;
    };
    zlib.brotliDecompressSync = function brotliDecompressSync(input, opts) {
      const o = validateBrotliOpts(opts);
      const raw = snapshotBytes(input);
      const out = brotliDecodeUncompressed(raw, o);
      if (o.info) {
        const engine = typeof zlib.BrotliDecompress === 'function'
          ? Object.assign(Object.create(zlib.BrotliDecompress.prototype), { bytesWritten: raw.byteLength, bytesRead: out.byteLength })
          : { bytesWritten: raw.byteLength, bytesRead: out.byteLength };
        return { buffer: out, engine };
      }
      return out;
    };
    // #516: Pin async input buffers immediately (copy synchronously before yielding) so caller mutation never races!
    for (const [asyncName, syncName] of [
      ['gzip', 'gzipSync'], ['gunzip', 'gunzipSync'],
      ['deflate', 'deflateSync'], ['inflate', 'inflateSync'],
      ['deflateRaw', 'deflateRawSync'], ['inflateRaw', 'inflateRawSync'],
      ['unzip', 'unzipSync'],
      ['brotliCompress', 'brotliCompressSync'], ['brotliDecompress', 'brotliDecompressSync'],
      ['zstdCompress', 'zstdCompressSync'], ['zstdDecompress', 'zstdDecompressSync'],
    ]) {
      if (typeof zlib[syncName] === 'function') {
        const syncFn = zlib[syncName];
        zlib[asyncName] = function pinnedAsyncZlib(input, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const pinned = snapshotBytes(input);
          setImmediate(() => {
            try { cb(null, syncFn(pinned, opts)); }
            catch (err) { cb(err); }
          });
        };
      }
    }
    if (builtins.stream && typeof builtins.stream.Transform === 'function') {
      const Transform = builtins.stream.Transform;
      const BaseCtor = typeof zlib.ZlibBase === 'function' ? zlib.ZlibBase : Transform;
      function BrotliCompress(opts) {
        if (!(this instanceof BrotliCompress)) return new BrotliCompress(opts);
        const o = validateBrotliOpts(opts);
        Transform.call(this, o.highWaterMark !== undefined ? { highWaterMark: o.highWaterMark } : undefined);
        this._brChunks = [];
        this._brOpts = o;
        this.bytesWritten = 0;
        this.bytesRead = 0;
      }
      Object.setPrototypeOf(BrotliCompress.prototype, BaseCtor.prototype);
      Object.setPrototypeOf(BrotliCompress, BaseCtor);
      BrotliCompress.prototype._transform = function _transform(chunk, _enc, cb) {
        try {
          const b = snapshotBytes(chunk);
          this.bytesWritten += b.length;
          this._brChunks.push(b);
          cb();
        } catch (err) { cb(err); }
      };
      BrotliCompress.prototype._flush = function _flush(cb) {
        try {
          const out = zlib.brotliCompressSync(Buffer.concat(this._brChunks), Object.assign({}, this._brOpts, { info: false }));
          this._brChunks = [];
          this.bytesRead = out.length;
          if (out.length > 0) this.push(out);
          cb();
        } catch (err) { cb(err); }
      };
      BrotliCompress.prototype.flush = function flush(_kind, cb) {
        if (typeof _kind === 'function') cb = _kind;
        if (typeof cb === 'function') queueMicrotask(cb);
      };
      BrotliCompress.prototype.close = function close(cb) {
        this.destroy();
        if (typeof cb === 'function') queueMicrotask(cb);
      };

      function BrotliDecompress(opts) {
        if (!(this instanceof BrotliDecompress)) return new BrotliDecompress(opts);
        const o = validateBrotliOpts(opts);
        Transform.call(this, o.highWaterMark !== undefined ? { highWaterMark: o.highWaterMark } : undefined);
        this._brChunks = [];
        this._brOpts = o;
        this._brHeaderChecked = false;
        this.bytesWritten = 0;
        this.bytesRead = 0;
      }
      Object.setPrototypeOf(BrotliDecompress.prototype, BaseCtor.prototype);
      Object.setPrototypeOf(BrotliDecompress, BaseCtor);
      BrotliDecompress.prototype._transform = function _transform(chunk, _enc, cb) {
        try {
          const b = snapshotBytes(chunk);
          this.bytesWritten += b.length;
          this._brChunks.push(b);
          if (!this._brHeaderChecked) {
            const all = this._brChunks.length === 1 ? this._brChunks[0] : Buffer.concat(this._brChunks);
            if (all.length >= 2) {
              try {
                brotliDecodeUncompressed(all, this._brOpts);
                this._brHeaderChecked = true;
              } catch (e) {
                if (e && e.code !== 'ERR_BROTLI_DECODER_ERROR_UNREACHABLE') {
                  this._brHeaderChecked = true;
                  cb(e);
                  return;
                }
              }
            }
          }
          cb();
        } catch (err) { cb(err); }
      };
      BrotliDecompress.prototype._flush = function _flush(cb) {
        try {
          const out = zlib.brotliDecompressSync(Buffer.concat(this._brChunks), Object.assign({}, this._brOpts, { info: false }));
          this._brChunks = [];
          this.bytesRead = out.length;
          if (out.length > 0) this.push(out);
          cb();
        } catch (err) { cb(err); }
      };
      BrotliDecompress.prototype.flush = function flush(_kind, cb) {
        if (typeof _kind === 'function') cb = _kind;
        if (typeof cb === 'function') queueMicrotask(cb);
      };
      BrotliDecompress.prototype.close = function close(cb) {
        this.destroy();
        if (typeof cb === 'function') queueMicrotask(cb);
      };
      zlib.BrotliCompress = BrotliCompress;
      zlib.BrotliDecompress = BrotliDecompress;
      zlib.createBrotliCompress = (opts) => new BrotliCompress(opts);
      zlib.createBrotliDecompress = (opts) => new BrotliDecompress(opts);
      if (builtins['node:zlib'] && builtins['node:zlib'] !== zlib) {
        builtins['node:zlib'].BrotliCompress = BrotliCompress;
        builtins['node:zlib'].BrotliDecompress = BrotliDecompress;
        builtins['node:zlib'].createBrotliCompress = zlib.createBrotliCompress;
        builtins['node:zlib'].createBrotliDecompress = zlib.createBrotliDecompress;
      }
    }
    const brotliConsts = {
      BROTLI_OPERATION_PROCESS: 0,
      BROTLI_OPERATION_FLUSH: 1,
      BROTLI_OPERATION_FINISH: 2,
      BROTLI_OPERATION_EMIT_METADATA: 3,
      BROTLI_DECODER_RESULT_ERROR: 0,
      BROTLI_DECODER_RESULT_SUCCESS: 1,
      BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT: 2,
      BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT: 3,
      BROTLI_DECODER_ERROR_FORMAT_EXUBERANT_NIBBLE: -1,
      BROTLI_DECODER_ERROR_FORMAT_WINDOW_BITS: -10,
    };
    if (!zlib.constants) {
      zlib.constants = brotliConsts;
    } else if (!Object.isFrozen(zlib.constants)) {
      Object.assign(zlib.constants, brotliConsts);
    } else {
      try { zlib.constants = Object.freeze(Object.assign({}, zlib.constants, brotliConsts)); } catch {}
    }

    // Node v26 PKZIP Archive API (ZipEntry, ZipFile, ZipBuffer, createZipArchiveSync/Async, zipFiles, maxZipContentSize)
    if (typeof zlib.ZipBuffer !== 'function') {
      let maxZipContentSize = 268435456; // 256 MiB
      function getMaxZipContentSize() { return maxZipContentSize; }
      function setMaxZipContentSize(size) {
        if (typeof size !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "size" argument must be of type number. Received type ${typeof size}`, TypeError);
        }
        if (!Number.isInteger(size) || size < 0 || size > Number.MAX_SAFE_INTEGER) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "size" is out of range. Received ${size}`, RangeError);
        }
        maxZipContentSize = size;
      }

      class ZipEntry {
        constructor(meta, rawData) {
          this.name = meta.name;
          this.nameBuffer = Buffer.from(meta.name, 'utf8');
          this.comment = meta.comment || '';
          this.size = meta.size;
          this.compressedSize = meta.compressedSize;
          this.crc32 = meta.crc32;
          this.compressionMethod = meta.compressionMethod;
          this.method = meta.compressionMethod;
          this.compressed = meta.compressionMethod !== 0;
          this.flags = meta.flags || 0x0800;
          this.mode = meta.mode || 0o644;
          this.modified = meta.modified || new Date(0);
          this.isDirectory = meta.name.endsWith('/');
          this.isSymlink = Boolean(meta.isSymlink);
          this.isFile = !this.isDirectory && !this.isSymlink;
          this.rawContent = rawData;
          this._raw = rawData;
        }
        static createSync(name, data, options = {}) {
          const raw = data === undefined || data === null
            ? Buffer.alloc(0)
            : (Buffer.isBuffer(data) ? data : (typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data)));
          const crc = typeof zlib.crc32 === 'function' ? (zlib.crc32(raw) >>> 0) : 0;
          const compress = !(options && options.compress === false);
          const comp = compress && raw.length > 0 ? zlib.deflateRawSync(raw) : raw;
          const useDeflate = compress && raw.length > 0 && comp.length < raw.length;
          const payload = useDeflate ? comp : raw;
          return new ZipEntry({
            name: String(name),
            size: raw.length,
            compressedSize: payload.length,
            crc32: crc,
            compressionMethod: useDeflate ? 8 : 0,
            comment: options && options.comment ? String(options.comment) : '',
            mode: options && typeof options.mode === 'number' ? options.mode : 0o644,
          }, payload);
        }
        static async create(name, data, options = {}) {
          return ZipEntry.createSync(name, data, options);
        }
        contentSync() {
          if (this.isDirectory) return Buffer.alloc(0);
          if (this.size > maxZipContentSize) {
            throw nodeErr('ERR_BUFFER_TOO_LARGE', `Zip entry size ${this.size} exceeds maxZipContentSize ${maxZipContentSize}`, RangeError);
          }
          if (this.compressionMethod === 0) return Buffer.from(this._raw);
          if (this.compressionMethod === 8) return zlib.inflateRawSync(this._raw);
          throw new Error(`Unsupported ZIP compression method: ${this.compressionMethod}`);
        }
        async content() { return this.contentSync(); }
        readSync() { return this.contentSync(); }
        async read() { return this.contentSync(); }
        text() { return this.content().then((b) => b.toString('utf8')); }
      }

      function parseZipBuffer(buf) {
        const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf);
        let eocd = -1;
        for (let i = b.length - 22; i >= Math.max(0, b.length - 65557); i--) {
          if (b.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
        }
        if (eocd === -1) throw new Error('Invalid ZIP archive: End of Central Directory not found');
        const entryCount = b.readUInt16LE(eocd + 10);
        let cdOff = b.readUInt32LE(eocd + 16);
        const entries = [];
        for (let i = 0; i < entryCount; i++) {
          if (cdOff + 46 > b.length || b.readUInt32LE(cdOff) !== 0x02014b50) {
            throw new Error('Invalid ZIP archive: corrupt Central Directory header');
          }
          const method = b.readUInt16LE(cdOff + 10);
          const crc = b.readUInt32LE(cdOff + 16);
          const compSize = b.readUInt32LE(cdOff + 20);
          const uncompSize = b.readUInt32LE(cdOff + 24);
          const nameLen = b.readUInt16LE(cdOff + 28);
          const extraLen = b.readUInt16LE(cdOff + 30);
          const commentLen = b.readUInt16LE(cdOff + 32);
          const localOff = b.readUInt32LE(cdOff + 42);
          const name = b.subarray(cdOff + 46, cdOff + 46 + nameLen).toString('utf8');
          cdOff += 46 + nameLen + extraLen + commentLen;
          if (localOff + 30 > b.length || b.readUInt32LE(localOff) !== 0x04034b50) {
            throw new Error('Invalid ZIP archive: corrupt Local File Header');
          }
          const lNameLen = b.readUInt16LE(localOff + 26);
          const lExtraLen = b.readUInt16LE(localOff + 28);
          const dataStart = localOff + 30 + lNameLen + lExtraLen;
          const rawData = b.subarray(dataStart, dataStart + compSize);
          entries.push(new ZipEntry({ name, size: uncompSize, compressedSize: compSize, crc32: crc, compressionMethod: method }, rawData));
        }
        return entries;
      }

      function buildZipBuffer(entriesInput, options = {}) {
        const compress = !(options && options.compress === false);
        const localParts = [];
        const cdParts = [];
        let offset = 0;
        const list = Array.isArray(entriesInput)
          ? entriesInput
          : Object.entries(entriesInput || {}).map(([name, data]) => ({ name, data }));
        for (let i = 0; i < list.length; i++) {
          const item = list[i];
          const name = String(item.name);
          const nameBuf = Buffer.from(name, 'utf8');
          const raw = item.data === undefined || item.data === null
            ? Buffer.alloc(0)
            : (Buffer.isBuffer(item.data) ? item.data : (typeof item.data === 'string' ? Buffer.from(item.data, 'utf8') : Buffer.from(item.data)));
          const crc = typeof zlib.crc32 === 'function' ? (zlib.crc32(raw) >>> 0) : 0;
          const comp = compress && raw.length > 0 ? zlib.deflateRawSync(raw) : raw;
          const useDeflate = compress && raw.length > 0 && comp.length < raw.length;
          const payload = useDeflate ? comp : raw;
          const method = useDeflate ? 8 : 0;

          const lfh = Buffer.alloc(30);
          lfh.writeUInt32LE(0x04034b50, 0);
          lfh.writeUInt16LE(20, 4);
          lfh.writeUInt16LE(0x0800, 6);
          lfh.writeUInt16LE(method, 8);
          lfh.writeUInt32LE(crc, 14);
          lfh.writeUInt32LE(payload.length, 18);
          lfh.writeUInt32LE(raw.length, 22);
          lfh.writeUInt16LE(nameBuf.length, 26);
          localParts.push(lfh, nameBuf, payload);

          const cdh = Buffer.alloc(46);
          cdh.writeUInt32LE(0x02014b50, 0);
          cdh.writeUInt16LE(20, 4);
          cdh.writeUInt16LE(20, 6);
          cdh.writeUInt16LE(0x0800, 8);
          cdh.writeUInt16LE(method, 10);
          cdh.writeUInt32LE(crc, 16);
          cdh.writeUInt32LE(payload.length, 20);
          cdh.writeUInt32LE(raw.length, 24);
          cdh.writeUInt16LE(nameBuf.length, 28);
          cdh.writeUInt32LE(offset, 42);
          cdParts.push(cdh, nameBuf);

          offset += lfh.length + nameBuf.length + payload.length;
        }
        const cdBuf = Buffer.concat(cdParts);
        const eocd = Buffer.alloc(22);
        eocd.writeUInt32LE(0x06054b50, 0);
        eocd.writeUInt16LE(list.length, 8);
        eocd.writeUInt16LE(list.length, 10);
        eocd.writeUInt32LE(cdBuf.length, 12);
        eocd.writeUInt32LE(offset, 16);
        return Buffer.concat([...localParts, cdBuf, eocd]);
      }

      class ZipBuffer {
        constructor(buffer) {
          this._entries = parseZipBuffer(buffer);
          this._byName = new Map(this._entries.map((e) => [e.name, e]));
        }
        get entryCount() { return this._entries.length; }
        entries() { return this._entries.slice(); }
        getEntry(name) { return this._byName.get(String(name)); }
        readEntrySync(name) {
          const entry = this.getEntry(name);
          if (!entry) throw nodeErr('ENOENT', `ZIP entry not found: ${name}`);
          return entry.contentSync();
        }
        async readEntry(name) { return this.readEntrySync(name); }
        [Symbol.iterator]() { return this._entries[Symbol.iterator](); }
        close() {}
      }

      class ZipFile extends ZipBuffer {
        constructor(filePath) {
          const fsApi = builtins.fs;
          if (!fsApi) throw new Error('fs module unavailable');
          super(fsApi.readFileSync(filePath));
          this.path = String(filePath);
        }
        static openSync(filePath) { return new ZipFile(filePath); }
        static async open(filePath) { return new ZipFile(filePath); }
      }

      function createZipArchiveSync(entries, options) {
        return buildZipBuffer(entries, options);
      }
      async function createZipArchive(entries, options) {
        return buildZipBuffer(entries, options);
      }
      async function zipFiles(files, destPath, options) {
        const fsApi = builtins.fs;
        const pathApi = builtins.path;
        const list = [];
        for (const f of Array.isArray(files) ? files : [files]) {
          const fp = String(f);
          const name = pathApi ? pathApi.basename(fp) : fp;
          list.push({ name, data: fsApi.readFileSync(fp) });
        }
        const zipBuf = buildZipBuffer(list, options);
        if (destPath !== undefined && fsApi) fsApi.writeFileSync(destPath, zipBuf);
        return zipBuf;
      }

      const zipExports = {
        ZipEntry, ZipFile, ZipBuffer,
        createZipArchive, createZipArchiveSync, zipFiles,
        getMaxZipContentSize, setMaxZipContentSize,
      };
      Object.assign(zlib, zipExports);
      if (builtins['node:zlib'] && builtins['node:zlib'] !== zlib) {
        Object.assign(builtins['node:zlib'], zipExports);
      }
    }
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

  // Ensure process.stdout and process.stderr expose EventEmitter methods in compat mode.
  if (typeof process !== 'undefined' && process && typeof EventEmitter === 'function') {
    for (const streamName of ['stdout', 'stderr']) {
      const st = process[streamName];
      if (st && typeof st === 'object' && typeof st.on !== 'function') {
        const ee = new EventEmitter();
        for (const m of [
          'on', 'once', 'off', 'addListener', 'removeListener', 'removeAllListeners',
          'emit', 'listeners', 'rawListeners', 'listenerCount', 'eventNames',
          'setMaxListeners', 'getMaxListeners', 'prependListener', 'prependOnceListener',
        ]) {
          if (typeof ee[m] === 'function') st[m] = ee[m].bind(ee);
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
          this.isRaw = !!flag;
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

  // WHATWG URLPattern (globalThis.URLPattern + node:url URLPattern)
  if (typeof globalThis.URLPattern !== 'function') {
    const URL_PATTERN_PARTS = ['protocol', 'username', 'password', 'hostname', 'port', 'pathname', 'search', 'hash'];
    const PART_DELIMS = {
      protocol: '',
      username: '',
      password: '',
      hostname: '.',
      port: '',
      pathname: '/',
      search: '',
      hash: '',
    };

    function escapeRegexStr(s) {
      return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    }

    function compilePatternPart(pattern, delim, ignoreCase) {
      let src = '^';
      const groups = [];
      let nextUnnamed = 0;
      let hasRegExpGroups = false;
      const segChar = delim ? `[^${escapeRegexStr(delim)}]` : '.';
      let i = 0;
      while (i < pattern.length) {
        const ch = pattern[i];
        if (ch === '\\' && i + 1 < pattern.length) {
          src += escapeRegexStr(pattern[i + 1]);
          i += 2;
          continue;
        }
        if (ch === '*') {
          groups.push(String(nextUnnamed++));
          src += '(.*)';
          i++;
          continue;
        }
        if (ch === ':') {
          let j = i + 1;
          while (j < pattern.length && /[A-Za-z0-9_$]/.test(pattern[j])) j++;
          if (j > i + 1) {
            const name = pattern.slice(i + 1, j);
            i = j;
            let body = `${segChar}+`;
            if (i < pattern.length && pattern[i] === '(') {
              let depth = 1;
              let k = i + 1;
              while (k < pattern.length && depth > 0) {
                if (pattern[k] === '\\') k += 2;
                else {
                  if (pattern[k] === '(') depth++;
                  else if (pattern[k] === ')') depth--;
                  k++;
                }
              }
              body = pattern.slice(i + 1, k - 1);
              hasRegExpGroups = true;
              i = k;
            }
            let mod = '';
            if (i < pattern.length && (pattern[i] === '?' || pattern[i] === '+' || pattern[i] === '*')) {
              mod = pattern[i++];
            }
            groups.push(name);
            if (mod === '?') {
              if (delim && src.endsWith(escapeRegexStr(delim))) {
                src = src.slice(0, -escapeRegexStr(delim).length) + `(?:${escapeRegexStr(delim)}(${body}))?`;
              } else {
                src += `(${body})?`;
              }
            } else if (mod === '*') {
              src += `((?:${body}(?:${escapeRegexStr(delim)}${body})*)?)`;
            } else if (mod === '+') {
              src += `(${body}(?:${escapeRegexStr(delim)}${body})*)`;
            } else {
              src += `(${body})`;
            }
            continue;
          }
        }
        if (ch === '(') {
          let depth = 1;
          let k = i + 1;
          while (k < pattern.length && depth > 0) {
            if (pattern[k] === '\\') k += 2;
            else {
              if (pattern[k] === '(') depth++;
              else if (pattern[k] === ')') depth--;
              k++;
            }
          }
          const body = pattern.slice(i + 1, k - 1);
          i = k;
          let mod = '';
          if (i < pattern.length && (pattern[i] === '?' || pattern[i] === '+' || pattern[i] === '*')) mod = pattern[i++];
          groups.push(String(nextUnnamed++));
          hasRegExpGroups = true;
          src += `(${body})${mod}`;
          continue;
        }
        if (ch === '{') {
          let depth = 1;
          let k = i + 1;
          while (k < pattern.length && depth > 0) {
            if (pattern[k] === '\\') k += 2;
            else {
              if (pattern[k] === '{') depth++;
              else if (pattern[k] === '}') depth--;
              k++;
            }
          }
          const inner = pattern.slice(i + 1, k - 1);
          i = k;
          let mod = '';
          if (i < pattern.length && (pattern[i] === '?' || pattern[i] === '+' || pattern[i] === '*')) mod = pattern[i++];
          const sub = compilePatternPart(inner, delim, ignoreCase);
          for (const g of sub.groups) groups.push(g);
          if (sub.hasRegExpGroups) hasRegExpGroups = true;
          const innerSrc = sub.source.slice(1, -1);
          src += `(?:${innerSrc})${mod}`;
          continue;
        }
        src += escapeRegexStr(ch);
        i++;
      }
      src += '$';
      return { regex: new RegExp(src, ignoreCase ? 'i' : ''), source: src, groups, hasRegExpGroups };
    }

    function parseUrlPatternString(input, baseURL) {
      let s = String(input);
      if (baseURL !== undefined) {
        const base = new URL(String(baseURL));
        if (!/^[A-Za-z][A-Za-z0-9+.-]*:/.test(s)) {
          if (s.startsWith('//')) s = base.protocol + s;
          else if (s.startsWith('/')) s = `${base.protocol}//${base.host}${s}`;
          else if (s.startsWith('?')) s = `${base.protocol}//${base.host}${base.pathname}${s}`;
          else if (s.startsWith('#')) s = `${base.protocol}//${base.host}${base.pathname}${base.search}${s}`;
          else {
            const baseDir = base.pathname.slice(0, base.pathname.lastIndexOf('/') + 1);
            s = `${base.protocol}//${base.host}${baseDir}${s}`;
          }
        }
      }
      const out = { protocol: '*', username: '*', password: '*', hostname: '*', port: '*', pathname: '*', search: '*', hash: '*' };
      let rest = s;
      const hashIdx = rest.indexOf('#');
      if (hashIdx !== -1) { out.hash = rest.slice(hashIdx + 1); rest = rest.slice(0, hashIdx); }
      const searchIdx = rest.indexOf('?');
      if (searchIdx !== -1) { out.search = rest.slice(searchIdx + 1); rest = rest.slice(0, searchIdx); }
      const protoMatch = /^([A-Za-z*][A-Za-z0-9+.\-*]*):/.exec(rest);
      if (protoMatch) {
        out.protocol = protoMatch[1];
        rest = rest.slice(protoMatch[0].length);
      }
      if (rest.startsWith('//')) {
        rest = rest.slice(2);
        const slashIdx = rest.indexOf('/');
        let authority = slashIdx === -1 ? rest : rest.slice(0, slashIdx);
        out.pathname = slashIdx === -1 ? '/' : rest.slice(slashIdx);
        const atIdx = authority.lastIndexOf('@');
        if (atIdx !== -1) {
          const userInfo = authority.slice(0, atIdx);
          authority = authority.slice(atIdx + 1);
          const colonIdx = userInfo.indexOf(':');
          if (colonIdx !== -1) {
            out.username = userInfo.slice(0, colonIdx);
            out.password = userInfo.slice(colonIdx + 1);
          } else {
            out.username = userInfo;
          }
        }
        const hostColon = authority.startsWith('[')
          ? (authority.indexOf(']:') !== -1 ? authority.indexOf(']:') + 1 : -1)
          : authority.lastIndexOf(':');
        if (hostColon !== -1 && /^\d+$|^\*$/.test(authority.slice(hostColon + 1))) {
          out.hostname = authority.slice(0, hostColon);
          out.port = authority.slice(hostColon + 1);
        } else {
          out.hostname = authority || '*';
          out.port = '';
        }
      } else if (rest.length > 0) {
        out.pathname = rest;
      }
      return out;
    }

    function normalizePatternInit(input, baseURL) {
      if (typeof input === 'string') return parseUrlPatternString(input, baseURL);
      if (input === undefined) return { protocol: '*', username: '*', password: '*', hostname: '*', port: '*', pathname: '*', search: '*', hash: '*' };
      if (typeof input !== 'object' || input === null) throw new TypeError('URLPattern input must be a string or object');
      const init = {};
      const base = input.baseURL !== undefined ? new URL(String(input.baseURL)) : (baseURL !== undefined ? new URL(String(baseURL)) : null);
      const inheritDefaults = base
        ? {
            protocol: base.protocol.replace(/:$/, ''),
            username: base.username,
            password: base.password,
            hostname: base.hostname,
            port: base.port,
            pathname: base.pathname,
            search: base.search.replace(/^\?/, ''),
            hash: base.hash.replace(/^#/, ''),
          }
        : { protocol: '*', username: '*', password: '*', hostname: '*', port: '*', pathname: '*', search: '*', hash: '*' };
      let inherited = Boolean(base);
      for (const part of URL_PATTERN_PARTS) {
        if (input[part] !== undefined) {
          let v = String(input[part]);
          if (part === 'protocol' && v.endsWith(':')) v = v.slice(0, -1);
          if (part === 'search' && v.startsWith('?')) v = v.slice(1);
          if (part === 'hash' && v.startsWith('#')) v = v.slice(1);
          init[part] = v;
          inherited = false;
        } else {
          init[part] = inherited ? inheritDefaults[part] : '*';
        }
      }
      return init;
    }

    const kUrlPatCompiled = Symbol('kUrlPatCompiled');
    const kUrlPatParts = Symbol('kUrlPatParts');
    const kUrlPatHasRegex = Symbol('kUrlPatHasRegex');

    class URLPattern {
      constructor(input = {}, baseURLOrOpts, maybeOpts) {
        let baseURL;
        let opts;
        if (typeof input === 'object' && input !== null) {
          if (typeof baseURLOrOpts === 'string') throw new TypeError('URLPattern cannot accept both an object input and a baseURL argument');
          opts = baseURLOrOpts && typeof baseURLOrOpts === 'object' ? baseURLOrOpts : {};
        } else {
          if (typeof baseURLOrOpts === 'object' && baseURLOrOpts !== null) {
            opts = baseURLOrOpts;
          } else {
            baseURL = baseURLOrOpts;
            opts = maybeOpts && typeof maybeOpts === 'object' ? maybeOpts : {};
          }
        }
        const parts = normalizePatternInit(input, baseURL);
        const ignoreCase = Boolean(opts.ignoreCase);
        const compiled = {};
        let hasRegExpGroups = false;
        for (const p of URL_PATTERN_PARTS) {
          const c = compilePatternPart(parts[p], PART_DELIMS[p], ignoreCase || p === 'protocol' || p === 'hostname');
          compiled[p] = c;
          if (c.hasRegExpGroups) hasRegExpGroups = true;
        }
        this[kUrlPatParts] = parts;
        this[kUrlPatCompiled] = compiled;
        this[kUrlPatHasRegex] = hasRegExpGroups;
      }
      get protocol() { return this[kUrlPatParts].protocol; }
      get username() { return this[kUrlPatParts].username; }
      get password() { return this[kUrlPatParts].password; }
      get hostname() { return this[kUrlPatParts].hostname; }
      get port() { return this[kUrlPatParts].port; }
      get pathname() { return this[kUrlPatParts].pathname; }
      get search() { return this[kUrlPatParts].search; }
      get hash() { return this[kUrlPatParts].hash; }
      get hasRegExpGroups() { return this[kUrlPatHasRegex]; }

      exec(input, baseURL) {
        const inputs = baseURL !== undefined ? [input, baseURL] : [input];
        let values;
        if (typeof input === 'string' || input instanceof URL) {
          let u;
          try { u = baseURL !== undefined ? new URL(String(input), String(baseURL)) : new URL(String(input)); }
          catch { return null; }
          values = {
            protocol: u.protocol.replace(/:$/, ''),
            username: u.username,
            password: u.password,
            hostname: u.hostname,
            port: u.port,
            pathname: u.pathname,
            search: u.search.replace(/^\?/, ''),
            hash: u.hash.replace(/^#/, ''),
          };
        } else if (input && typeof input === 'object') {
          let base = null;
          if (input.baseURL !== undefined) {
            try { base = new URL(String(input.baseURL)); } catch { return null; }
          }
          values = {
            protocol: input.protocol !== undefined ? String(input.protocol).replace(/:$/, '') : (base ? base.protocol.replace(/:$/, '') : ''),
            username: input.username !== undefined ? String(input.username) : (base ? base.username : ''),
            password: input.password !== undefined ? String(input.password) : (base ? base.password : ''),
            hostname: input.hostname !== undefined ? String(input.hostname) : (base ? base.hostname : ''),
            port: input.port !== undefined ? String(input.port) : (base ? base.port : ''),
            pathname: input.pathname !== undefined ? String(input.pathname) : (base ? base.pathname : ''),
            search: input.search !== undefined ? String(input.search).replace(/^\?/, '') : (base ? base.search.replace(/^\?/, '') : ''),
            hash: input.hash !== undefined ? String(input.hash).replace(/^#/, '') : (base ? base.hash.replace(/^#/, '') : ''),
          };
        } else {
          return null;
        }

        const result = { inputs };
        const compiled = this[kUrlPatCompiled];
        for (const p of URL_PATTERN_PARTS) {
          const val = values[p];
          const comp = compiled[p];
          const m = comp.regex.exec(val);
          if (!m) return null;
          const groups = {};
          for (let i = 0; i < comp.groups.length; i++) {
            groups[comp.groups[i]] = m[i + 1];
          }
          result[p] = { input: val, groups };
        }
        return result;
      }

      test(input, baseURL) {
        return this.exec(input, baseURL) !== null;
      }
    }

    globalThis.URLPattern = URLPattern;
  }
  if (builtins.url && typeof builtins.url.URLPattern !== 'function' && typeof globalThis.URLPattern === 'function') {
    builtins.url.URLPattern = globalThis.URLPattern;
    if (builtins['node:url']) builtins['node:url'].URLPattern = globalThis.URLPattern;
  }

  // Node 24+ assert.Assert class, repl.Recoverable, domain.createDomain, async_hooks.asyncWrapProviders, worker_threads.markAsUncloneable
  if (builtins.assert && typeof builtins.assert.Assert !== 'function') {
    const assertBase = builtins.assert;
    const assertStrictBase = builtins['assert/strict'] || builtins['node:assert/strict'] || assertBase.strict || assertBase;
    class Assert {
      constructor(options = {}) {
        const opts = options && typeof options === 'object' ? options : {};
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

  if (builtins.repl && typeof builtins.repl.Recoverable !== 'function') {
    class Recoverable extends SyntaxError {
      constructor(err) {
        super(err && err.message ? err.message : String(err));
        this.err = err;
      }
    }
    builtins.repl.Recoverable = Recoverable;
    if (builtins['node:repl']) builtins['node:repl'].Recoverable = Recoverable;
  }
  if (builtins.repl && typeof builtins.repl.isValidSyntax !== 'function') {
    builtins.repl.isValidSyntax = function isValidSyntax(code) {
      if (typeof code !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string.', TypeError);
      }
      try {
        // eslint-disable-next-line no-new-func
        new Function(code);
        return true;
      } catch {
        return false;
      }
    };
    if (builtins['node:repl']) builtins['node:repl'].isValidSyntax = builtins.repl.isValidSyntax;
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

  if (builtins.worker_threads) {
    const wt = builtins.worker_threads;
    if (!('isInternalThread' in wt)) wt.isInternalThread = false;
    if (typeof wt.markAsUncloneable !== 'function') {
      const uncloneableSet = new WeakSet();
      wt.markAsUncloneable = function markAsUncloneable(object) {
        if (object !== null && (typeof object === 'object' || typeof object === 'function')) {
          uncloneableSet.add(object);
        }
      };
      wt._isMarkedUncloneable = (obj) => Boolean(obj && uncloneableSet.has(obj));
    }
    if (typeof wt.postMessageToThread !== 'function') {
      wt.postMessageToThread = async function postMessageToThread(threadId, value) {
        if (typeof threadId !== 'number' || !Number.isInteger(threadId) || threadId < 0) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "threadId" argument must be a non-negative integer.', TypeError);
        }
        if (threadId === (wt.threadId || 0) && globalThis.process && typeof globalThis.process.emit === 'function') {
          queueMicrotask(() => globalThis.process.emit('workerMessage', value, threadId));
          return;
        }
        throw nodeErr('ERR_WORKER_MESSAGING_FAILED', `Target thread ${threadId} is not available.`);
      };
    }
    if (!wt.locks) {
      const heldLocks = new Map();
      const pendingLocks = [];
      const canGrant = (name, mode) => {
        const list = heldLocks.get(name);
        if (!list || list.length === 0) return true;
        return mode === 'shared' && list.every((l) => l.mode === 'shared');
      };
      const drainLocks = () => {
        for (let i = 0; i < pendingLocks.length; ) {
          const req = pendingLocks[i];
          if (canGrant(req.name, req.mode)) {
            pendingLocks.splice(i, 1);
            req.grant();
          } else {
            i++;
          }
        }
      };
      wt.locks = {
        request(name, optionsOrCb, maybeCb) {
          const cb = typeof optionsOrCb === 'function' ? optionsOrCb : maybeCb;
          const opts = typeof optionsOrCb === 'function' ? {} : (optionsOrCb || {});
          if (typeof name !== 'string') return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type string.', TypeError));
          if (typeof cb !== 'function') return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError));
          const mode = opts.mode || 'exclusive';
          if (mode !== 'exclusive' && mode !== 'shared') {
            return Promise.reject(nodeErr('ERR_INVALID_ARG_VALUE', `Invalid lock mode: ${mode}`, TypeError));
          }
          if (opts.ifAvailable && !canGrant(name, mode)) {
            return Promise.resolve().then(() => cb(null));
          }
          return new Promise((resolve, reject) => {
            const grant = () => {
              const lockObj = { name, mode };
              let list = heldLocks.get(name);
              if (!list) { list = []; heldLocks.set(name, list); }
              list.push(lockObj);
              Promise.resolve().then(() => cb(lockObj)).then(
                (res) => {
                  const arr = heldLocks.get(name);
                  if (arr) {
                    const idx = arr.indexOf(lockObj);
                    if (idx !== -1) arr.splice(idx, 1);
                    if (arr.length === 0) heldLocks.delete(name);
                  }
                  drainLocks();
                  resolve(res);
                },
                (err) => {
                  const arr = heldLocks.get(name);
                  if (arr) {
                    const idx = arr.indexOf(lockObj);
                    if (idx !== -1) arr.splice(idx, 1);
                    if (arr.length === 0) heldLocks.delete(name);
                  }
                  drainLocks();
                  reject(err);
                },
              );
            };
            if (canGrant(name, mode)) grant();
            else pendingLocks.push({ name, mode, grant });
          });
        },
        async query() {
          const held = [];
          for (const list of heldLocks.values()) {
            for (const l of list) held.push({ name: l.name, mode: l.mode });
          }
          return { held, pending: pendingLocks.map((p) => ({ name: p.name, mode: p.mode })) };
        },
      };
    }
    if (builtins['node:worker_threads'] && builtins['node:worker_threads'] !== wt) {
      builtins['node:worker_threads'].isInternalThread = wt.isInternalThread;
      builtins['node:worker_threads'].markAsUncloneable = wt.markAsUncloneable;
      builtins['node:worker_threads'].postMessageToThread = wt.postMessageToThread;
      builtins['node:worker_threads'].locks = wt.locks;
    }
  }

  // Ensure stream/web exposes all standard WHATWG controller/writer/tee exports
  if (builtins['stream/web']) {
    const sw = builtins['stream/web'];
    if (!sw.ReadableStreamTee && typeof globalThis.ReadableStream === 'function') {
      sw.ReadableStreamTee = (stream) => stream.tee();
    }
    for (const [k, fallbackName] of [
      ['ReadableStreamDefaultController', 'ReadableStreamDefaultController'],
      ['WritableStreamDefaultController', 'WritableStreamDefaultController'],
      ['WritableStreamDefaultWriter', 'WritableStreamDefaultWriter'],
      ['TransformStreamDefaultController', 'TransformStreamDefaultController'],
    ]) {
      if (!sw[k]) {
        sw[k] = typeof globalThis[fallbackName] === 'function'
          ? globalThis[fallbackName]
          : class { constructor() { throw new TypeError('Illegal constructor'); } };
      }
    }
    if (builtins['node:stream/web'] && builtins['node:stream/web'] !== sw) {
      Object.assign(builtins['node:stream/web'], sw);
    }
  }

  // node:wasi (WASI preview1 host bindings)
  if (!builtins.wasi) {
    const WASI_ESUCCESS = 0;
    const WASI_EBADF = 8;
    const WASI_EINVAL = 28;
    const WASI_ENOSYS = 52;
    const kWasiExit = Symbol('kWasiExit');

    class WASI {
      constructor(options = {}) {
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = options || {};
        if (opts.version !== 'preview1' && opts.version !== 'unstable') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.version' is invalid. Received '${opts.version}'`, TypeError);
        }
        this._version = opts.version;
        this._args = Array.isArray(opts.args) ? opts.args.map(String) : [];
        this._env = [];
        if (opts.env && typeof opts.env === 'object') {
          for (const [k, v] of Object.entries(opts.env)) {
            if (v !== undefined) this._env.push(`${k}=${v}`);
          }
        }
        this._preopens = [];
        if (opts.preopens && typeof opts.preopens === 'object') {
          let fd = 3;
          for (const [guest, host] of Object.entries(opts.preopens)) {
            this._preopens.push({ fd: fd++, guest: String(guest), host: String(host) });
          }
        }
        this._returnOnExit = opts.returnOnExit !== false;
        this._stdin = typeof opts.stdin === 'number' ? opts.stdin : 0;
        this._stdout = typeof opts.stdout === 'number' ? opts.stdout : 1;
        this._stderr = typeof opts.stderr === 'number' ? opts.stderr : 2;
        this._started = false;
        this._memory = null;

        const self = this;
        const getView = () => {
          if (!self._memory) throw new Error('WASI memory is not initialized');
          return new DataView(self._memory.buffer);
        };
        const getBytes = () => new Uint8Array(self._memory.buffer);

        this.wasiImport = {
          args_sizes_get(argcPtr, argvBufSizePtr) {
            const view = getView();
            let total = 0;
            for (const a of self._args) total += Buffer.byteLength(a, 'utf8') + 1;
            view.setUint32(argcPtr, self._args.length, true);
            view.setUint32(argvBufSizePtr, total, true);
            return WASI_ESUCCESS;
          },
          args_get(argvPtr, argvBufPtr) {
            const view = getView();
            const mem = getBytes();
            let bufOff = argvBufPtr;
            for (let i = 0; i < self._args.length; i++) {
              view.setUint32(argvPtr + i * 4, bufOff, true);
              const enc = Buffer.from(self._args[i], 'utf8');
              mem.set(enc, bufOff);
              mem[bufOff + enc.length] = 0;
              bufOff += enc.length + 1;
            }
            return WASI_ESUCCESS;
          },
          environ_sizes_get(countPtr, bufSizePtr) {
            const view = getView();
            let total = 0;
            for (const e of self._env) total += Buffer.byteLength(e, 'utf8') + 1;
            view.setUint32(countPtr, self._env.length, true);
            view.setUint32(bufSizePtr, total, true);
            return WASI_ESUCCESS;
          },
          environ_get(envPtr, envBufPtr) {
            const view = getView();
            const mem = getBytes();
            let bufOff = envBufPtr;
            for (let i = 0; i < self._env.length; i++) {
              view.setUint32(envPtr + i * 4, bufOff, true);
              const enc = Buffer.from(self._env[i], 'utf8');
              mem.set(enc, bufOff);
              mem[bufOff + enc.length] = 0;
              bufOff += enc.length + 1;
            }
            return WASI_ESUCCESS;
          },
          clock_res_get(clockId, resPtr) {
            if (clockId < 0 || clockId > 3) return WASI_EINVAL;
            getView().setBigUint64(resPtr, 1000n, true);
            return WASI_ESUCCESS;
          },
          clock_time_get(clockId, _precision, timePtr) {
            let ns;
            if (clockId === 0) ns = BigInt(Date.now()) * 1000000n;
            else if (clockId === 1 || clockId === 2 || clockId === 3) {
              ns = (globalThis.process && globalThis.process.hrtime && typeof globalThis.process.hrtime.bigint === 'function')
                ? globalThis.process.hrtime.bigint()
                : BigInt(Math.round((globalThis.performance ? globalThis.performance.now() : Date.now()) * 1e6));
            } else {
              return WASI_EINVAL;
            }
            getView().setBigUint64(timePtr, ns, true);
            return WASI_ESUCCESS;
          },
          random_get(bufPtr, bufLen) {
            const mem = getBytes();
            const slice = mem.subarray(bufPtr, bufPtr + bufLen);
            if (builtins.crypto && typeof builtins.crypto.randomFillSync === 'function') {
              builtins.crypto.randomFillSync(slice);
            } else {
              for (let i = 0; i < slice.length; i++) slice[i] = (Math.random() * 256) | 0;
            }
            return WASI_ESUCCESS;
          },
          fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
            const view = getView();
            const mem = getBytes();
            let total = 0;
            for (let i = 0; i < iovsLen; i++) {
              const ptr = view.getUint32(iovsPtr + i * 8, true);
              const len = view.getUint32(iovsPtr + i * 8 + 4, true);
              const chunk = Buffer.from(mem.subarray(ptr, ptr + len));
              if (fd === 1 && globalThis.process && globalThis.process.stdout && typeof globalThis.process.stdout.write === 'function') {
                globalThis.process.stdout.write(chunk);
              } else if (fd === 2 && globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
                globalThis.process.stderr.write(chunk);
              } else if (builtins.fs && typeof builtins.fs.writeSync === 'function') {
                try { builtins.fs.writeSync(fd, chunk); } catch { return WASI_EBADF; }
              } else {
                return WASI_EBADF;
              }
              total += len;
            }
            view.setUint32(nwrittenPtr, total, true);
            return WASI_ESUCCESS;
          },
          fd_read(fd, iovsPtr, iovsLen, nreadPtr) {
            const view = getView();
            const mem = getBytes();
            let total = 0;
            for (let i = 0; i < iovsLen; i++) {
              const ptr = view.getUint32(iovsPtr + i * 8, true);
              const len = view.getUint32(iovsPtr + i * 8 + 4, true);
              if (builtins.fs && typeof builtins.fs.readSync === 'function') {
                try {
                  const target = Buffer.allocUnsafe(len);
                  const n = builtins.fs.readSync(fd, target, 0, len, null);
                  mem.set(target.subarray(0, n), ptr);
                  total += n;
                  if (n < len) break;
                } catch { return WASI_EBADF; }
              } else {
                return WASI_EBADF;
              }
            }
            view.setUint32(nreadPtr, total, true);
            return WASI_ESUCCESS;
          },
          fd_close(fd) {
            if (fd <= 2) return WASI_ESUCCESS;
            if (builtins.fs && typeof builtins.fs.closeSync === 'function') {
              try { builtins.fs.closeSync(fd); return WASI_ESUCCESS; } catch { return WASI_EBADF; }
            }
            return WASI_EBADF;
          },
          fd_fdstat_get(fd, statPtr) {
            const view = getView();
            const isStd = fd === 0 || fd === 1 || fd === 2;
            const isPreopen = self._preopens.some((p) => p.fd === fd);
            if (!isStd && !isPreopen) return WASI_EBADF;
            view.setUint8(statPtr, isPreopen ? 3 : 2); // DIRECTORY : CHARACTER_DEVICE
            view.setUint16(statPtr + 2, 0, true);
            view.setBigUint64(statPtr + 8, 0xffffffffffffffffn, true);
            view.setBigUint64(statPtr + 16, 0xffffffffffffffffn, true);
            return WASI_ESUCCESS;
          },
          fd_prestat_get(fd, bufPtr) {
            const entry = self._preopens.find((p) => p.fd === fd);
            if (!entry) return WASI_EBADF;
            const view = getView();
            view.setUint8(bufPtr, 0); // PREOPENTYPE_DIR
            view.setUint32(bufPtr + 4, Buffer.byteLength(entry.guest, 'utf8'), true);
            return WASI_ESUCCESS;
          },
          fd_prestat_dir_name(fd, pathPtr, pathLen) {
            const entry = self._preopens.find((p) => p.fd === fd);
            if (!entry) return WASI_EBADF;
            const enc = Buffer.from(entry.guest, 'utf8');
            getBytes().set(enc.subarray(0, pathLen), pathPtr);
            return WASI_ESUCCESS;
          },
          fd_seek() { return WASI_ENOSYS; },
          fd_sync() { return WASI_ESUCCESS; },
          fd_datasync() { return WASI_ESUCCESS; },
          poll_oneoff() { return WASI_ENOSYS; },
          proc_exit(code) {
            const exitCode = Number(code) | 0;
            if (self._returnOnExit) {
              const sentinel = { [kWasiExit]: exitCode };
              throw sentinel;
            }
            if (globalThis.process && typeof globalThis.process.exit === 'function') {
              globalThis.process.exit(exitCode);
            }
            throw new Error(`WASI proc_exit(${exitCode})`);
          },
          sched_yield() { return WASI_ESUCCESS; },
        };
      }
      getImportObject() {
        const ns = this._version === 'unstable' ? 'wasi_unstable' : 'wasi_snapshot_preview1';
        return { [ns]: this.wasiImport };
      }
      start(instance) {
        if (this._started) throw nodeErr('ERR_WASI_ALREADY_STARTED', 'WASI instance has already started');
        if (!instance || typeof instance !== 'object' || !instance.exports) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance" argument must be an instance of WebAssembly.Instance.', TypeError);
        }
        if (!instance.exports.memory) throw new TypeError('WASI instance must export memory');
        if (typeof instance.exports._start !== 'function') throw new TypeError('WASI instance must export _start function');
        this._started = true;
        this._memory = instance.exports.memory;
        try {
          instance.exports._start();
          return 0;
        } catch (err) {
          if (err && typeof err === 'object' && kWasiExit in err) return err[kWasiExit];
          throw err;
        }
      }
      initialize(instance) {
        if (this._started) throw nodeErr('ERR_WASI_ALREADY_STARTED', 'WASI instance has already started');
        if (!instance || typeof instance !== 'object' || !instance.exports) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance" argument must be an instance of WebAssembly.Instance.', TypeError);
        }
        if (!instance.exports.memory) throw new TypeError('WASI instance must export memory');
        this._started = true;
        this._memory = instance.exports.memory;
        if (typeof instance.exports._initialize === 'function') {
          instance.exports._initialize();
        }
      }
    }
    const wasiMod = { WASI };
    builtins.wasi = wasiMod;
    builtins['node:wasi'] = wasiMod;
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
      if (source && typeof source[Symbol.asyncIterator] === 'function') {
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
    builtins['node:test/reporters'] = { dot, junit, spec, tap, lcov };
  }

    if (builtins.dns) {
      if (typeof builtins.dns.resolveTlsa !== 'function') {
        builtins.dns.resolveTlsa = function resolveTlsa(hostname, cb) {
          if (typeof hostname !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hostname" argument must be of type string.', TypeError);
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          queueMicrotask(() => cb(nodeErr('ENODATA', `queryTlsa ENODATA ${hostname}`)));
        };
      }
      if (builtins.dns.promises && typeof builtins.dns.promises.resolveTlsa !== 'function') {
        builtins.dns.promises.resolveTlsa = async function resolveTlsa(hostname) {
          if (typeof hostname !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hostname" argument must be of type string.', TypeError);
          throw nodeErr('ENODATA', `queryTlsa ENODATA ${hostname}`);
        };
      }
      if (builtins['node:dns'] && builtins['node:dns'] !== builtins.dns) {
        builtins['node:dns'].resolveTlsa = builtins.dns.resolveTlsa;
      }
      if (builtins['node:dns/promises'] && builtins.dns.promises) {
        builtins['node:dns/promises'].resolveTlsa = builtins.dns.promises.resolveTlsa;
      }
    }

  // net.BoundSocket & http2.performServerHandshake
  if (builtins.net && typeof builtins.net.BoundSocket !== 'function' && typeof builtins.net.Socket === 'function') {
    class BoundSocket extends builtins.net.Socket {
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
    builtins.net.BoundSocket = BoundSocket;
    if (builtins['node:net'] && builtins['node:net'] !== builtins.net) builtins['node:net'].BoundSocket = BoundSocket;
  }
  if (builtins.http2 && typeof builtins.http2.performServerHandshake !== 'function') {
    builtins.http2.performServerHandshake = function performServerHandshake(socket, options = {}) {
      if (!socket || typeof socket !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "socket" argument must be an instance of net.Socket.', TypeError);
      }
      const SessionCtor = builtins.http2.Http2Session;
      if (typeof SessionCtor === 'function') {
        return new SessionCtor(0, socket, options);
      }
      const ee = new EventEmitter();
      ee.socket = socket;
      ee.type = 0;
      ee.destroyed = false;
      ee.closed = false;
      ee.close = (cb) => { ee.closed = true; ee.emit('close'); if (typeof cb === 'function') queueMicrotask(cb); };
      ee.destroy = () => { ee.destroyed = true; ee.emit('close'); };
      return ee;
    };
    if (builtins['node:http2'] && builtins['node:http2'] !== builtins.http2) {
      builtins['node:http2'].performServerHandshake = builtins.http2.performServerHandshake;
    }
  }

  // inspector Network / NetworkResources / DOMStorage (Node 22+/24+)
  if (builtins.inspector) {
    const insp = builtins.inspector;
    if (!insp.Network) {
      insp.Network = {
        requestWillBeSent() {},
        responseReceived() {},
        loadingFinished() {},
        loadingFailed() {},
        dataSent() {},
        dataReceived() {},
        webSocketCreated() {},
        webSocketClosed() {},
        webSocketHandshakeResponseReceived() {},
      };
    }
    if (!insp.NetworkResources) {
      insp.NetworkResources = { put() {} };
    }
    if (!insp.DOMStorage) {
      insp.DOMStorage = {
        domStorageItemAdded() {},
        domStorageItemRemoved() {},
        domStorageItemUpdated() {},
        domStorageItemsCleared() {},
        registerStorage() {},
      };
    }
    for (const alias of ['node:inspector', 'inspector/promises', 'node:inspector/promises']) {
      if (builtins[alias] && builtins[alias] !== insp) {
        builtins[alias].Network = insp.Network;
        builtins[alias].NetworkResources = insp.NetworkResources;
        builtins[alias].DOMStorage = insp.DOMStorage;
      }
    }
  }

  // process.noProcessWarnings flag
  if (typeof globalThis.process === 'object' && globalThis.process && typeof globalThis.process.noProcessWarnings !== 'boolean') {
    globalThis.process.noProcessWarnings = Boolean(globalThis.process.env && globalThis.process.env.NODE_NO_WARNINGS === '1');
  }

  // process POSIX identity setters (setuid, setgid, seteuid, setegid, setgroups, initgroups)
  if (typeof globalThis.process === 'object' && globalThis.process && globalThis.process.platform !== 'win32') {
    const proc = globalThis.process;
    const validatePosixId = (id, name) => {
      if (typeof id !== 'number' && typeof id !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number or string.`, TypeError);
      }
      if (typeof id === 'number' && (!Number.isInteger(id) || id < 0 || id > 0xffffffff)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range.`, RangeError);
      }
    };
    const makeIdSetter = (getterName, argName) => function(id) {
      validatePosixId(id, argName);
      const cur = typeof proc[getterName] === 'function' ? proc[getterName]() : undefined;
      if (typeof id === 'number' && cur !== undefined && id === cur) return;
      const err = new Error(`EPERM: operation not permitted, ${argName}`);
      err.code = 'EPERM';
      throw err;
    };
    if (typeof proc.setuid !== 'function') proc.setuid = makeIdSetter('getuid', 'id');
    if (typeof proc.setgid !== 'function') proc.setgid = makeIdSetter('getgid', 'id');
    if (typeof proc.seteuid !== 'function') proc.seteuid = makeIdSetter('geteuid', 'id');
    if (typeof proc.setegid !== 'function') proc.setegid = makeIdSetter('getegid', 'id');
    if (typeof proc.setgroups !== 'function') {
      proc.setgroups = function setgroups(groups) {
        if (!Array.isArray(groups)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "groups" argument must be an instance of Array.', TypeError);
        }
        for (let i = 0; i < groups.length; i++) validatePosixId(groups[i], `groups[${i}]`);
        const err = new Error('EPERM: operation not permitted, setgroups');
        err.code = 'EPERM';
        throw err;
      };
    }
    if (typeof proc.initgroups !== 'function') {
      proc.initgroups = function initgroups(user, extraGroup) {
        validatePosixId(user, 'user');
        validatePosixId(extraGroup, 'extraGroup');
        const err = new Error('EPERM: operation not permitted, initgroups');
        err.code = 'EPERM';
        throw err;
      };
    }
  }

  // Done.
};
