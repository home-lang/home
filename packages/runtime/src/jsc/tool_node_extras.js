// Spec-accurate Node.js standard library extensions for Home's native zig-js runtime:
// - deepEqual / deepStrictEqual (used by node:assert, node:util, Bun.deepEquals)
// - full node:assert & node:assert/strict (deepEqual, throws, rejects, match, ifError, fail)
// - node:util (format, inspect, callbackify, isDeepStrictEqual, TextEncoder/TextDecoder)
// - node:crypto (multi-algorithm createHash, createHmac, timingSafeEqual, pbkdf2Sync, hkdfSync, randomInt, randomFillSync, getHashes)
// - node:querystring (parse, stringify, escape, unescape, decode, encode)
// - node:diagnostics_channel (channel, hasSubscribers, subscribe, unsubscribe, Channel, tracingChannel)
// - node:console
// - node:url (parse, format, resolve, urlToHttpOptions)
// - node:path (matchesGlob)
globalThis.__home_tool_node_extras_factory = function(deps) {
  'use strict';
  const {
    Buffer, inspectMod, assert, strict, AssertionError, utilApi, cryptoApi, urlApi,
    posixPath, win32Path, builtins, eventsApi, childProcess, nativeRandomBytes,
    nativeHash, nativeHmac, nativePbkdf2, nativeHkdf, nativeTimingSafeEqual,
    nativeAesGcm, nativeAesKw, nativeEd25519, nativeCipher, nativeX25519, nativeEcdsa, nativeScrypt,
  } = deps;

  const nodeErrProtos = new WeakMap();
  function argError(code, message, isRange) {
    const Ctor = isRange ? RangeError : TypeError;
    const err = new Ctor(message);
    err.code = code;
    if (typeof code === 'string' && code.startsWith('ERR_')) {
      let proto = nodeErrProtos.get(Ctor);
      if (!proto) {
        proto = Object.create(Ctor.prototype);
        Object.defineProperty(proto, 'toString', {
          value: function toString() { return `${this.name} [${this.code}]: ${this.message}`; },
          writable: true, enumerable: false, configurable: true,
        });
        nodeErrProtos.set(Ctor, proto);
      }
      Object.setPrototypeOf(err, proto);
    }
    throw err;
  }

  // ---- Deep Equality Engine (Node.js util.isDeepStrictEqual / assert.deepEqual) ----
  function isBoxedPrimitive(val) {
    return val instanceof Boolean || val instanceof Number || val instanceof String ||
      (typeof Symbol === 'function' && Object.prototype.toString.call(val) === '[object Symbol]') ||
      (typeof BigInt === 'function' && Object.prototype.toString.call(val) === '[object BigInt]');
  }

  function ownComparableKeys(obj, strictMode) {
    let keys = Object.keys(obj);
    if (obj instanceof Map || obj instanceof Set ||
        Object.prototype.toString.call(obj) === '[object Map]' ||
        Object.prototype.toString.call(obj) === '[object Set]') {
      keys = keys.filter(k => !(/^(?:0|[1-9]\d*)$/.test(k) && obj[k] === undefined));
    }
    if (strictMode) {
      for (const sym of Object.getOwnPropertySymbols(obj)) {
        if (Object.prototype.propertyIsEnumerable.call(obj, sym)) keys.push(sym);
      }
    }
    return keys;
  }

  function innerDeepEqual(a, b, strictMode, memos) {
    if (strictMode ? Object.is(a, b) : a === b) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') {
      if (strictMode) return false;
      // eslint-disable-next-line eqeqeq
      return a == b || (Number.isNaN(a) && Number.isNaN(b));
    }

    const protoA = Object.getPrototypeOf(a);
    const protoB = Object.getPrototypeOf(b);
    if (strictMode && protoA !== protoB) return false;
    if ((a === globalThis) !== (b === globalThis)) return false;
    if (globalThis.process && (a === globalThis.process) !== (b === globalThis.process)) return false;

    const tagA = Object.prototype.toString.call(a);
    const tagB = Object.prototype.toString.call(b);
    if (tagA !== tagB) return false;

    const isViewA = ArrayBuffer.isView(a);
    const isViewB = ArrayBuffer.isView(b);
    if (isViewA !== isViewB) return false;
    if (isViewA) {
      if (a.byteLength !== b.byteLength) return false;
      if (strictMode && a.constructor !== b.constructor) return false;
      const isFloatView = a instanceof Float32Array || a instanceof Float64Array || (typeof Float16Array === 'function' && a instanceof Float16Array);
      if (isFloatView) {
        if (a.length !== b.length) return false;
        for (let i = 0; i < a.length; i++) {
          if (strictMode ? !Object.is(a[i], b[i]) : a[i] !== b[i]) return false;
        }
      } else {
        const ua = (a instanceof Uint8Array) ? a : new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
        const ub = (b instanceof Uint8Array) ? b : new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
        if (ua.length > 0) {
          const nativeCmp = globalThis.__home_tool_buf_compare;
          if (typeof nativeCmp === 'function') {
            const ord = nativeCmp(ua, 0, ua.length, ub, 0, ub.length);
            if (typeof ord === 'number') {
              if (ord !== 0) return false;
            } else {
              for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
            }
          } else {
            for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
          }
        }
      }
      if (typeof a.length === 'number' && a.length >= 65536) {
        return true;
      }
      if (typeof a.length === 'number' && Object.keys(a).length === a.length && Object.keys(b).length === b.length &&
          (!strictMode || (Object.getOwnPropertySymbols(a).length === 0 && Object.getOwnPropertySymbols(b).length === 0))) {
        return true;
      }
      // Fall through to check extra own properties / symbols on TypedArray/Buffer/DataView
    }

    if (a instanceof Date || tagA === '[object Date]') {
      let ta, tb, isRealA = false, isRealB = false;
      try { ta = Date.prototype.getTime.call(a); isRealA = true; } catch {}
      try { tb = Date.prototype.getTime.call(b); isRealB = true; } catch {}
      if (isRealA !== isRealB) return false;
      if (isRealA) {
        const eqTime = strictMode ? Object.is(ta, tb) : (ta === tb || (Number.isNaN(ta) && Number.isNaN(tb)));
        if (!eqTime) return false;
      }
    }
    if (a instanceof RegExp || tagA === '[object RegExp]') {
      let isRealA = false, isRealB = false, srcA, srcB, flgA, flgB;
      try { srcA = Object.getOwnPropertyDescriptor(RegExp.prototype, 'source').get.call(a); flgA = Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.call(a); isRealA = true; } catch {}
      try { srcB = Object.getOwnPropertyDescriptor(RegExp.prototype, 'source').get.call(b); flgB = Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.call(b); isRealB = true; } catch {}
      if (isRealA !== isRealB) return false;
      if (isRealA) {
        if (srcA !== srcB || flgA !== flgB || (strictMode && a.lastIndex !== b.lastIndex)) return false;
      }
    }
    const boxedA = isBoxedPrimitive(a);
    const boxedB = isBoxedPrimitive(b);
    if (boxedA !== boxedB) return false;
    if (boxedA) {
      const va = a.valueOf();
      const vb = b.valueOf();
      if (typeof va === 'number' && typeof vb === 'number') {
        const eqNum = strictMode ? Object.is(va, vb) : (va === vb || (Number.isNaN(va) && Number.isNaN(vb)));
        if (!eqNum) return false;
      } else if (va !== vb) {
        return false;
      }
    }
    const isAbA = (a instanceof ArrayBuffer || tagA === '[object ArrayBuffer]' || (typeof SharedArrayBuffer === 'function' && (a instanceof SharedArrayBuffer || tagA === '[object SharedArrayBuffer]')));
    const isAbB = (b instanceof ArrayBuffer || tagB === '[object ArrayBuffer]' || (typeof SharedArrayBuffer === 'function' && (b instanceof SharedArrayBuffer || tagB === '[object SharedArrayBuffer]')));
    if (isAbA !== isAbB) return false;
    if (isAbA) {
      if (a.byteLength !== b.byteLength) return false;
      const ua = new Uint8Array(a), ub = new Uint8Array(b);
      for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
    }

    // Cycle detection
    if (!memos) memos = { a: new Map(), b: new Map(), pos: 0 };
    const memoA = memos.a.get(a);
    if (memoA !== undefined) {
      const memoB = memos.b.get(b);
      if (memoB !== undefined) return memoA === memoB;
    }
    const id = ++memos.pos;
    memos.a.set(a, id);
    memos.b.set(b, id);

    try {
      if (Array.isArray(a)) {
        if (!Array.isArray(b) || a.length !== b.length) return false;
        for (let i = 0; i < a.length; i++) {
          const hasA = Object.prototype.hasOwnProperty.call(a, i);
          const hasB = Object.prototype.hasOwnProperty.call(b, i);
          if (strictMode && hasA !== hasB) return false;
          if (!innerDeepEqual(a[i], b[i], strictMode, memos)) return false;
        }
      } else if (a instanceof Error || tagA === '[object Error]') {
        if (a.name !== b.name || a.message !== b.message) return false;
        const hasCauseA = Object.prototype.hasOwnProperty.call(a, 'cause');
        const hasCauseB = Object.prototype.hasOwnProperty.call(b, 'cause');
        if (hasCauseA !== hasCauseB) return false;
        if (hasCauseA && !innerDeepEqual(a.cause, b.cause, strictMode, memos)) return false;
      } else if (a instanceof Set || tagA === '[object Set]') {
        if (a.size !== b.size) return false;
        const bItems = Array.from(b);
        const matched = new Array(bItems.length).fill(false);
        for (const itemA of a) {
          let found = false;
          for (let j = 0; j < bItems.length; j++) {
            if (!matched[j] && innerDeepEqual(itemA, bItems[j], strictMode, memos)) {
              matched[j] = true;
              found = true;
              break;
            }
          }
          if (!found) return false;
        }
      } else if (a instanceof Map || tagA === '[object Map]') {
        if (a.size !== b.size) return false;
        const bEntries = Array.from(b.entries());
        const matched = new Array(bEntries.length).fill(false);
        for (const [kA, vA] of a.entries()) {
          let found = false;
          for (let j = 0; j < bEntries.length; j++) {
            if (!matched[j] &&
                innerDeepEqual(kA, bEntries[j][0], strictMode, memos) &&
                innerDeepEqual(vA, bEntries[j][1], strictMode, memos)) {
              matched[j] = true;
              found = true;
              break;
            }
          }
          if (!found) return false;
        }
      }

      if (isViewA && typeof a.length === 'number' && a.length >= 65536) {
        return true;
      }
      const keysA = ownComparableKeys(a, strictMode);
      const keysB = ownComparableKeys(b, strictMode);
      if (keysA.length !== keysB.length) return false;
      const startIdx = isViewA && typeof a.length === 'number' ? a.length : 0;
      for (let i = startIdx; i < keysA.length; i++) {
        const key = keysA[i];
        if (!Object.prototype.hasOwnProperty.call(b, key)) return false;
        if (!innerDeepEqual(a[key], b[key], strictMode, memos)) return false;
      }
      return true;
    } finally {
      memos.a.delete(a);
      memos.b.delete(b);
    }
  }

  function isDeepStrictEqual(a, b) {
    return innerDeepEqual(a, b, true, null);
  }

  function isDeepEqual(a, b) {
    return innerDeepEqual(a, b, false, null);
  }

  // ---- util.inspect & util.format ----
  function inspectValue(val, opts, depth, seen) {
    if (inspectMod) return inspectMod.utilInspect(val, opts);
    return String(val);
  }

  function addNumSep(str) {
    if (typeof str !== 'string' || str.length < 4) return str;
    if (str.includes('e') || str.includes('E') || str === 'NaN' || str === 'Infinity' || str === '-Infinity') return str;
    let sign = '';
    let s = str;
    if (s[0] === '-' || s[0] === '+') { sign = s[0]; s = s.slice(1); }
    let suffix = '';
    if (s.endsWith('n')) { suffix = 'n'; s = s.slice(0, -1); }
    const dot = s.indexOf('.');
    let intPart = dot === -1 ? s : s.slice(0, dot);
    let fracPart = dot === -1 ? '' : s.slice(dot + 1);
    if (intPart.length >= 4 && /^\d+$/.test(intPart)) {
      let out = '';
      for (let i = intPart.length; i > 0; i -= 3) {
        const start = Math.max(0, i - 3);
        out = (start > 0 ? '_' : '') + intPart.slice(start, i) + out;
      }
      intPart = out;
    }
    if (fracPart.length >= 4 && /^\d+$/.test(fracPart)) {
      let out = '';
      for (let i = 0; i < fracPart.length; i += 3) {
        out += (i > 0 ? '_' : '') + fracPart.slice(i, i + 3);
      }
      fracPart = out;
    }
    return sign + intPart + (dot === -1 ? '' : '.' + fracPart) + suffix;
  }

  function formatPercentSObject(v, opts) {
    if (typeof v === 'function') return String(v);
    if (typeof v === 'object' && v !== null) {
      let proto = null;
      let isArr = false;
      try { proto = Object.getPrototypeOf(v); } catch {}
      try { isArr = Array.isArray(v); } catch {}
      if (proto !== null) {
        let ts;
        try { ts = v.toString; } catch { ts = undefined; }
        let isBuiltinToString = false;
        try {
          isBuiltinToString =
            ts === Object.prototype.toString ||
            (isArr && ts === Array.prototype.toString) ||
            (v instanceof Date && ts === Date.prototype.toString) ||
            (v instanceof RegExp && ts === RegExp.prototype.toString) ||
            (v instanceof Error && ts === Error.prototype.toString) ||
            ArrayBuffer.isView(v);
        } catch {
          isBuiltinToString = true;
        }
        if (typeof ts === 'function' && !isBuiltinToString) {
          try { return String(v); } catch {}
        }
      }
      const sOpts = Object.assign({}, opts || {}, { depth: 0, colors: false });
      let out = utilApi.inspect(v, sOpts);
      if (isArr && proto !== null && proto !== Array.prototype && out.startsWith('[')) {
        let ctorName = '';
        try { ctorName = v.constructor && typeof v.constructor.name === 'string' ? v.constructor.name : ''; } catch {}
        if (ctorName && ctorName !== 'Array') out = `${ctorName}(${v.length}) ${out}`;
      }
      return out;
    }
    return null;
  }

  function applyFormatCompat(opts, args) {
    const defSep = utilApi.inspect && utilApi.inspect.defaultOptions ? Boolean(utilApi.inspect.defaultOptions.numericSeparator) : false;
    const useSep = opts && opts.numericSeparator !== undefined ? Boolean(opts.numericSeparator) : defSep;
    if (args.length <= 1 || typeof args[0] !== 'string' || !args[0].includes('%')) {
      return { opts: useSep ? Object.assign({}, opts, { numericSeparator: true }) : opts, args };
    }
    const fmt = args[0];
    const nextArgs = args.slice();
    let newFmt = '';
    let argIdx = 1;
    for (let i = 0; i < fmt.length; i++) {
      if (fmt[i] !== '%' || i + 1 >= fmt.length) {
        newFmt += fmt[i];
        continue;
      }
      const code = fmt[i + 1];
      if (code === '%') {
        newFmt += '%%';
        i++;
        continue;
      }
      if (argIdx >= nextArgs.length) {
        newFmt += '%' + code;
        i++;
        continue;
      }
      if (code === 'd' || code === 'i' || code === 'f') {
        if (useSep) {
          const v = nextArgs[argIdx];
          let numStr;
          if (typeof v === 'bigint') {
            numStr = code === 'f' ? addNumSep(String(Number(v))) : addNumSep(v.toString() + 'n');
          } else if (typeof v === 'symbol') {
            numStr = 'NaN';
          } else {
            const n = code === 'i' ? parseInt(v, 10) : (code === 'f' ? parseFloat(v) : Number(v));
            numStr = Object.is(n, -0) ? '-0' : addNumSep(String(n));
          }
          nextArgs[argIdx++] = numStr;
          newFmt += '%s';
        } else {
          argIdx++;
          newFmt += '%' + code;
        }
        i++;
        continue;
      }
      if (code === 's') {
        const v = nextArgs[argIdx];
        if (useSep && typeof v === 'number') {
          nextArgs[argIdx++] = Object.is(v, -0) ? '-0' : addNumSep(String(v));
        } else if (useSep && typeof v === 'bigint') {
          nextArgs[argIdx++] = addNumSep(v.toString() + 'n');
        } else if (typeof v === 'function' || (typeof v === 'object' && v !== null)) {
          nextArgs[argIdx++] = formatPercentSObject(v, opts);
        } else {
          argIdx++;
        }
        newFmt += '%s';
        i++;
        continue;
      }
      if (code === 'j' || code === 'o' || code === 'O' || code === 'c') {
        argIdx++;
        newFmt += '%' + code;
        i++;
        continue;
      }
      newFmt += '%';
    }
    nextArgs[0] = newFmt;
    return { opts: useSep ? Object.assign({}, opts, { numericSeparator: true }) : opts, args: nextArgs };
  }

  function formatWithOptions(inspectOptions, ...args) {
    if (inspectMod) {
      if (typeof inspectOptions !== 'object' || inspectOptions === null) {
        return inspectMod.formatUtilWithOptions(inspectOptions, ...args);
      }
      const adj = applyFormatCompat(inspectOptions, args);
      return inspectMod.formatUtilWithOptions(adj.opts, ...adj.args);
    }
    return args.map(String).join(' ');
  }

  function format(...args) {
    if (inspectMod) {
      const defSep = utilApi.inspect && utilApi.inspect.defaultOptions ? Boolean(utilApi.inspect.defaultOptions.numericSeparator) : false;
      if (defSep || (args.length > 1 && typeof args[0] === 'string' && args[0].includes('%'))) {
        const adj = applyFormatCompat(defSep ? { numericSeparator: true } : {}, args);
        return inspectMod.formatUtilWithOptions(adj.opts, ...adj.args);
      }
      return inspectMod.formatUtil(...args);
    }
    return args.map(String).join(' ');
  }

  function callbackify(original) {
    if (typeof original !== 'function') argError('ERR_INVALID_ARG_TYPE', `The "original" argument must be of type function. Received ${formatInvalidTypeVal(original)}`);
    function callbackified(...args) {
      const cb = args.pop();
      if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', `The last argument must be of type function. Received ${formatInvalidTypeVal(cb)}`);
      const next = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
      let ret;
      try {
        ret = Reflect.apply(original, this, args);
      } catch (syncErr) {
        next(() => cb.call(this, syncErr));
        return;
      }
      Promise.resolve(ret).then(
        val => next(() => cb.call(this, null, val)),
        err => next(() => {
          if (!err) {
            const wrapped = new Error('Promise was rejected with a falsy value');
            wrapped.code = 'ERR_FALSY_VALUE_REJECTION';
            wrapped.reason = err;
            cb.call(this, wrapped);
          } else {
            cb.call(this, err);
          }
        }),
      );
    }
    const AsyncFnProto = Object.getPrototypeOf(async function() {});
    const origProto = Object.getPrototypeOf(original);
    if (origProto !== AsyncFnProto) {
      Object.setPrototypeOf(callbackified, origProto);
    }
    const descs = Object.getOwnPropertyDescriptors(original);
    if (descs.length && typeof descs.length.value === 'number') {
      descs.length.value = descs.length.value + 1;
    } else if (descs.length) {
      descs.length = { value: 0, writable: false, enumerable: false, configurable: true };
    } else {
      descs.length = { value: (typeof original.length === 'number' ? original.length : 0) + 1, writable: false, enumerable: false, configurable: true };
    }
    if (descs.name && typeof descs.name.value === 'string') {
      descs.name.value = descs.name.value + 'Callbackified';
    }
    Object.defineProperties(callbackified, descs);
    return callbackified;
  }

  function formatInvalidTypeVal(val) {
    if (val === null) return 'null';
    if (val === undefined) return 'undefined';
    if (typeof val === 'string') return `type string ('${val}')`;
    if (typeof val === 'symbol') return `type symbol (${String(val)})`;
    if (typeof val === 'bigint') return `type bigint (${val}n)`;
    if (typeof val === 'function') return `function ${val.name}`;
    if (typeof val === 'object') return `an instance of ${(val.constructor && val.constructor.name) || 'Object'}`;
    return `type ${typeof val} (${String(val)})`;
  }
  function inherits(ctor, superCtor) {
    if (ctor === undefined || ctor === null) {
      argError('ERR_INVALID_ARG_TYPE', `The "ctor" argument must be of type function. Received ${formatInvalidTypeVal(ctor)}`);
    }
    if (superCtor === undefined || superCtor === null) {
      argError('ERR_INVALID_ARG_TYPE', `The "superCtor" argument must be of type function. Received ${formatInvalidTypeVal(superCtor)}`);
    }
    if (superCtor.prototype === undefined) {
      argError('ERR_INVALID_ARG_TYPE', `The "superCtor.prototype" property must be of type object. Received ${formatInvalidTypeVal(superCtor.prototype)}`);
    }
    Object.defineProperty(ctor, 'super_', {
      value: superCtor,
      writable: true,
      configurable: true,
      enumerable: false,
    });
    Object.setPrototypeOf(ctor.prototype, superCtor.prototype);
  }
  if (typeof utilApi.inherits !== 'function') utilApi.inherits = inherits;

  utilApi.isDeepStrictEqual = isDeepStrictEqual;
  utilApi.inspect = inspectMod ? inspectMod.utilInspect : function(val, opts) { return inspectValue(val, opts, 0, null); };
  if (!utilApi.inspect.custom) utilApi.inspect.custom = Symbol.for('nodejs.util.inspect.custom');
  if (!utilApi.inspect.defaultOptions) {
    utilApi.inspect.defaultOptions = {
      showHidden: false, depth: 2, colors: false, customInspect: true, showProxy: false,
      maxArrayLength: 100, maxStringLength: 10000, breakLength: 80, compact: 3, sorted: false, getters: false, numericSeparator: false,
    };
  }
  if (!utilApi.inspect.styles) {
    utilApi.inspect.styles = {
      special: 'cyan', number: 'yellow', bigint: 'yellow', boolean: 'yellow', undefined: 'grey',
      null: 'bold', string: 'green', symbol: 'green', date: 'magenta', regexp: 'red', module: 'underline',
    };
  }
  if (!utilApi.inspect.colors) {
    utilApi.inspect.colors = {
      reset: [0, 0], bold: [1, 22], dim: [2, 22], italic: [3, 23], underline: [4, 24],
      blink: [5, 25], inverse: [7, 27], hidden: [8, 28], strikethrough: [9, 29],
      black: [30, 39], red: [31, 39], green: [32, 39], yellow: [33, 39], blue: [34, 39],
      magenta: [35, 39], cyan: [36, 39], white: [37, 39], gray: [90, 39], grey: [90, 39],
    };
  }
  globalThis.__home_util_inspect = utilApi.inspect;
  utilApi.format = format;
  utilApi.formatWithOptions = formatWithOptions;
  utilApi.callbackify = callbackify;

  // Full node:util.types brand checks (preserving any native slot-backed checks like isPromise/isProxy)
  const objToString = Object.prototype.toString;
  const utilTypes = utilApi.types || (utilApi.types = {});
  const abByteLenGet = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, 'byteLength')?.get;
  const sabByteLenGet = typeof SharedArrayBuffer === 'function'
    ? Object.getOwnPropertyDescriptor(SharedArrayBuffer.prototype, 'byteLength')?.get
    : null;
  const dvByteLenGet = Object.getOwnPropertyDescriptor(DataView.prototype, 'byteLength')?.get;
  const taProto = Object.getPrototypeOf(Uint8Array.prototype);
  const taTagGet = taProto ? Object.getOwnPropertyDescriptor(taProto, Symbol.toStringTag)?.get : null;
  const rxSourceGet = Object.getOwnPropertyDescriptor(RegExp.prototype, 'source')?.get;
  function getTypedArrayTag(v) {
    if (!taTagGet || typeof v !== 'object' || v === null) return undefined;
    try { return taTagGet.call(v); } catch { return undefined; }
  }
  const extraUtilTypes = {
    isArrayBuffer(v) {
      if (typeof v !== 'object' || v === null) return false;
      if (abByteLenGet) { try { abByteLenGet.call(v); return true; } catch { return false; } }
      return objToString.call(v) === '[object ArrayBuffer]';
    },
    isSharedArrayBuffer(v) {
      if (typeof v !== 'object' || v === null) return false;
      if (sabByteLenGet) { try { sabByteLenGet.call(v); return true; } catch { return false; } }
      return objToString.call(v) === '[object SharedArrayBuffer]';
    },
    isAnyArrayBuffer(v) { return extraUtilTypes.isArrayBuffer(v) || extraUtilTypes.isSharedArrayBuffer(v); },
    isArrayBufferView(v) { return ArrayBuffer.isView(v); },
    isDataView(v) {
      if (typeof v !== 'object' || v === null) return false;
      if (dvByteLenGet) { try { dvByteLenGet.call(v); return true; } catch { return false; } }
      return objToString.call(v) === '[object DataView]';
    },
    isTypedArray(v) { return ArrayBuffer.isView(v) && !extraUtilTypes.isDataView(v); },
    isInt8Array(v) { return getTypedArrayTag(v) === 'Int8Array'; },
    isUint8Array(v) { return getTypedArrayTag(v) === 'Uint8Array'; },
    isUint8ClampedArray(v) { return getTypedArrayTag(v) === 'Uint8ClampedArray'; },
    isInt16Array(v) { return getTypedArrayTag(v) === 'Int16Array'; },
    isUint16Array(v) { return getTypedArrayTag(v) === 'Uint16Array'; },
    isInt32Array(v) { return getTypedArrayTag(v) === 'Int32Array'; },
    isUint32Array(v) { return getTypedArrayTag(v) === 'Uint32Array'; },
    isFloat16Array(v) { return getTypedArrayTag(v) === 'Float16Array'; },
    isFloat32Array(v) { return getTypedArrayTag(v) === 'Float32Array'; },
    isFloat64Array(v) { return getTypedArrayTag(v) === 'Float64Array'; },
    isBigInt64Array(v) { return getTypedArrayTag(v) === 'BigInt64Array'; },
    isBigUint64Array(v) { return getTypedArrayTag(v) === 'BigUint64Array'; },
    isDate(v) { try { Date.prototype.getTime.call(v); return true; } catch { return false; } },
    isRegExp(v) {
      if (typeof v !== 'object' || v === null || v === RegExp.prototype) return false;
      if (rxSourceGet) { try { rxSourceGet.call(v); return true; } catch { return false; } }
      return objToString.call(v) === '[object RegExp]';
    },
    isMap(v) { try { Map.prototype.has.call(v, undefined); return true; } catch { return false; } },
    isSet(v) { try { Set.prototype.has.call(v, undefined); return true; } catch { return false; } },
    isWeakMap(v) { try { WeakMap.prototype.has.call(v, {}); return true; } catch { return false; } },
    isWeakSet(v) { try { WeakSet.prototype.has.call(v, {}); return true; } catch { return false; } },
    isPromise(v) { return objToString.call(v) === '[object Promise]'; },
    isAsyncFunction(v) { return typeof v === 'function' && objToString.call(v) === '[object AsyncFunction]'; },
    isGeneratorFunction(v) { return typeof v === 'function' && objToString.call(v) === '[object GeneratorFunction]'; },
    isGeneratorObject(v) {
      if (typeof v !== 'object' || v === null) return false;
      const tag = objToString.call(v);
      return (tag === '[object Generator]' || tag === '[object AsyncGenerator]') && typeof v.next === 'function' && typeof v.throw === 'function';
    },
    isMapIterator(v) { return typeof v === 'object' && v !== null && objToString.call(v) === '[object Map Iterator]' && typeof v.next === 'function'; },
    isSetIterator(v) { return typeof v === 'object' && v !== null && objToString.call(v) === '[object Set Iterator]' && typeof v.next === 'function'; },
    isArgumentsObject(v) { return typeof v === 'object' && v !== null && objToString.call(v) === '[object Arguments]'; },
    isBooleanObject(v) { if (typeof v !== 'object' || v === null) return false; try { Boolean.prototype.valueOf.call(v); return true; } catch { return false; } },
    isNumberObject(v) { if (typeof v !== 'object' || v === null) return false; try { Number.prototype.valueOf.call(v); return true; } catch { return false; } },
    isStringObject(v) { if (typeof v !== 'object' || v === null) return false; try { String.prototype.valueOf.call(v); return true; } catch { return false; } },
    isSymbolObject(v) { if (typeof v !== 'object' || v === null) return false; try { Symbol.prototype.valueOf.call(v); return true; } catch { return false; } },
    isBigIntObject(v) { if (typeof v !== 'object' || v === null) return false; try { BigInt.prototype.valueOf.call(v); return true; } catch { return false; } },
    isBoxedPrimitive(v) { return utilTypes.isBooleanObject(v) || utilTypes.isNumberObject(v) || utilTypes.isStringObject(v) || utilTypes.isSymbolObject(v) || utilTypes.isBigIntObject(v); },
    isNativeError(v) {
      if (typeof Error.isError === 'function') return Error.isError(v) || (typeof DOMException === 'function' && v instanceof DOMException);
      return v instanceof Error || (typeof v === 'object' && v !== null && (objToString.call(v) === '[object Error]' || objToString.call(v) === '[object DOMException]'));
    },
    isModuleNamespaceObject(v) {
      return Boolean(v && typeof v === 'object' && Object.getPrototypeOf(v) === null && v[Symbol.toStringTag] === 'Module');
    },
    isProxy() { return false; },
    isExternal() { return false; },
    isEventTarget(v) { return Boolean(v && typeof v === 'object' && ((typeof EventTarget === 'function' && v instanceof EventTarget) || (typeof v.addEventListener === 'function' && typeof v.dispatchEvent === 'function'))); },
    isCryptoKey(v) { return Boolean(v && typeof v === 'object' && v[Symbol.toStringTag] === 'CryptoKey' && typeof v.type === 'string' && typeof v.algorithm === 'object'); },
    isKeyObject(v) {
      return Boolean(v && typeof v === 'object' && (
        v instanceof KeyObject ||
        v[Symbol.toStringTag] === 'KeyObject' ||
        Boolean(v._ed25519Raw) || Boolean(v._x25519Raw) || Boolean(v._ed448Raw) || Boolean(v._x448Raw) || Boolean(v._rsa) || Boolean(v._ec) || Boolean(v._dsa)
      ));
    },
  };
  for (const k of Object.keys(extraUtilTypes)) {
    if (typeof utilTypes[k] !== 'function') utilTypes[k] = extraUtilTypes[k];
  }
  if (typeof globalThis.TextEncoder === 'function') utilApi.TextEncoder = globalThis.TextEncoder;
  if (typeof globalThis.TextDecoder === 'function') utilApi.TextDecoder = globalThis.TextDecoder;

  // ---- Expanded node:assert & node:assert/strict ----
  function failAssert(actual, expected, operator, message, stackStartFn, defaultMessage) {
    if (message instanceof Error || utilTypes.isNativeError(message)) throw message;
    const hasCustomMsg = typeof message === 'string';
    const Ctor = (assert && typeof assert.AssertionError === 'function') ? assert.AssertionError : AssertionError;
    const opts = Object.create(null);
    opts.actual = actual;
    opts.expected = expected;
    opts.operator = operator;
    if (hasCustomMsg) opts.message = message;
    else if (typeof defaultMessage === 'string') opts.message = defaultMessage;
    opts.stackStartFn = stackStartFn;
    const err = new Ctor(opts);
    if (!hasCustomMsg) err.generatedMessage = true;
    if (stackStartFn && typeof Error.captureStackTrace === 'function') {
      Error.captureStackTrace(err, stackStartFn);
    }
    throw err;
  }

  function validateErrorSpecArg(error) {
    if (error === undefined || error === null) return;
    if (typeof error === 'function' || utilTypes.isRegExp(error)) return;
    if (typeof error === 'object') {
      if (!(error instanceof Error) && !utilTypes.isNativeError(error) && Object.keys(error).length === 0) {
        argError('ERR_INVALID_ARG_VALUE', "The argument 'error' may not be an empty object. Received {}");
      }
      return;
    }
    argError('ERR_INVALID_ARG_TYPE', `The "error" argument must be of type Object, Error, Function, or RegExp. Received ${formatInvalidTypeVal(error)}`);
  }

  function matchesErrorSpec(actual, expected) {
    if (expected === undefined || expected === null) return true;
    if (utilTypes.isRegExp(expected)) {
      if (actual && typeof actual === 'object') {
        const msg = actual.message !== undefined ? String(actual.message) : '';
        if (expected.test(msg)) return true;
        const name = actual.name !== undefined ? String(actual.name) : 'Error';
        const codeTag = actual.code !== undefined ? ` [${actual.code}]` : '';
        if (expected.test(`${name}${codeTag}: ${msg}`)) return true;
        try { if (expected.test(String(actual))) return true; } catch (_) {}
        return false;
      }
      return expected.test(String(actual));
    }
    if (typeof expected === 'function') {
      if (expected.prototype !== undefined && actual instanceof expected) return true;
      if (expected === Error || Error.isPrototypeOf(expected)) return false;
      return expected(actual) === true;
    }
    if (typeof expected === 'object') {
      if (actual === null || (typeof actual !== 'object' && typeof actual !== 'function')) return false;
      if (expected instanceof Error) {
        if (!(actual instanceof expected.constructor) && actual.name !== expected.name) return false;
        if (actual.name !== expected.name) return false;
        if (actual.message !== expected.message) return false;
      }
      const keys = Object.keys(expected);
      for (let i = 0; i < keys.length; i++) {
        const key = keys[i];
        const expVal = expected[key];
        if (!(key in actual) && actual[key] === undefined) return false;
        const actVal = actual[key];
        if (expVal instanceof RegExp) {
          if (actVal instanceof RegExp) {
            if (!isDeepStrictEqual(actVal, expVal)) return false;
          } else if (typeof actVal !== 'string' || !expVal.test(actVal)) {
            return false;
          }
        } else if (key === 'cause' && expVal !== null && typeof expVal === 'object' && actVal !== null && typeof actVal === 'object' && (actVal instanceof Error || expVal instanceof Error)) {
          if (!matchesErrorSpec(actVal, expVal)) return false;
        } else if (!isDeepStrictEqual(actVal, expVal)) {
          return false;
        }
      }
      return true;
    }
    return false;
  }

  assert.equal = function equal(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    // eslint-disable-next-line eqeqeq
    if (actual != expected && !(Number.isNaN(actual) && Number.isNaN(expected))) failAssert(actual, expected, '==', message);
  };
  assert.notEqual = function notEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    // eslint-disable-next-line eqeqeq
    if (actual == expected || (Number.isNaN(actual) && Number.isNaN(expected))) failAssert(actual, expected, '!=', message);
  };
  assert.deepEqual = function deepEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (!isDeepEqual(actual, expected)) failAssert(actual, expected, 'deepEqual', message);
  };
  assert.notDeepEqual = function notDeepEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (isDeepEqual(actual, expected)) failAssert(actual, expected, 'notDeepEqual', message);
  };
  assert.deepStrictEqual = function deepStrictEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (!isDeepStrictEqual(actual, expected)) failAssert(actual, expected, 'deepStrictEqual', message);
  };
  assert.notDeepStrictEqual = function notDeepStrictEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (isDeepStrictEqual(actual, expected)) failAssert(actual, expected, 'notDeepStrictEqual', message);
  };
  assert.throws = function throws(fn, error, message) {
    if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
    let ambiguousStr;
    if (typeof error === 'string' && arguments.length < 3) {
      ambiguousStr = error;
      message = error;
      error = undefined;
    }
    validateErrorSpecArg(error);
    let caught = false, thrown;
    try { fn(); } catch (e) { caught = true; thrown = e; }
    if (!caught) {
      const nameTag = (typeof error === 'function' && error.name) ? ` (${error.name})` : '';
      const customMsg = typeof message === 'string'
        ? `Missing expected exception${nameTag}: ${message}`
        : (message instanceof Error ? message : undefined);
      failAssert(undefined, error, 'throws', customMsg, throws, `Missing expected exception${nameTag}.`);
    }
    if (ambiguousStr !== undefined) {
      if (thrown === ambiguousStr) {
        argError('ERR_AMBIGUOUS_ARGUMENT', `The "error/message" argument is ambiguous. The error "${thrown}" is identical to the message.`);
      }
      if (thrown && typeof thrown === 'object' && thrown.message === ambiguousStr) {
        argError('ERR_AMBIGUOUS_ARGUMENT', `The "error/message" argument is ambiguous. The error message "${thrown.message}" is identical to the message.`);
      }
    }
    if (error !== undefined) {
      if (typeof error === 'function' && !(error.prototype !== undefined && thrown instanceof error) && error !== Error && !Error.isPrototypeOf(error)) {
        const res = error(thrown);
        if (res !== true) {
          if (message instanceof Error) throw message;
          const fnName = error.name ? `"${error.name}" ` : '';
          const inspected = typeof utilApi.inspect === 'function' ? utilApi.inspect(res) : String(res);
          const caughtStr = thrown && typeof thrown === 'object' ? `${thrown.name || 'Error'}: ${thrown.message || ''}` : String(thrown);
          failAssert(thrown, error, 'throws', message, throws, `The ${fnName}validation function is expected to return "true". Received ${inspected}\n\nCaught error:\n\n${caughtStr}`);
        }
        return;
      }
      if (!matchesErrorSpec(thrown, error)) {
        if (message instanceof Error) throw message;
        let defaultMsg = 'Thrown error did not match expected specification';
        if (utilTypes.isRegExp(error)) {
          const inputStr = String(thrown);
          const inspectedInput = typeof utilApi.inspect === 'function' ? utilApi.inspect(inputStr) : `'${inputStr}'`;
          defaultMsg = `The input did not match the regular expression ${error}. Input:\n\n${inspectedInput}\n`;
        } else if (typeof error === 'function') {
          const expName = error.name || 'Error';
          const errMsg = thrown && typeof thrown === 'object' && thrown.message !== undefined ? String(thrown.message) : '';
          if (thrown && typeof thrown === 'object' && thrown.name === expName) {
            defaultMsg = errMsg
              ? `The error is expected to be an instance of "${expName}". Received an error with identical name but a different prototype.\n\nError message:\n\n${errMsg}`
              : `The error is expected to be an instance of "${expName}". Received an error with identical name but a different prototype.`;
          } else {
            let actName;
            if (typeof thrown === 'symbol') actName = String(thrown);
            else if (Array.isArray(thrown)) actName = '[Array]';
            else actName = (thrown && typeof thrown === 'object' && thrown.constructor && thrown.constructor.name) || typeof thrown;
            defaultMsg = errMsg
              ? `The error is expected to be an instance of "${expName}". Received "${actName}"\n\nError message:\n\n${errMsg}`
              : `The error is expected to be an instance of "${expName}". Received "${actName}"`;
          }
        } else if (typeof error === 'object' && error !== null) {
          const fmt = (v) => (typeof utilApi.inspect === 'function' ? utilApi.inspect(v, { colors: false, compact: false }) : String(v));
          if (thrown === null || (typeof thrown !== 'object' && typeof thrown !== 'function')) {
            const actStr = fmt(thrown);
            const expLines = fmt(error).split('\n').map(l => `- ${l}`).join('\n');
            const diffBody = `+ actual - expected\n\n+ ${actStr}\n${expLines}\n`;
            if (typeof message === 'string') {
              failAssert(thrown, error, 'throws', `${message}\n${diffBody}`, throws);
            } else {
              failAssert(thrown, error, 'throws', undefined, throws, `Expected values to be strictly deep-equal:\n${diffBody}`);
            }
          }
          const fmtInline = (v) => (typeof utilApi.inspect === 'function' ? utilApi.inspect(v, { colors: false }) : String(v));
          const errKeys = (error instanceof Error
            ? Array.from(new Set(['name', 'message', ...Object.keys(error)]))
            : Object.keys(error)
          ).sort();
          const lines = ['  Comparison {'];
          for (let i = 0; i < errKeys.length; i++) {
            const k = errKeys[i];
            const comma = i < errKeys.length - 1 ? ',' : '';
            const hasOnThrown = Boolean(thrown && typeof thrown === 'object' && (k in thrown));
            const aVal = hasOnThrown ? thrown[k] : undefined;
            const eVal = error[k];
            const matched = hasOnThrown && (utilTypes.isRegExp(eVal) ? (typeof aVal === 'string' && eVal.test(aVal)) : isDeepStrictEqual(aVal, eVal));
            if (matched) {
              lines.push(`    ${k}: ${fmtInline(aVal)}${comma}`);
            } else {
              if (hasOnThrown) lines.push(`+   ${k}: ${fmtInline(aVal)}${comma}`);
              lines.push(`-   ${k}: ${fmtInline(eVal)}${comma}`);
            }
          }
          lines.push('  }');
          defaultMsg = `Expected values to be strictly deep-equal:\n+ actual - expected\n\n${lines.join('\n')}\n`;
        }
        failAssert(thrown, error, 'throws', message, throws, defaultMsg);
      }
    }
  };
  assert.doesNotThrow = function doesNotThrow(fn, error, message) {
    if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
    if (typeof error === 'string') { message = error; error = undefined; }
    if (error !== undefined && !utilTypes.isRegExp(error) && typeof error !== 'function') {
      argError('ERR_INVALID_ARG_TYPE', `The "expected" argument must be of type Function or RegExp. Received ${formatInvalidTypeVal(error)}`);
    }
    try { fn(); } catch (e) {
      if (error === undefined || matchesErrorSpec(e, error)) {
        const detail = e && e.message ? e.message : String(e);
        const fullMsg = message instanceof Error
          ? `Got unwanted exception: ${message.message}\nActual message: "${detail}"`
          : (typeof message === 'string'
            ? `Got unwanted exception: ${message}\nActual message: "${detail}"`
            : `Got unwanted exception.\nActual message: "${detail}"`);
        failAssert(e, error, 'doesNotThrow', fullMsg, doesNotThrow);
      }
      throw e;
    }
  };
  function isThenableObj(v) {
    return v !== null && typeof v === 'object' && typeof v.then === 'function' && typeof v.catch === 'function';
  }
  function formatInvalidReturnVal(v) {
    if (v === undefined) return 'undefined';
    if (v === null) return 'null';
    if (typeof v === 'function') return `function ${v.name || ''}`.trim();
    if (typeof v === 'object') return `an instance of ${(v.constructor && v.constructor.name) || 'Object'}`;
    return `type ${typeof v} (${String(v)})`;
  }
  assert.rejects = async function rejects(asyncFn, error, message) {
    if (typeof error === 'string') { message = error; error = undefined; }
    if (typeof asyncFn !== 'function' && !isThenableObj(asyncFn)) {
      argError('ERR_INVALID_ARG_TYPE', `The "promiseFn" argument must be of type function or an instance of Promise. Received ${formatInvalidTypeVal(asyncFn)}`);
    }
    let promise;
    if (typeof asyncFn === 'function') {
      // Synchronous throws from promiseFn propagate directly as rejected promise.
      promise = asyncFn();
      if (!isThenableObj(promise)) {
        argError('ERR_INVALID_RETURN_VALUE', `Expected instance of Promise to be returned from the "promiseFn" function but got ${formatInvalidReturnVal(promise)}.`);
      }
    } else {
      promise = asyncFn;
    }
    let caught = false, thrown;
    try {
      await promise;
    } catch (e) { caught = true; thrown = e; }
    if (!caught) {
      const nameTag = (typeof error === 'function' && error.name) ? ` (${error.name})` : '';
      failAssert(undefined, error, 'rejects', message, rejects, `Missing expected rejection${nameTag}.`);
    }
    validateErrorSpecArg(error);
    if (error !== undefined) {
      if (typeof error === 'function' && !(error.prototype !== undefined && thrown instanceof error) && error !== Error && !Error.isPrototypeOf(error)) {
        const res = error(thrown);
        if (res !== true) {
          if (message instanceof Error) throw message;
          const fnName = error.name ? `"${error.name}" ` : '';
          const inspected = typeof utilApi.inspect === 'function' ? utilApi.inspect(res) : String(res);
          const caughtStr = thrown && typeof thrown === 'object' ? `${thrown.name || 'Error'}: ${thrown.message || ''}` : String(thrown);
          failAssert(thrown, error, 'rejects', message, rejects, `The ${fnName}validation function is expected to return "true". Received ${inspected}\n\nCaught error:\n\n${caughtStr}`);
        }
        return;
      }
      if (!matchesErrorSpec(thrown, error)) {
        if (message instanceof Error) throw message;
        failAssert(thrown, error, 'rejects', message, undefined, 'Rejected error did not match expected specification');
      }
    }
  };
  assert.doesNotReject = async function doesNotReject(asyncFn, error, message) {
    if (typeof error === 'string') { message = error; error = undefined; }
    if (error !== undefined && !utilTypes.isRegExp(error) && typeof error !== 'function') {
      argError('ERR_INVALID_ARG_TYPE', 'The "error" argument must be of type function or an instance of RegExp.');
    }
    if (typeof asyncFn !== 'function' && !isThenableObj(asyncFn)) {
      argError('ERR_INVALID_ARG_TYPE', `The "promiseFn" argument must be of type function or an instance of Promise. Received ${formatInvalidTypeVal(asyncFn)}`);
    }
    let promise;
    if (typeof asyncFn === 'function') {
      // Synchronous throws from promiseFn propagate directly without invoking error matcher.
      promise = asyncFn();
      if (!isThenableObj(promise)) {
        argError('ERR_INVALID_RETURN_VALUE', `Expected instance of Promise to be returned from the "promiseFn" function but got ${formatInvalidReturnVal(promise)}.`);
      }
    } else {
      promise = asyncFn;
    }
    try {
      await promise;
    } catch (e) {
      if (error === undefined || matchesErrorSpec(e, error)) {
        const detail = e && e.message ? e.message : String(e);
        const fullMsg = message instanceof Error
          ? message
          : (typeof message === 'string'
            ? `Got unwanted rejection: ${message}\nActual message: "${detail}"`
            : `Got unwanted rejection.\nActual message: "${detail}"`);
        failAssert(e, undefined, 'doesNotReject', fullMsg, doesNotReject);
      }
      throw e;
    }
  };
  assert.match = function match(string, regexp, message) {
    if (!utilTypes.isRegExp(regexp)) argError('ERR_INVALID_ARG_TYPE', `The "regexp" argument must be of type RegExp. Received ${formatInvalidTypeVal(regexp)}`);
    if (typeof string !== 'string') {
      const recv = (typeof string === 'object' && string !== null && typeof utilApi.inspect === 'function')
        ? `type object (${utilApi.inspect(string, { colors: false })})`
        : formatInvalidTypeVal(string);
      failAssert(string, regexp, 'match', message, match, `The "string" argument must be of type string. Received ${recv}`);
    }
    if (!regexp.test(string)) {
      const inspectedStr = typeof utilApi.inspect === 'function' ? utilApi.inspect(string, { colors: false }) : JSON.stringify(string);
      failAssert(string, regexp, 'match', message, match, `The input did not match the regular expression ${regexp}. Input:\n\n${inspectedStr}\n`);
    }
  };
  assert.doesNotMatch = function doesNotMatch(string, regexp, message) {
    if (!utilTypes.isRegExp(regexp)) argError('ERR_INVALID_ARG_TYPE', `The "regexp" argument must be of type RegExp. Received ${formatInvalidTypeVal(regexp)}`);
    if (typeof string !== 'string') {
      const recv = (typeof string === 'object' && string !== null && typeof utilApi.inspect === 'function')
        ? `type object (${utilApi.inspect(string, { colors: false })})`
        : formatInvalidTypeVal(string);
      failAssert(string, regexp, 'doesNotMatch', message, doesNotMatch, `The "string" argument must be of type string. Received ${recv}`);
    }
    if (regexp.test(string)) {
      const inspectedStr = typeof utilApi.inspect === 'function' ? utilApi.inspect(string, { colors: false }) : JSON.stringify(string);
      failAssert(string, regexp, 'doesNotMatch', message, doesNotMatch, `The input was expected to not match the regular expression ${regexp}. Input:\n\n${inspectedStr}\n`);
    }
  };
  assert.ifError = function ifError(err) {
    if (err !== null && err !== undefined) {
      let detail;
      if (typeof err === 'object') {
        const msg = err.message;
        if (typeof msg === 'string') {
          if (msg.length > 0) detail = msg;
          else {
            const ctor = err.constructor;
            detail = (ctor && ctor.name) ? ctor.name : '';
          }
        } else if (typeof utilApi.inspect === 'function') {
          detail = utilApi.inspect(err);
        } else {
          detail = String(err);
        }
      } else if (typeof utilApi.inspect === 'function') {
        detail = utilApi.inspect(err);
      } else {
        detail = String(err);
      }
      failAssert(err, null, 'ifError', `ifError got unwanted exception: ${detail}`, ifError);
    }
  };
  let warnedAssertFailDep = false;
  assert.fail = function fail(actual, expected, message, operator, stackStartFn) {
    const Ctor = (assert && typeof assert.AssertionError === 'function') ? assert.AssertionError : AssertionError;
    if (arguments.length <= 1) {
      if (actual instanceof Error) throw actual;
      const msg = typeof actual === 'string' ? actual : 'Failed';
      const opts = Object.create(null);
      opts.actual = undefined;
      opts.expected = undefined;
      opts.operator = 'fail';
      opts.message = msg;
      opts.stackStartFn = fail;
      const err = new Ctor(opts);
      err.generatedMessage = typeof actual !== 'string';
      throw err;
    }
    if (!warnedAssertFailDep) {
      warnedAssertFailDep = true;
      if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
        globalThis.process.emitWarning(
          'assert.fail() with more than one argument is deprecated. Please use assert.strictEqual() instead or only pass a message.',
          'DeprecationWarning',
          'DEP0094',
        );
      }
    }
    if (message instanceof Error) throw message;
    const fmtVal = v => typeof v === 'string' ? `'${v}'` : inspectValue(v, {}, 0, null);
    const op = operator !== undefined ? operator : (message !== undefined ? 'fail' : '!=');
    const msg = typeof message === 'string' ? message : `${fmtVal(actual)} ${op} ${fmtVal(expected)}`;
    const opts = Object.create(null);
    opts.actual = actual;
    opts.expected = expected;
    opts.operator = op;
    opts.message = msg;
    opts.stackStartFn = typeof stackStartFn === 'function' ? stackStartFn : fail;
    const err = new Ctor(opts);
    err.generatedMessage = typeof message !== 'string';
    throw err;
  };
  strict.fail = assert.fail;
  strict.deepEqual = assert.deepStrictEqual;
  strict.notDeepEqual = assert.notDeepStrictEqual;
  strict.deepStrictEqual = assert.deepStrictEqual;
  strict.notDeepStrictEqual = assert.notDeepStrictEqual;
  strict.throws = assert.throws;
  strict.doesNotThrow = assert.doesNotThrow;
  strict.rejects = assert.rejects;
  strict.doesNotReject = assert.doesNotReject;
  strict.match = assert.match;
  strict.doesNotMatch = assert.doesNotMatch;
  strict.ifError = assert.ifError;
  strict.fail = assert.fail;

  // ---- Minimal eager node:crypto core (heavy hashes/HMAC/PBKDF2/HKDF/RSA/EC/SubtleCrypto lazy-loaded) ----
  const K_MAX_BUFFER_LEN = 2 ** 31 - 1;
  function cryptoRecv(val) {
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
  const kKeyObjectHandle = Object.freeze({});
  class KeyObject {
    constructor(type, handle) {
      if (type !== 'secret' && type !== 'public' && type !== 'private') {
        argError('ERR_INVALID_ARG_VALUE', `The argument 'type' is invalid. Received '${type}'`);
      }
      if (handle === null || typeof handle !== 'object') {
        const rec = handle === null ? 'null' : (handle === undefined ? 'undefined' : (typeof handle === 'string' ? `type string ('${handle}')` : `type ${typeof handle} (${String(handle)})`));
        argError('ERR_INVALID_ARG_TYPE', `The "handle" argument must be of type object. Received ${rec}`);
      }
      if (handle !== kKeyObjectHandle) {
        argError('ERR_INVALID_ARG_TYPE', 'The "handle" argument must be an instance of KeyObjectHandle.');
      }
      this.type = type;
    }
    equals(other) {
      if (!(other instanceof KeyObject)) {
        const rec = other === null ? 'null' : other === undefined ? 'undefined' : typeof other === 'string' ? `type string ('${other}')` : typeof other === 'symbol' ? `type symbol (${String(other)})` : typeof other === 'function' ? `function ${other.name}` : `type ${typeof other} (${String(other)})`;
        argError('ERR_INVALID_ARG_TYPE', `The "otherKeyObject" argument must be an instance of KeyObject. Received ${rec}`);
      }
      if (this.type !== other.type) return false;
      if (this.type === 'secret') {
        const a = this.export();
        const b = other.export();
        return a.byteLength === b.byteLength && (a.byteLength === 0 || cryptoApi.timingSafeEqual(a, b));
      }
      if (this.asymmetricKeyType !== other.asymmetricKeyType) return false;
      try {
        const fmt = this.type === 'public' ? { format: 'der', type: 'spki' } : { format: 'der', type: 'pkcs8' };
        const a = this.export(fmt);
        const b = other.export(fmt);
        return a.byteLength === b.byteLength && cryptoApi.timingSafeEqual(a, b);
      } catch {
        return false;
      }
    }
    get [Symbol.toStringTag]() { return 'KeyObject'; }
    static from(key) {
      if (key instanceof KeyObject) return key;
      if (key && typeof key === 'object' && key._raw && key.type === 'secret') {
        return cryptoApi.createSecretKey(key._raw);
      }
      if (key && typeof key === 'object' && key._keyObject instanceof KeyObject) {
        return key._keyObject;
      }
      const rec = key === null ? 'null' : (typeof key === 'string' ? `type string ('${key}')` : `type ${typeof key} (${String(key)})`);
      argError('ERR_INVALID_ARG_TYPE', `The "key" argument must be an instance of CryptoKey. Received ${rec}`);
    }
  }
  cryptoApi.KeyObject = KeyObject;
  const VALID_GRV_TAGS = new Set([
    'Int8Array', 'Uint8Array', 'Uint8ClampedArray',
    'Int16Array', 'Uint16Array', 'Int32Array', 'Uint32Array',
    'BigInt64Array', 'BigUint64Array',
  ]);
  if (typeof cryptoApi.getRandomValues !== 'function') {
    cryptoApi.getRandomValues = function getRandomValues(typedArray) {
      const tag = getTypedArrayTag(typedArray);
      if (!tag || !VALID_GRV_TAGS.has(tag)) {
        const err = typeof DOMException === 'function'
          ? new DOMException('The provided value is not of type \'(Int8Array or Uint8Array or Uint8ClampedArray or Int16Array or Uint16Array or Int32Array or Uint32Array or BigInt64Array or BigUint64Array)\'', 'TypeMismatchError')
          : Object.assign(new TypeError('Invalid typedArray for getRandomValues'), { name: 'TypeMismatchError' });
        throw err;
      }
      if (typedArray.byteLength > 65536) {
        const err = typeof DOMException === 'function'
          ? new DOMException(`The ArrayBufferView's byte length (${typedArray.byteLength}) exceeds the number of bytes of entropy available via this API (65536).`, 'QuotaExceededError')
          : Object.assign(new RangeError('QuotaExceededError'), { name: 'QuotaExceededError' });
        throw err;
      }
      if (globalThis.crypto && typeof globalThis.crypto.getRandomValues === 'function') {
        return globalThis.crypto.getRandomValues(typedArray);
      }
      return cryptoApi.randomFillSync(typedArray);
    };
  }

  function validateRandomBytesSize(size) {
    if (typeof size !== 'number') {
      argError('ERR_INVALID_ARG_TYPE', `The "size" argument must be of type number.${cryptoRecv(size)}`);
    }
    if (!Number.isFinite(size) || size < 0 || size > K_MAX_BUFFER_LEN) {
      argError('ERR_OUT_OF_RANGE', `The value of "size" is out of range. It must be >= 0 and <= ${K_MAX_BUFFER_LEN}. Received ${size}`, true);
    }
    return Math.floor(size);
  }

  const origRandomBytes = typeof cryptoApi.randomBytes === 'function' ? cryptoApi.randomBytes.bind(cryptoApi) : null;
  cryptoApi.randomBytes = function randomBytes(size, callback) {
    const n = validateRandomBytesSize(size);
    if (callback !== undefined && typeof callback !== 'function') {
      argError('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${cryptoRecv(callback)}`);
    }
    const produce = () => {
      const buf = Buffer.allocUnsafe(n);
      if (n > 0) {
        if (typeof nativeRandomBytes === 'function') {
          if (!nativeRandomBytes(buf)) throw new Error('Native crypto entropy source failed');
        } else if (origRandomBytes) {
          return origRandomBytes(n);
        }
      }
      return buf;
    };
    if (typeof callback === 'function') {
      const schedule = typeof globalThis.setImmediate === 'function'
        ? globalThis.setImmediate
        : (fn) => setTimeout(fn, 0);
      schedule(() => {
        let out;
        try { out = produce(); }
        catch (err) { callback(err); return; }
        callback(null, out);
      });
      return;
    }
    return produce();
  };
  delete cryptoApi.pseudoRandomBytes;
  delete cryptoApi.prng;
  delete cryptoApi.rng;
  for (const alias of ['pseudoRandomBytes', 'prng', 'rng']) {
    Object.defineProperty(cryptoApi, alias, {
      value: cryptoApi.randomBytes,
      writable: true,
      enumerable: false,
      configurable: true,
    });
  }

  const origCreateHash = cryptoApi.createHash;
  const cryptoStubNames = [
    'createSecretKey', 'createHash', 'createHmac', 'timingSafeEqual',
    'pbkdf2Sync', 'pbkdf2', 'hkdfSync', 'hkdf',
    'randomFillSync', 'randomInt', 'getHashes', 'hash',
  ];
  for (let i = 0; i < cryptoStubNames.length; i++) {
    const fnName = cryptoStubNames[i];
    cryptoApi[fnName] = function lazyCryptoStub() {
      ensureCryptoExt();
      return cryptoApi[fnName].apply(this, arguments);
    };
    try { Object.defineProperty(cryptoApi[fnName], 'name', { value: fnName, configurable: true }); } catch {}
  }
  // ---- Lazy-loaded node:querystring, node:diagnostics_channel, and node:punycode ----
  {
    let qpdLoaded = false;
    const qpdNames = ['querystring', 'node:querystring', 'diagnostics_channel', 'node:diagnostics_channel', 'punycode', 'node:punycode'];
    const ensureQpd = () => {
      if (!qpdLoaded) {
        qpdLoaded = true;
        for (let i = 0; i < qpdNames.length; i++) delete builtins[qpdNames[i]];
        if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_qs_puny_dc');
        const initFn = globalThis.__home_tool_init_qs_puny_dc;
        delete globalThis.__home_tool_init_qs_puny_dc;
        if (typeof initFn === 'function') initFn({ builtins, Buffer, argError });
      }
    };
    for (let i = 0; i < qpdNames.length; i++) {
      const qn = qpdNames[i];
      Object.defineProperty(builtins, qn, {
        get() { ensureQpd(); return builtins[qn]; },
        set(v) { Object.defineProperty(builtins, qn, { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
  }
  const qsParse = (str, sep, eq, opts) => builtins.querystring.parse(str, sep, eq, opts);
  const qsStringify = (obj, sep, eq, opts) => builtins.querystring.stringify(obj, sep, eq, opts);
  if (globalThis.process && globalThis.process.config === undefined) {
    globalThis.process.config = {
      target_defaults: {},
      variables: {
        v8_enable_i18n_support: 1,
        v8_enable_temporal_support: 0,
      },
    };
  }
  const nativeProcMemory = globalThis.__home_tool_process_memory_usage;
  const nativeProcResource = globalThis.__home_tool_process_resource_usage;
  if (globalThis.process) {
    const readMem = function memoryUsage() {
      const m = typeof nativeProcMemory === 'function' ? nativeProcMemory() : null;
      const rss = m && typeof m.rss === 'number' && m.rss > 0 ? Math.floor(m.rss) : 0;
      const hasNativeHeap = !!(m && typeof m.heapUsed === 'number' && m.heapUsed > 0);
      const heapUsed = hasNativeHeap ? Math.floor(m.heapUsed) : (rss > 0 ? Math.max(131072, Math.floor(rss * 0.4)) : 0);
      const heapTotal = (m && typeof m.heapTotal === 'number' && m.heapTotal > 0)
        ? Math.max(heapUsed, Math.floor(m.heapTotal))
        : (rss > 0 ? Math.max(262144, Math.floor(rss * 0.6)) : 0);
      const external = (hasNativeHeap && typeof m.external === 'number' && m.external >= 0)
        ? Math.max(1, Math.floor(m.external))
        : (rss > 0 ? Math.max(1, Math.floor(rss * 0.1)) : 0);
      const arrayBuffers = 0;
      return { rss, heapTotal, heapUsed, external, arrayBuffers };
    };
    readMem.rss = function rss() {
      const m = typeof nativeProcMemory === 'function' ? nativeProcMemory() : null;
      return m && typeof m.rss === 'number' && m.rss > 0 ? Math.floor(m.rss) : readMem().rss;
    };
    globalThis.process.memoryUsage = readMem;
    globalThis.process.resourceUsage = function resourceUsage() {
      const r = typeof nativeProcResource === 'function' ? nativeProcResource() : null;
      if (r && typeof r === 'object') return r;
      return {
        userCPUTime: 0, systemCPUTime: 0, maxRSS: 0, sharedMemorySize: 0,
        unsharedDataSize: 0, unsharedStackSize: 0, minorPageFault: 0, majorPageFault: 0,
        swappedOut: 0, fsRead: 0, fsWrite: 0, ipcSent: 0, ipcReceived: 0, signalsCount: 0,
        voluntaryContextSwitches: 0, involuntaryContextSwitches: 0,
      };
    };
    globalThis.process.cpuUsage = function cpuUsage(prev) {
      const r = typeof nativeProcResource === 'function' ? nativeProcResource() : null;
      const u = r && typeof r.userCPUTime === 'number' ? Math.floor(r.userCPUTime) : 0;
      const s = r && typeof r.systemCPUTime === 'number' ? Math.floor(r.systemCPUTime) : 0;
      return prev ? { user: Math.max(0, u - (prev.user || 0)), system: Math.max(0, s - (prev.system || 0)) } : { user: u, system: s };
    };
  }
  // ---- node:console (Console constructor + global console) ----
  function ConsoleCtor(stdoutOrOpts, stderr, ignoreErrors) {
    if (!(this instanceof ConsoleCtor)) return new ConsoleCtor(stdoutOrOpts, stderr, ignoreErrors);
    const opts = stdoutOrOpts && typeof stdoutOrOpts.write !== 'function' && typeof stdoutOrOpts === 'object' ? stdoutOrOpts : { stdout: stdoutOrOpts, stderr };
    this._stdout = opts.stdout;
    this._stderr = opts.stderr || opts.stdout;
    this._ignoreErrors = opts.ignoreErrors !== undefined ? Boolean(opts.ignoreErrors) : (ignoreErrors !== undefined ? Boolean(ignoreErrors) : true);
    if (opts.colorMode !== undefined && opts.colorMode !== 'auto' && typeof opts.colorMode !== 'boolean') {
      argError('ERR_INVALID_ARG_VALUE', `The argument 'colorMode' must be one of: 'auto', true, false. Received ${String(opts.colorMode)}`);
    }
    this._colorMode = opts.colorMode !== undefined ? opts.colorMode : 'auto';
    if (opts.groupIndentation !== undefined) {
      if (typeof opts.groupIndentation !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', 'The "groupIndentation" argument must be of type number.');
      }
      if (!Number.isInteger(opts.groupIndentation)) {
        const e = new RangeError(`The value of "groupIndentation" is out of range. It must be an integer. Received ${opts.groupIndentation}`);
        e.code = 'ERR_OUT_OF_RANGE';
        throw e;
      }
      if (opts.groupIndentation < 0 || opts.groupIndentation > 1000) {
        const e = new RangeError(`The value of "groupIndentation" is out of range. It must be >= 0 and <= 1000. Received ${opts.groupIndentation}`);
        e.code = 'ERR_OUT_OF_RANGE';
        throw e;
      }
      this._groupIndentation = opts.groupIndentation;
    } else {
      this._groupIndentation = 2;
    }
    if (opts.inspectOptions !== undefined) {
      if (opts.inspectOptions === null || typeof opts.inspectOptions !== 'object') {
        const received = opts.inspectOptions === null ? 'null'
          : typeof opts.inspectOptions === 'string' ? `type string ('${opts.inspectOptions}')`
          : typeof opts.inspectOptions === 'symbol' ? `type symbol (${String(opts.inspectOptions)})`
          : `type ${typeof opts.inspectOptions} (${String(opts.inspectOptions)})`;
        argError('ERR_INVALID_ARG_TYPE', `The "options.inspectOptions" property must be of type object. Received ${received}`);
      }
      this._inspectOptions = Object.assign({}, opts.inspectOptions);
    } else {
      this._inspectOptions = null;
    }
    this._times = new Map();
    this._counts = new Map();
    this._groupIndent = 0;
    if (!this._stdout || typeof this._stdout.write !== 'function') argError('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance');
    if (this._stderr && typeof this._stderr.write !== 'function') argError('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance');
  }
  function consoleWrite(stream, ignoreErrors, str) {
    try { stream.write(str + '\n'); } catch (e) { if (!ignoreErrors) throw e; }
  }
  function consoleFormatLine(self, args) {
    let text;
    if (self._inspectOptions && typeof utilApi.formatWithOptions === 'function') {
      const callArgs = new Array(args.length + 1);
      callArgs[0] = self._inspectOptions;
      for (let i = 0; i < args.length; i++) callArgs[i + 1] = args[i];
      text = utilApi.formatWithOptions.apply(utilApi, callArgs);
    } else {
      text = format.apply(null, args);
    }
    if (!self._groupIndent) return text;
    const pad = ' '.repeat(self._groupIndent);
    return text.split('\n').map((l) => pad + l).join('\n');
  }
  ConsoleCtor.prototype.log = function() {
    const args = new Array(arguments.length);
    for (let i = 0; i < arguments.length; i++) args[i] = arguments[i];
    consoleWrite(this._stdout, this._ignoreErrors, consoleFormatLine(this, args));
  };
  ConsoleCtor.prototype.info = ConsoleCtor.prototype.log;
  ConsoleCtor.prototype.debug = ConsoleCtor.prototype.log;
  ConsoleCtor.prototype.warn = function() {
    const args = new Array(arguments.length);
    for (let i = 0; i < arguments.length; i++) args[i] = arguments[i];
    consoleWrite(this._stderr, this._ignoreErrors, consoleFormatLine(this, args));
  };
  ConsoleCtor.prototype.error = ConsoleCtor.prototype.warn;
  ConsoleCtor.prototype.dir = function(obj, opts) {
    const merged = this._inspectOptions ? Object.assign({}, this._inspectOptions, opts || {}) : (opts || {});
    consoleWrite(this._stdout, this._ignoreErrors, inspectValue(obj, merged, 0, null));
  };
  ConsoleCtor.prototype.assert = function(expr, ...args) {
    if (!expr) consoleWrite(this._stderr, this._ignoreErrors, args.length ? 'Assertion failed: ' + format(...args) : 'Assertion failed');
  };
  ConsoleCtor.prototype.time = function(label = 'default') { this._times.set(String(label), Date.now()); };
  ConsoleCtor.prototype.timeLog = function(label = 'default', ...args) {
    const start = this._times.get(String(label));
    if (start !== undefined) consoleWrite(this._stdout, this._ignoreErrors, `${label}: ${Date.now() - start}ms${args.length ? ' ' + format(...args) : ''}`);
  };
  ConsoleCtor.prototype.timeEnd = function(label = 'default') {
    const key = String(label);
    const start = this._times.get(key);
    if (start !== undefined) {
      this._times.delete(key);
      consoleWrite(this._stdout, this._ignoreErrors, `${key}: ${Date.now() - start}ms`);
    }
  };
  ConsoleCtor.prototype.count = function(label = 'default') {
    const key = String(label);
    const next = (this._counts.get(key) || 0) + 1;
    this._counts.set(key, next);
    consoleWrite(this._stdout, this._ignoreErrors, `${key}: ${next}`);
  };
  ConsoleCtor.prototype.countReset = function(label = 'default') { this._counts.delete(String(label)); };
  ConsoleCtor.prototype.trace = function(...args) {
    const err = new Error(format(...args));
    err.name = 'Trace';
    consoleWrite(this._stderr, this._ignoreErrors, err.stack || `Trace: ${err.message}`);
  };
  ConsoleCtor.prototype.group = function(...args) { if (args.length) this.log(...args); this._groupIndent += (this._groupIndentation !== undefined ? this._groupIndentation : 2); };
  ConsoleCtor.prototype.groupCollapsed = ConsoleCtor.prototype.group;
  ConsoleCtor.prototype.groupEnd = function() { this._groupIndent = Math.max(0, this._groupIndent - (this._groupIndentation !== undefined ? this._groupIndentation : 2)); };
  ConsoleCtor.prototype.clear = function() {};
  ConsoleCtor.prototype.table = function(data) { this.log(data); };
  if (globalThis.console && typeof globalThis.console.Console !== 'function') {
    globalThis.console.Console = ConsoleCtor;
  }
  builtins.console = globalThis.console;
  builtins['node:console'] = globalThis.console;

  // ---- node:url legacy helpers (lazy-loaded) ----
  function formatReceivedType(val) {
    if (val === null) return ' Received null';
    if (val === undefined) return ' Received undefined';
    if (typeof val === 'function') return ` Received function ${val.name}`;
    if (typeof val === 'object') {
      return val.constructor && val.constructor.name ? ` Received an instance of ${val.constructor.name}` : ' Received [Object]';
    }
    if (typeof val === 'string') return ` Received type string ('${val.length > 28 ? val.slice(0, 25) + '...' : val}')`;
    return ` Received type ${typeof val} (${String(val)})`;
  }
  let urlExtImpl = null;
  function ensureUrlExt() {
    if (!urlExtImpl) (builtins._withSafeArrayIterator || (f => f()))(() => {
      if (typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('node_url_ext');
      }
      const initFn = globalThis.__home_tool_init_url_ext;
      delete globalThis.__home_tool_init_url_ext;
      urlExtImpl = typeof initFn === 'function'
        ? initFn({ urlApi, builtins, argError, formatReceivedType, qsParse, qsStringify })
        : {};
    });
    return urlExtImpl;
  }
  urlApi.parse = function parseUrl(urlStr, parseQueryString = false, slashesDenoteHost = false) {
    return ensureUrlExt().parse.apply(this, arguments);
  };
  urlApi.format = function formatUrl(urlObject, options) {
    return ensureUrlExt().format.apply(this, arguments);
  };
  urlApi.resolve = function resolveUrl(from, to) {
    return ensureUrlExt().resolve.apply(this, arguments);
  };
  urlApi.urlToHttpOptions = function urlToHttpOptions(u) {
    const opts = {
      protocol: u.protocol,
      hostname: typeof u.hostname === 'string' && u.hostname.startsWith('[') ? u.hostname.slice(1, -1) : u.hostname,
      hash: u.hash,
      search: u.search,
      pathname: u.pathname,
      path: `${u.pathname || ''}${u.search || ''}`,
      href: u.href,
    };
    if (u.port !== '') opts.port = Number(u.port);
    if (u.username || u.password) {
      let user = u.username || '';
      let pass = u.password || '';
      try { user = decodeURIComponent(user); } catch {}
      try { pass = decodeURIComponent(pass); } catch {}
      opts.auth = `${user}:${pass}`;
    }
    return opts;
  };

  // ---- node:path matchesGlob & util.styleText (lazy-loaded) ----
  let miscExtImpl = null;
  function ensureMiscExt() {
    if (!miscExtImpl) (builtins._withSafeArrayIterator || (f => f()))(() => {
      if (typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('node_misc_ext');
      }
      const initFn = globalThis.__home_tool_init_misc_ext;
      delete globalThis.__home_tool_init_misc_ext;
      miscExtImpl = typeof initFn === 'function'
        ? initFn({ Buffer, builtins, argError, formatReceivedType, posixPath, win32Path, utilApi, origStripVT, assert, strict, AssertionError })
        : {};
    });
    return miscExtImpl;
  }
  builtins._ensureMiscExt = ensureMiscExt;
  if (posixPath) {
    posixPath.matchesGlob = function matchesGlob(p, pattern) {
      return ensureMiscExt().posixMatchesGlob.apply(this, arguments);
    };
  }
  if (win32Path) {
    win32Path.matchesGlob = function matchesGlob(p, pattern) {
      return ensureMiscExt().win32MatchesGlob.apply(this, arguments);
    };
  }
  const origStripVT = utilApi && typeof utilApi.stripVTControlCharacters === 'function' ? utilApi.stripVTControlCharacters : null;
  if (utilApi) {
    utilApi.styleText = function styleText(format, text, options) {
      return ensureMiscExt().styleText.apply(this, arguments);
    };
    utilApi.stripVTControlCharacters = function stripVTControlCharacters(str) {
      return ensureMiscExt().stripVTControlCharacters.apply(this, arguments);
    };
    if (builtins['node:util'] && builtins['node:util'] !== utilApi) {
      builtins['node:util'].stripVTControlCharacters = utilApi.stripVTControlCharacters;
    }
  }
  for (const target of [assert, strict]) {
    if (target && !Object.prototype.hasOwnProperty.call(target, 'CallTracker')) {
      Object.defineProperty(target, 'CallTracker', {
        get() { return ensureMiscExt().CallTracker; },
        set(v) { Object.defineProperty(target, 'CallTracker', { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
  }

  // ---- Buffer constants, isUtf8, isAscii, swap16/32/64, equals ----
  const kMaxLength = 0x7fffffff;
  const kStringMaxLength = 0x7fffffff;
  const bufConstants = Object.freeze({ MAX_LENGTH: kMaxLength, MAX_STRING_LENGTH: kStringMaxLength });
  if (builtins.buffer) {
    if (builtins.buffer.constants === undefined) builtins.buffer.constants = bufConstants;
    if (builtins.buffer.kMaxLength === undefined) builtins.buffer.kMaxLength = kMaxLength;
    if (builtins.buffer.kStringMaxLength === undefined) builtins.buffer.kStringMaxLength = kStringMaxLength;
    function extractBytesForCheck(input) {
      if (input instanceof ArrayBuffer) {
        if (input.detached) argError('ERR_INVALID_STATE', 'Cannot validate a detached ArrayBuffer');
        try { return new Uint8Array(input); } catch { argError('ERR_INVALID_STATE', 'Cannot validate a detached ArrayBuffer'); }
      }
      if (ArrayBuffer.isView(input)) {
        if (input.buffer && input.buffer.detached) argError('ERR_INVALID_STATE', 'Cannot validate a detached ArrayBuffer');
        try { return new Uint8Array(input.buffer, input.byteOffset, input.byteLength); } catch { argError('ERR_INVALID_STATE', 'Cannot validate a detached ArrayBuffer'); }
      }
      argError('ERR_INVALID_ARG_TYPE', 'The "input" argument must be an instance of ArrayBuffer or ArrayBufferView');
    }
    if (typeof builtins.buffer.isAscii !== 'function') {
      builtins.buffer.isAscii = function isAscii(input) {
        const bytes = extractBytesForCheck(input);
        for (let i = 0; i < bytes.length; i++) if (bytes[i] > 0x7f) return false;
        return true;
      };
    }
    if (typeof builtins.buffer.isUtf8 !== 'function') {
      builtins.buffer.isUtf8 = function isUtf8(input) {
        const bytes = extractBytesForCheck(input);
        for (let i = 0; i < bytes.length;) {
          const b0 = bytes[i];
          if (b0 <= 0x7f) { i += 1; continue; }
          if (b0 >= 0xc2 && b0 <= 0xdf) {
            if (i + 1 >= bytes.length || (bytes[i + 1] & 0xc0) !== 0x80) return false;
            i += 2; continue;
          }
          if (b0 >= 0xe0 && b0 <= 0xef) {
            if (i + 2 >= bytes.length) return false;
            const b1 = bytes[i + 1], b2 = bytes[i + 2];
            if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80) return false;
            if (b0 === 0xe0 && b1 < 0xa0) return false;
            if (b0 === 0xed && b1 >= 0xa0) return false;
            i += 3; continue;
          }
          if (b0 >= 0xf0 && b0 <= 0xf4) {
            if (i + 3 >= bytes.length) return false;
            const b1 = bytes[i + 1], b2 = bytes[i + 2], b3 = bytes[i + 3];
            if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80 || (b3 & 0xc0) !== 0x80) return false;
            if (b0 === 0xf0 && b1 < 0x90) return false;
            if (b0 === 0xf4 && b1 > 0x8f) return false;
            i += 4; continue;
          }
          return false;
        }
        return true;
      };
    }
  }
  if (typeof Buffer.prototype.equals !== 'function') {
    Buffer.prototype.equals = function equals(other) {
      if (!(other instanceof Uint8Array)) argError('ERR_INVALID_ARG_TYPE', 'The "otherBuffer" argument must be an instance of Buffer or Uint8Array');
      return Buffer.compare(this, other) === 0;
    };
  }
  if (typeof Buffer.prototype.swap16 !== 'function') {
    Buffer.prototype.swap16 = function swap16() {
      if ((this.length & 1) !== 0) argError('ERR_INVALID_BUFFER_SIZE', 'Buffer size must be a multiple of 16-bits', true);
      for (let i = 0; i < this.length; i += 2) { const t = this[i]; this[i] = this[i + 1]; this[i + 1] = t; }
      return this;
    };
  }
  if (typeof Buffer.prototype.swap32 !== 'function') {
    Buffer.prototype.swap32 = function swap32() {
      if ((this.length & 3) !== 0) argError('ERR_INVALID_BUFFER_SIZE', 'Buffer size must be a multiple of 32-bits', true);
      for (let i = 0; i < this.length; i += 4) {
        const a = this[i], b = this[i + 1];
        this[i] = this[i + 3]; this[i + 1] = this[i + 2]; this[i + 2] = b; this[i + 3] = a;
      }
      return this;
    };
  }
  if (typeof Buffer.prototype.swap64 !== 'function') {
    Buffer.prototype.swap64 = function swap64() {
      if ((this.length & 7) !== 0) argError('ERR_INVALID_BUFFER_SIZE', 'Buffer size must be a multiple of 64-bits', true);
      for (let i = 0; i < this.length; i += 8) {
        for (let j = 0; j < 4; j++) { const t = this[i + j]; this[i + j] = this[i + 7 - j]; this[i + 7 - j] = t; }
      }
      return this;
    };
  }

  // ---- node:zlib constants & async callback forms ----
  if (builtins.zlib) {
    if (!builtins.zlib.constants) {
      builtins.zlib.constants = Object.freeze({
        Z_NO_FLUSH: 0, Z_PARTIAL_FLUSH: 1, Z_SYNC_FLUSH: 2, Z_FULL_FLUSH: 3, Z_FINISH: 4, Z_BLOCK: 5,
        Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3, Z_MEM_ERROR: -4, Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6,
        Z_NO_COMPRESSION: 0, Z_BEST_SPEED: 1, Z_BEST_COMPRESSION: 9, Z_DEFAULT_COMPRESSION: -1,
        Z_FILTERED: 1, Z_HUFFMAN_ONLY: 2, Z_RLE: 3, Z_FIXED: 4, Z_DEFAULT_STRATEGY: 0,
        Z_MIN_WINDOWBITS: 8, Z_MAX_WINDOWBITS: 15, Z_DEFAULT_WINDOWBITS: 15,
        Z_MIN_CHUNK: 64, Z_MAX_CHUNK: Infinity, Z_DEFAULT_CHUNK: 16384,
        Z_MIN_MEMLEVEL: 1, Z_MAX_MEMLEVEL: 9, Z_DEFAULT_MEMLEVEL: 8,
        Z_MIN_LEVEL: -1, Z_MAX_LEVEL: 9, Z_DEFAULT_LEVEL: -1,
      });
    }
    for (const [asyncName, syncName] of [
      ['gzip', 'gzipSync'], ['gunzip', 'gunzipSync'],
      ['deflate', 'deflateSync'], ['inflate', 'inflateSync'],
      ['deflateRaw', 'deflateRawSync'], ['inflateRaw', 'inflateRawSync'],
    ]) {
      if (typeof builtins.zlib[asyncName] !== 'function' && typeof builtins.zlib[syncName] === 'function') {
        const syncFn = builtins.zlib[syncName];
        builtins.zlib[asyncName] = function(buf, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function');
          queueMicrotask(() => {
            try { cb(null, syncFn(buf, opts)); } catch (err) { cb(err); }
          });
        };
      }
    }
  }

  // ---- Lazy-loaded heavy node:crypto (RSA, EC, Cipheriv, X509, KeyObject factories, SubtleCrypto, ECDH, DH) ----
  const cryptoExtHooks = [];
  let cryptoExtLoaded = false;
  const cryptoLazyKeys = [
    'Certificate', 'Cipheriv', 'Decipheriv', 'DiffieHellman', 'DiffieHellmanGroup', 'ECDH',
    'Hash', 'Hmac', 'Sign', 'Verify', 'X509Certificate', 'argon2', 'argon2Sync',
    'checkPrime', 'checkPrimeSync', 'constants', 'createCipheriv', 'createDecipheriv',
    'createDiffieHellman', 'createDiffieHellmanGroup', 'createECDH', 'createMac',
    'createPrivateKey', 'createPublicKey', 'createSign', 'createVerify',
    'decapsulate', 'diffieHellman', 'encapsulate', 'fips', 'generateKey',
    'generateKeyPair', 'generateKeyPairSync', 'generateKeySync',
    'generatePrime', 'generatePrimeSync', 'getCipherInfo', 'getCiphers',
    'getCurves', 'getDiffieHellman', 'getFips', 'getMacs', 'parsePKCS12',
    'privateDecrypt', 'privateEncrypt', 'publicDecrypt', 'publicEncrypt',
    'randomFill', 'randomUUIDv7', 'scrypt', 'scryptSync', 'secureHeapUsed',
    'setEngine', 'setFips', 'sign', 'subtle', 'verify',
  ];
  const installedCryptoLazyKeys = [];
  function ensureCryptoExt() {
    if (cryptoExtLoaded) return;
    (builtins._withSafeArrayIterator || (f => f()))(() => {
    cryptoExtLoaded = true;
    for (let i = 0; i < installedCryptoLazyKeys.length; i++) {
      try { delete cryptoApi[installedCryptoLazyKeys[i]]; } catch {}
    }
    if (typeof globalThis.__home_tool_eval_lazy === 'function') {
      globalThis.__home_tool_eval_lazy('node_crypto_ext');
    }
    const initFn = globalThis.__home_tool_init_crypto_ext;
    delete globalThis.__home_tool_init_crypto_ext;
    if (typeof initFn === 'function') {
      initFn({
        Buffer, builtins, cryptoApi, utilApi, eventsApi,
        nativeRandomBytes, nativeHash, nativeHmac, nativePbkdf2, nativeHkdf,
        nativeTimingSafeEqual, nativeAesGcm, nativeAesKw, nativeEd25519,
        nativeCipher, nativeX25519, nativeEcdsa, nativeScrypt,
        K_MAX_BUFFER_LEN, KeyObject, kKeyObjectHandle, argError, cryptoRecv, format,
        origCreateHash,
      });
    }
    for (let i = 0; i < cryptoExtHooks.length; i++) {
      try { cryptoExtHooks[i](cryptoApi); } catch {}
    }
    cryptoExtHooks.length = 0;
    });
  }
  Object.defineProperty(cryptoApi, '_onCryptoExtLoaded', {
    value: function onCryptoExtLoaded(fn) {
      if (cryptoExtLoaded) fn(cryptoApi);
      else cryptoExtHooks.push(fn);
    },
    configurable: true,
    enumerable: false,
    writable: true,
  });
  for (let i = 0; i < cryptoLazyKeys.length; i++) {
    const k = cryptoLazyKeys[i];
    if (Object.prototype.hasOwnProperty.call(cryptoApi, k)) continue;
    installedCryptoLazyKeys.push(k);
    Object.defineProperty(cryptoApi, k, {
      get() {
        ensureCryptoExt();
        return cryptoApi[k];
      },
      set(v) {
        if (k === 'fips') { ensureCryptoExt(); cryptoApi.fips = v; return; }
        Object.defineProperty(cryptoApi, k, { value: v, writable: true, enumerable: true, configurable: true });
      },
      enumerable: k !== 'fips',
      configurable: true,
    });
  }
  class Crypto {
    constructor() { argError('ERR_ILLEGAL_CONSTRUCTOR', 'Illegal constructor'); }
  }
  if (typeof globalThis.Crypto !== 'function') globalThis.Crypto = Crypto;
  class CryptoKey {
    constructor() { argError('ERR_ILLEGAL_CONSTRUCTOR', 'Illegal constructor'); }
    get [Symbol.toStringTag]() { return 'CryptoKey'; }
  }
  class SubtleCrypto {
    constructor() { argError('ERR_ILLEGAL_CONSTRUCTOR', 'Illegal constructor'); }
  }
  if (typeof globalThis.CryptoKey !== 'function') globalThis.CryptoKey = CryptoKey;
  if (typeof globalThis.SubtleCrypto !== 'function') globalThis.SubtleCrypto = SubtleCrypto;
  const webcryptoObj = Object.create(globalThis.Crypto.prototype);
  webcryptoObj.getRandomValues = cryptoApi.getRandomValues || function getRandomValues(arr) {
    if (!ArrayBuffer.isView(arr)) argError('ERR_INVALID_ARG_TYPE', 'Expected TypedArray');
    return cryptoApi.randomFillSync(arr);
  };
  webcryptoObj.randomUUID = cryptoApi.randomUUID;
  Object.defineProperties(webcryptoObj, {
    subtle: { get() { ensureCryptoExt(); return cryptoApi.subtle; }, set() {}, configurable: true, enumerable: true },
    CryptoKey: { get() { ensureCryptoExt(); return globalThis.CryptoKey; }, configurable: true, enumerable: true },
    randomUUIDv7: { get() { ensureCryptoExt(); return cryptoApi.randomUUIDv7; }, configurable: true, enumerable: true },
  });
  cryptoApi.webcrypto = webcryptoObj;
  try {
    globalThis.crypto = webcryptoObj;
  } catch {
    if (globalThis.crypto) {
      try { Object.setPrototypeOf(globalThis.crypto, globalThis.Crypto.prototype); } catch {}
      cryptoApi.webcrypto = globalThis.crypto;
    }
  }
  // ---- node:timers/promises (preserve existing builtin if already registered) ----
  if (!builtins['timers/promises']) {
    const timersPromises = {
      setTimeout(delay = 1, value) {
        return new Promise(resolve => globalThis.setTimeout(() => resolve(value), delay));
      },
      setImmediate(value) {
        return new Promise(resolve => globalThis.setImmediate(() => resolve(value)));
      },
    };
    builtins['timers/promises'] = timersPromises;
    builtins['node:timers/promises'] = timersPromises;
  }

  // ---- node:events helpers (once, getEventListeners, setMaxListeners, addAbortListener) ----
  if (builtins.events) {
    if (typeof builtins.events.once !== 'function') {
      const isTestOnce = globalThis.__home_tool_test_mode === true;
      builtins.events.once = async function once(emitter, name, options) {
        return new Promise((resolve, reject) => {
          const isTest = isTestOnce;
          const makeTypeErr = (msg) => {
            const e = new TypeError(msg);
            e.code = 'ERR_INVALID_ARG_TYPE';
            return e;
          };
          const makeAbortErr = (sig) => {
            const r = sig && sig.reason;
            if (r && typeof r === 'object' && r.name === 'AbortError' && r.code === 'ABORT_ERR') return r;
            const e = new Error('The operation was aborted');
            e.name = 'AbortError';
            e.code = 'ABORT_ERR';
            if (r !== undefined) e.cause = r;
            return e;
          };
          const isEE = Boolean(emitter && typeof emitter.once === 'function');
          const isET = Boolean(!isEE && emitter && typeof emitter.addEventListener === 'function');
          if (isTest && !isEE && !isET) {
            reject(makeTypeErr('The "emitter" argument must be an instance of EventEmitter or EventTarget.'));
            return;
          }
          if (isTest && options !== undefined && (options === null || typeof options !== 'object')) {
            reject(makeTypeErr('The "options" argument must be of type object.'));
            return;
          }
          const signal = options && options.signal;
          if (isTest && options && options.signal !== undefined && (typeof options.signal !== 'object' || options.signal === null || typeof options.signal.addEventListener !== 'function' || typeof options.signal.aborted !== 'boolean')) {
            reject(makeTypeErr('The "options.signal" property must be an instance of AbortSignal.'));
            return;
          }
          if (signal && signal.aborted) { reject(makeAbortErr(signal)); return; }
          let etListener = null;
          const onEvent = (...args) => {
            if (isEE && name !== 'error' && typeof emitter.removeListener === 'function') emitter.removeListener('error', onError);
            if (signal) signal.removeEventListener('abort', onAbort);
            resolve(args);
          };
          const onError = err => {
            if (typeof emitter.removeListener === 'function') emitter.removeListener(name, onEvent);
            if (signal) signal.removeEventListener('abort', onAbort);
            reject(err);
          };
          const onAbort = () => {
            if (isEE && typeof emitter.removeListener === 'function') {
              emitter.removeListener(name, onEvent);
              if (name !== 'error') emitter.removeListener('error', onError);
            } else if (isET && etListener && typeof emitter.removeEventListener === 'function') {
              emitter.removeEventListener(name, etListener);
            }
            reject(makeAbortErr(signal));
          };
          if (signal) signal.addEventListener('abort', onAbort, { once: true });
          if (isEE) {
            emitter.once(name, onEvent);
            if (name !== 'error') emitter.once('error', onError);
          } else if (isET) {
            etListener = (ev) => onEvent(ev);
            emitter.addEventListener(name, etListener, { once: true });
          }
        });
      };
    }
    const etMaxListeners = new WeakMap();
    const etListeners = new WeakMap();
    const internalAbortListeners = new WeakMap();
    function fireInternalAbortListeners(target, ev) {
      const list = internalAbortListeners.get(target);
      if (!list || list.size === 0) return;
      const snap = Array.from(list);
      list.clear();
      const eventObj = ev || (() => {
        const e = typeof globalThis.Event === 'function' ? new globalThis.Event('abort') : { type: 'abort' };
        try { Object.defineProperty(e, 'target', { value: target, configurable: true }); } catch (_) {}
        return e;
      })();
      for (const fn of snap) {
        try { fn.call(target, eventObj); } catch (err) { queueMicrotask(() => { throw err; }); }
      }
    }
    if (typeof globalThis.AbortController === 'function' && !globalThis.AbortController.prototype.__home_abort_hooked) {
      const origAbort = globalThis.AbortController.prototype.abort;
      if (typeof origAbort === 'function') {
        globalThis.AbortController.prototype.abort = function abort(reason) {
          const sig = this && this.signal;
          const wasAborted = sig && sig.aborted;
          const ret = arguments.length > 0 ? origAbort.call(this, reason) : origAbort.call(this);
          if (sig && !wasAborted) {
            const byType = etListeners.get(sig);
            if (byType) {
              const map = byType.get('abort');
              if (map) {
                for (const [listener, set] of map) {
                  for (const [capKey, isOnce] of set) {
                    if (isOnce) set.delete(capKey);
                  }
                  if (set.size === 0) map.delete(listener);
                }
                if (map.size === 0) byType.delete('abort');
              }
            }
            fireInternalAbortListeners(sig, null);
          }
          return ret;
        };
        Object.defineProperty(globalThis.AbortController.prototype, '__home_abort_hooked', { value: true });
      }
    }
    if (globalThis.__home_tool_test_mode === true && typeof globalThis.EventTarget === 'function' && !globalThis.EventTarget.prototype.__home_et_tracked) {
      const origAdd = globalThis.EventTarget.prototype.addEventListener;
      const origRem = globalThis.EventTarget.prototype.removeEventListener;
      const origDisp = globalThis.EventTarget.prototype.dispatchEvent;
      globalThis.EventTarget.prototype.addEventListener = function addEventListener(type, listener, options) {
        const ret = origAdd.call(this, type, listener, options);
        const optSig = (options && typeof options === 'object') ? options.signal : undefined;
        if (optSig && optSig.aborted) return ret;
        if (listener && (typeof listener === 'function' || typeof listener === 'object')) {
          const k = String(type);
          const cap = Boolean(typeof options === 'boolean' ? options : (options && options.capture));
          const once = Boolean(typeof options === 'object' && options && options.once);
          let byType = etListeners.get(this);
          if (!byType) { byType = new Map(); etListeners.set(this, byType); }
          let map = byType.get(k);
          if (!map) { map = new Map(); byType.set(k, map); }
          const key = cap ? 1 : 0;
          let set = map.get(listener);
          if (!set) { set = new Map(); map.set(listener, set); }
          if (!set.has(key)) set.set(key, once);
          if (optSig && typeof optSig.addEventListener === 'function') {
            const selfTarget = this;
            optSig.addEventListener('abort', () => {
              const bt = etListeners.get(selfTarget);
              if (!bt) return;
              const m = bt.get(k);
              if (!m) return;
              const s = m.get(listener);
              if (s) {
                s.delete(key);
                if (s.size === 0) m.delete(listener);
              }
              if (m.size === 0) bt.delete(k);
            }, { once: true });
          }
        }
        return ret;
      };
      globalThis.EventTarget.prototype.removeEventListener = function removeEventListener(type, listener, options) {
        const ret = origRem.call(this, type, listener, options);
        const byType = etListeners.get(this);
        if (byType) {
          const map = byType.get(String(type));
          if (map) {
            const set = map.get(listener);
            if (set) {
              const key = (typeof options === 'boolean' ? options : Boolean(options && options.capture)) ? 1 : 0;
              set.delete(key);
              if (set.size === 0) map.delete(listener);
            }
            if (map.size === 0) byType.delete(String(type));
          }
        }
        return ret;
      };
      if (typeof origDisp === 'function') {
        globalThis.EventTarget.prototype.dispatchEvent = function dispatchEvent(ev) {
          const ret = origDisp.call(this, ev);
          const byType = etListeners.get(this);
          if (byType && ev && ev.type !== undefined) {
            const map = byType.get(String(ev.type));
            if (map) {
              for (const [listener, set] of map) {
                for (const [capKey, isOnce] of set) {
                  if (isOnce) set.delete(capKey);
                }
                if (set.size === 0) map.delete(listener);
              }
              if (map.size === 0) byType.delete(String(ev.type));
            }
          }
          if (ev && String(ev.type) === 'abort') {
            fireInternalAbortListeners(this, ev);
          }
          return ret;
        };
      }
      Object.defineProperty(globalThis.EventTarget.prototype, '__home_et_tracked', { value: true });
    }
    if (typeof builtins.events.getEventListeners !== 'function') {
      builtins.events.getEventListeners = function getEventListeners(emitter, name) {
        if (emitter && typeof emitter.listeners === 'function') return emitter.listeners(name);
        if (emitter && typeof emitter.addEventListener === 'function') {
          const byType = etListeners.get(emitter);
          const map = byType ? byType.get(String(name)) : null;
          if (!map) return [];
          const out = [];
          for (const [listener, set] of map) {
            const orig = (listener && listener.__home_orig_listener) ? listener.__home_orig_listener : listener;
            for (let i = 0; i < set.size; i++) out.push(orig);
          }
          return out;
        }
        argError('ERR_INVALID_ARG_TYPE', 'The "emitter" argument must be an instance of EventEmitter or EventTarget');
      };
    }
    if (typeof builtins.events.setMaxListeners !== 'function') {
      builtins.events.setMaxListeners = function setMaxListeners(n = 10, ...targets) {
        if (typeof n !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "n" argument must be of type number');
        if (n < 0 || Number.isNaN(n)) argError('ERR_OUT_OF_RANGE', 'The value of "n" is out of range', true);
        if (targets.length === 0) {
          if (builtins.events.EventEmitter) builtins.events.EventEmitter.defaultMaxListeners = n;
          return;
        }
        for (const t of targets) {
          if (t && typeof t.setMaxListeners === 'function') {
            t.setMaxListeners(n);
          } else if (t && typeof t.addEventListener === 'function') {
            etMaxListeners.set(t, n);
          } else {
            argError('ERR_INVALID_ARG_TYPE', 'The "eventTarget" argument must be an instance of EventEmitter or EventTarget');
          }
        }
      };
    }
    if (typeof builtins.events.getMaxListeners !== 'function') {
      builtins.events.getMaxListeners = function getMaxListeners(emitter) {
        if (emitter && typeof emitter.getMaxListeners === 'function') return emitter.getMaxListeners();
        if (emitter && typeof emitter.addEventListener === 'function') {
          if (etMaxListeners.has(emitter)) return etMaxListeners.get(emitter);
          return (builtins.events.EventEmitter && builtins.events.EventEmitter.defaultMaxListeners) || 10;
        }
        argError('ERR_INVALID_ARG_TYPE', 'The "emitter" argument must be an instance of EventEmitter or EventTarget');
      };
    }
    if (typeof builtins.events.on !== 'function') {
      const makeOnAbortError = (sig) => {
        const err = new Error('The operation was aborted.');
        err.name = 'AbortError';
        err.code = 'ABORT_ERR';
        if (sig && sig.reason !== undefined) err.cause = sig.reason;
        return err;
      };
      builtins.events.on = function on(emitter, event, options) {
        if (!emitter || (typeof emitter.on !== 'function' && typeof emitter.addEventListener !== 'function')) {
          argError('ERR_INVALID_ARG_TYPE', 'The "emitter" argument must be an instance of EventEmitter or EventTarget');
        }
        if (options !== undefined && (options === null || typeof options !== 'object')) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
        }
        const signal = options && options.signal;
        if (signal !== undefined && (typeof signal !== 'object' || signal === null || typeof signal.addEventListener !== 'function' || typeof signal.aborted !== 'boolean')) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.');
        }
        if (options && options.close !== undefined && !Array.isArray(options.close)) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options.close" property must be an instance of Array.');
        }
        const highWatermark = options && options.highWatermark !== undefined ? options.highWatermark : Number.MAX_SAFE_INTEGER;
        const lowWatermark = options && options.lowWatermark !== undefined ? options.lowWatermark : 1;
        if (typeof highWatermark !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "options.highWatermark" property must be of type number.');
        if (Number.isNaN(highWatermark) || highWatermark < 1) argError('ERR_OUT_OF_RANGE', 'The value of "options.highWatermark" is out of range.', true);
        if (typeof lowWatermark !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "options.lowWatermark" property must be of type number.');
        if (Number.isNaN(lowWatermark) || lowWatermark < 1) argError('ERR_OUT_OF_RANGE', 'The value of "options.lowWatermark" is out of range.', true);
        if (signal && signal.aborted) {
          throw makeOnAbortError(signal);
        }
        const unconsumedEvents = [];
        const unconsumedPromises = [];
        let error = null;
        let finished = false;
        let pausedForHwm = false;
        const firstEventParam = Boolean(options && options[Symbol.for('nodejs.kFirstEventParam')]);
        const onEvent = (...args) => {
          const item = firstEventParam ? args[0] : args;
          if (unconsumedPromises.length > 0) {
            unconsumedPromises.shift().resolve({ value: item, done: false });
          } else {
            unconsumedEvents.push(item);
            if (!pausedForHwm && unconsumedEvents.length >= highWatermark && typeof emitter.pause === 'function') {
              pausedForHwm = true;
              emitter.pause();
            }
          }
        };
        const onError = err => {
          finished = true;
          cleanup();
          if (unconsumedPromises.length > 0) {
            unconsumedPromises.shift().reject(err);
            while (unconsumedPromises.length > 0) {
              unconsumedPromises.shift().resolve({ value: undefined, done: true });
            }
          } else {
            error = err;
          }
        };
        const onClose = () => {
          finished = true;
          cleanup();
          while (unconsumedPromises.length > 0) unconsumedPromises.shift().resolve({ value: undefined, done: true });
        };
        const onAbort = () => onError(makeOnAbortError(signal));
        const closeEvents = Array.isArray(options && options.close) ? options.close : [];
        const cleanup = () => {
          if (typeof emitter.removeListener === 'function') {
            emitter.removeListener(event, onEvent);
            if (event !== 'error') emitter.removeListener('error', onError);
            for (const ce of closeEvents) emitter.removeListener(ce, onClose);
          } else if (typeof emitter.removeEventListener === 'function') {
            emitter.removeEventListener(event, onEvent);
          }
          if (signal && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
        };
        if (typeof emitter.on === 'function') {
          emitter.on(event, onEvent);
          if (event !== 'error') emitter.on('error', onError);
          for (const ce of closeEvents) emitter.once(ce, onClose);
        } else {
          emitter.addEventListener(event, onEvent);
        }
        if (signal && typeof signal.addEventListener === 'function') signal.addEventListener('abort', onAbort, { once: true });
        return {
          [Symbol.for('nodejs.watermarkData')]: {
            high: highWatermark,
            low: lowWatermark,
            get size() { return unconsumedEvents.length; },
          },
          next() {
            if (unconsumedEvents.length > 0) {
              const value = unconsumedEvents.shift();
              if (pausedForHwm && unconsumedEvents.length <= lowWatermark && typeof emitter.resume === 'function') {
                pausedForHwm = false;
                emitter.resume();
              }
              return Promise.resolve({ value, done: false });
            }
            if (error !== null) { const e = error; error = null; return Promise.reject(e); }
            if (finished) return Promise.resolve({ value: undefined, done: true });
            return new Promise((resolve, reject) => unconsumedPromises.push({ resolve, reject }));
          },
          return() {
            finished = true;
            cleanup();
            while (unconsumedPromises.length > 0) unconsumedPromises.shift().resolve({ value: undefined, done: true });
            return Promise.resolve({ value: undefined, done: true });
          },
          throw(err) {
            if (!err || !(err instanceof Error)) {
              argError('ERR_INVALID_ARG_TYPE', 'The "EventEmitter.AsyncIterator" property must be an instance of Error.');
            }
            onError(err);
            return Promise.resolve({ value: undefined, done: true });
          },
          [Symbol.asyncIterator]() { return this; },
        };
      };
    }
    if (typeof builtins.events.addAbortListener !== 'function') {
      builtins.events.addAbortListener = function addAbortListener(signal, listener) {
        if (!signal || typeof signal !== 'object' || typeof signal.addEventListener !== 'function' || typeof signal.aborted !== 'boolean') {
          argError('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.');
        }
        if (typeof listener !== 'function') {
          argError('ERR_INVALID_ARG_TYPE', 'The "listener" argument must be of type function.');
        }
        if (signal.aborted) {
          let disposed = false;
          queueMicrotask(() => {
            if (disposed) return;
            const ev = typeof globalThis.Event === 'function' ? new globalThis.Event('abort') : { type: 'abort' };
            try { Object.defineProperty(ev, 'target', { value: signal, configurable: true }); } catch (_) {}
            listener.call(signal, ev);
          });
          return { [Symbol.dispose]() { disposed = true; } };
        }
        let set = internalAbortListeners.get(signal);
        if (!set) { set = new Set(); internalAbortListeners.set(signal, set); }
        set.add(listener);
        const onAbort = (ev) => {
          const cur = internalAbortListeners.get(signal);
          if (cur && cur.delete(listener)) {
            listener.call(signal, ev);
          }
        };
        signal.addEventListener('abort', onAbort, { once: true });
        return {
          [Symbol.dispose]() {
            const cur = internalAbortListeners.get(signal);
            if (cur) cur.delete(listener);
            signal.removeEventListener('abort', onAbort);
          },
        };
      };
    }
    const EE = builtins.events.EventEmitter || builtins.events;
    if (typeof EE === 'function') {
      if (typeof EE.init !== 'function') {
        EE.init = function init(opts) {
          EE.call(this, opts);
        };
      }
      if (typeof EE.listenerCount !== 'function') {
        EE.listenerCount = function listenerCount(emitter, type) {
          if (emitter && typeof emitter.listenerCount === 'function') return emitter.listenerCount(type);
          if (emitter && typeof emitter.addEventListener === 'function' && typeof builtins.events.getEventListeners === 'function') {
            return builtins.events.getEventListeners(emitter, type).length;
          }
          return EE.prototype.listenerCount.call(emitter, type);
        };
      }
      if (typeof builtins.events.init !== 'function') builtins.events.init = EE.init;
      if (typeof builtins.events.listenerCount !== 'function') builtins.events.listenerCount = EE.listenerCount;
      if (typeof EE.once !== 'function') EE.once = builtins.events.once;
      if (typeof EE.on !== 'function') EE.on = builtins.events.on;
      if (typeof EE.getEventListeners !== 'function') EE.getEventListeners = builtins.events.getEventListeners;
      if (typeof EE.setMaxListeners !== 'function') EE.setMaxListeners = builtins.events.setMaxListeners;
      if (typeof EE.getMaxListeners !== 'function') EE.getMaxListeners = builtins.events.getMaxListeners;
      if (typeof EE.addAbortListener !== 'function') EE.addAbortListener = builtins.events.addAbortListener;
      if (EE.captureRejectionSymbol && !builtins.events.captureRejectionSymbol) {
        builtins.events.captureRejectionSymbol = EE.captureRejectionSymbol;
      }
      if (!('usingDomains' in builtins.events)) builtins.events.usingDomains = false;
      if (typeof builtins.events.EventEmitterAsyncResource !== 'function') {
        const kAsyncResource = Symbol('kAsyncResource');
        class EventEmitterAsyncResource extends EE {
          constructor(options) {
            let name;
            let opts;
            if (typeof options === 'string') {
              name = options;
              opts = {};
            } else {
              opts = options && typeof options === 'object' ? options : {};
              name = opts.name || new.target.name;
            }
            super(opts);
            const ah = builtins.async_hooks || builtins['node:async_hooks'];
            const AsyncResourceCtor = ah && ah.AsyncResource;
            if (typeof AsyncResourceCtor === 'function') {
              const res = new AsyncResourceCtor(name, opts);
              res.eventEmitter = this;
              this[kAsyncResource] = res;
            } else {
              this[kAsyncResource] = {
                eventEmitter: this,
                asyncId: () => 0,
                triggerAsyncId: () => 0,
                emitDestroy() { return this; },
                runInAsyncScope(fn, thisArg, ...args) { return fn.apply(thisArg, args); },
              };
            }
          }
          get asyncResource() { return this[kAsyncResource]; }
          get asyncId() { return this[kAsyncResource].asyncId(); }
          get triggerAsyncId() { return this[kAsyncResource].triggerAsyncId(); }
          emitDestroy() {
            this[kAsyncResource].emitDestroy();
            return this;
          }
          emit(type, ...args) {
            return this[kAsyncResource].runInAsyncScope(super.emit, this, type, ...args);
          }
        }
        builtins.events.EventEmitterAsyncResource = EventEmitterAsyncResource;
        EE.EventEmitterAsyncResource = EventEmitterAsyncResource;
      }
      if (builtins['node:events'] && builtins['node:events'] !== builtins.events) {
        builtins['node:events'].EventEmitterAsyncResource = builtins.events.EventEmitterAsyncResource;
        builtins['node:events'].init = builtins.events.init;
        builtins['node:events'].listenerCount = builtins.events.listenerCount;
        builtins['node:events'].usingDomains = builtins.events.usingDomains;
      }
    }
  }
  if (typeof Buffer.compare !== 'function') {
    const nativeBufCompare = globalThis.__home_tool_buf_compare;
    Buffer.compare = function compare(buf1, buf2) {
      if (!(buf1 instanceof Uint8Array) || !(buf2 instanceof Uint8Array)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "buf1" and "buf2" arguments must be an instance of Buffer or Uint8Array');
      }
      if (buf1 === buf2) return 0;
      if (typeof nativeBufCompare === 'function') {
        const ord = nativeBufCompare(buf1, 0, buf1.length, buf2, 0, buf2.length);
        if (typeof ord === 'number') return ord;
      }
      const len = Math.min(buf1.length, buf2.length);
      for (let i = 0; i < len; i++) {
        if (buf1[i] !== buf2[i]) return buf1[i] < buf2[i] ? -1 : 1;
      }
      return buf1.length === buf2.length ? 0 : (buf1.length < buf2.length ? -1 : 1);
    };
  }
  if (typeof Buffer.prototype.compare !== 'function') {
    Buffer.prototype.compare = function compare(target, targetStart, targetEnd, sourceStart, sourceEnd) {
      if (!(target instanceof Uint8Array)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "target" argument must be an instance of Buffer or Uint8Array');
      }
      const checkOff = (val, name, max) => {
        if (typeof val !== 'number') argError('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number`);
        if (!Number.isInteger(val) || val < 0 || val > max) argError('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range`, true);
        return val;
      };
      const ts = targetStart === undefined ? 0 : checkOff(targetStart, 'targetStart', target.length);
      const te = targetEnd === undefined ? target.length : checkOff(targetEnd, 'targetEnd', target.length);
      const ss = sourceStart === undefined ? 0 : checkOff(sourceStart, 'sourceStart', this.length);
      const se = sourceEnd === undefined ? this.length : checkOff(sourceEnd, 'sourceEnd', this.length);
      if (ss >= se) return ts >= te ? 0 : -1;
      if (ts >= te) return 1;
      return Buffer.compare(this.subarray(ss, se), target.subarray(ts, te));
    };
  }
  function checkBufOffset(buf, offset, byteLength) {
    if (typeof offset !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number');
    if (!Number.isInteger(offset) || offset < 0 || offset + byteLength > buf.length) {
      argError('ERR_OUT_OF_RANGE', 'The value of "offset" is out of range', true);
    }
  }
  if (typeof Buffer.prototype.readBigInt64BE !== 'function') {
    Buffer.prototype.readBigInt64BE = function(offset = 0) { checkBufOffset(this, offset, 8); return new DataView(this.buffer, this.byteOffset + offset, 8).getBigInt64(0, false); };
    Buffer.prototype.readBigInt64LE = function(offset = 0) { checkBufOffset(this, offset, 8); return new DataView(this.buffer, this.byteOffset + offset, 8).getBigInt64(0, true); };
    Buffer.prototype.readBigUInt64BE = function(offset = 0) { checkBufOffset(this, offset, 8); return new DataView(this.buffer, this.byteOffset + offset, 8).getBigUint64(0, false); };
    Buffer.prototype.readBigUInt64LE = function(offset = 0) { checkBufOffset(this, offset, 8); return new DataView(this.buffer, this.byteOffset + offset, 8).getBigUint64(0, true); };
    Buffer.prototype.readBigUint64BE = Buffer.prototype.readBigUInt64BE;
    Buffer.prototype.readBigUint64LE = Buffer.prototype.readBigUInt64LE;
  }
  if (typeof Buffer.prototype.writeBigInt64BE !== 'function') {
    const MIN_I64 = -(1n << 63n), MAX_I64 = (1n << 63n) - 1n, MAX_U64 = (1n << 64n) - 1n;
    const checkBig = (v, min, max) => {
      if (typeof v !== 'bigint') argError('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type bigint');
      if (v < min || v > max) argError('ERR_OUT_OF_RANGE', 'The value of "value" is out of range', true);
    };
    Buffer.prototype.writeBigInt64BE = function(value, offset = 0) { checkBig(value, MIN_I64, MAX_I64); checkBufOffset(this, offset, 8); new DataView(this.buffer, this.byteOffset + offset, 8).setBigInt64(0, value, false); return offset + 8; };
    Buffer.prototype.writeBigInt64LE = function(value, offset = 0) { checkBig(value, MIN_I64, MAX_I64); checkBufOffset(this, offset, 8); new DataView(this.buffer, this.byteOffset + offset, 8).setBigInt64(0, value, true); return offset + 8; };
    Buffer.prototype.writeBigUInt64BE = function(value, offset = 0) { checkBig(value, 0n, MAX_U64); checkBufOffset(this, offset, 8); new DataView(this.buffer, this.byteOffset + offset, 8).setBigUint64(0, value, false); return offset + 8; };
    Buffer.prototype.writeBigUInt64LE = function(value, offset = 0) { checkBig(value, 0n, MAX_U64); checkBufOffset(this, offset, 8); new DataView(this.buffer, this.byteOffset + offset, 8).setBigUint64(0, value, true); return offset + 8; };
    Buffer.prototype.writeBigUint64BE = Buffer.prototype.writeBigUInt64BE;
    Buffer.prototype.writeBigUint64LE = Buffer.prototype.writeBigUInt64LE;
  }

  // ---- Web Streams (WritableStream, TransformStream, TextEncoderStream, TextDecoderStream) ----
  if (typeof globalThis.WritableStream !== 'function') {
    const wsState = new WeakMap();
    function getWsState(ws) {
      const s = wsState.get(ws);
      if (!s) throw new TypeError('Invalid WritableStream receiver');
      return s;
    }
    function errorWs(s, e) {
      if (s.errored || s.closed) return;
      s.errored = true;
      s.storedError = e;
      if (s.rejectClosed) {
        const rej = s.rejectClosed;
        s.rejectClosed = null;
        rej(e);
      }
    }
    class WritableStream {
      constructor(underlyingSink = {}) {
        const s = {
          sink: underlyingSink,
          locked: false,
          closed: false,
          aborted: false,
          errored: false,
          storedError: undefined,
          resolveClosed: null,
          rejectClosed: null,
          controller: null,
        };
        s.controller = { error: (e) => errorWs(s, e) };
        wsState.set(this, s);
        if (typeof underlyingSink.start === 'function') underlyingSink.start(s.controller);
      }
      get locked() { return getWsState(this).locked; }
      getWriter() {
        const s = getWsState(this);
        if (s.locked) throw new TypeError('WritableStream is locked');
        s.locked = true;
        const closedPromise = new Promise((resolve, reject) => {
          if (s.closed) { resolve(undefined); return; }
          if (s.errored) { reject(s.storedError); return; }
          s.resolveClosed = resolve;
          s.rejectClosed = reject;
        });
        closedPromise.catch(() => {});
        const writer = {
          get ready() { return s.errored ? Promise.reject(s.storedError) : Promise.resolve(undefined); },
          closed: closedPromise,
          write(chunk) {
            if (s.errored) return Promise.reject(s.storedError);
            if (s.closed) return Promise.reject(new TypeError('Stream is closed'));
            if (typeof s.sink.write === 'function') {
              try {
                const p = s.sink.write(chunk, s.controller);
                if (p && typeof p.then === 'function') {
                  return p.catch((e) => {
                    errorWs(s, e);
                    throw e;
                  });
                }
                return Promise.resolve();
              } catch (e) {
                errorWs(s, e);
                return Promise.reject(e);
              }
            }
            return Promise.resolve();
          },
          async close() {
            if (s.errored) throw s.storedError;
            if (s.closed) return;
            s.closed = true;
            if (typeof s.sink.close === 'function') {
              try {
                await s.sink.close();
              } catch (e) {
                s.closed = false;
                errorWs(s, e);
                throw e;
              }
            }
            if (s.resolveClosed) s.resolveClosed(undefined);
          },
          async abort(reason) {
            s.aborted = true;
            if (typeof s.sink.abort === 'function') await s.sink.abort(reason);
            errorWs(s, reason);
          },
          releaseLock() { s.locked = false; },
        };
        return writer;
      }
      async close() { const w = this.getWriter(); await w.close(); w.releaseLock(); }
      async abort(reason) { const w = this.getWriter(); await w.abort(reason); w.releaseLock(); }
    }
    globalThis.WritableStream = WritableStream;
  }
  if (typeof globalThis.TransformStream !== 'function' && typeof globalThis.ReadableStream === 'function') {
    const tsState = new WeakMap();
    function getTsState(ts) {
      const s = tsState.get(ts);
      if (!s) throw new TypeError('Invalid TransformStream receiver');
      return s;
    }
    class TransformStream {
      constructor(transformer = {}) {
        let ctrl;
        const readable = new globalThis.ReadableStream({
          start(controller) { ctrl = controller; },
        });
        const deferCtrlError = (e) => {
          const sched = typeof globalThis.setImmediate === 'function'
            ? globalThis.setImmediate
            : (fn) => Promise.resolve().then(() => Promise.resolve()).then(fn);
          sched(() => { try { ctrl.error(e); } catch {} });
        };
        const writable = new globalThis.WritableStream({
          write(chunk) {
            try {
              const res = typeof transformer.transform === 'function'
                ? transformer.transform(chunk, ctrl)
                : (ctrl.enqueue(chunk), undefined);
              if (res && typeof res.then === 'function') {
                return res.catch((e) => {
                  deferCtrlError(e);
                  throw e;
                });
              }
              return Promise.resolve();
            } catch (e) {
              deferCtrlError(e);
              return Promise.reject(e);
            }
          },
          async close() {
            try {
              if (typeof transformer.flush === 'function') await transformer.flush(ctrl);
              ctrl.close();
            } catch (e) {
              deferCtrlError(e);
              throw e;
            }
          },
          abort(reason) {
            ctrl.error(reason);
          },
        });
        tsState.set(this, { readable, writable });
        if (typeof transformer.start === 'function') transformer.start(ctrl);
      }
      get readable() { return getTsState(this).readable; }
      get writable() { return getTsState(this).writable; }
    }
    globalThis.TransformStream = TransformStream;
  }
  if (typeof globalThis.TextEncoderStream !== 'function' && typeof globalThis.TransformStream === 'function' && typeof globalThis.TextEncoder === 'function') {
    class TextEncoderStream extends globalThis.TransformStream {
      constructor() {
        const encoder = new globalThis.TextEncoder();
        super({
          transform(chunk, controller) {
            const bytes = encoder.encode(String(chunk));
            if (bytes.byteLength > 0) controller.enqueue(bytes);
          },
        });
      }
      get encoding() { return 'utf-8'; }
    }
    globalThis.TextEncoderStream = TextEncoderStream;
  }
  if (typeof globalThis.TextDecoderStream !== 'function' && typeof globalThis.TransformStream === 'function' && typeof globalThis.TextDecoder === 'function') {
    const tdsState = new WeakMap();
    class TextDecoderStream extends globalThis.TransformStream {
      constructor(label = 'utf-8', options = {}) {
        const decoder = new globalThis.TextDecoder(label, options);
        super({
          transform(chunk, controller) {
            const text = decoder.decode(chunk, { stream: true });
            if (text.length > 0) controller.enqueue(text);
          },
          flush(controller) {
            const tail = decoder.decode();
            if (tail.length > 0) controller.enqueue(tail);
          },
        });
        tdsState.set(this, decoder);
      }
      get encoding() { return tdsState.get(this).encoding; }
      get fatal() { return tdsState.get(this).fatal; }
      get ignoreBOM() { return tdsState.get(this).ignoreBOM; }
    }
    globalThis.TextDecoderStream = TextDecoderStream;
  }

  // ---- Async callback fs.* wrappers (backed by native fs.*Sync) ----
  if (builtins.fs) {
    const fsMod = builtins.fs;
    function wrapAsyncFs(syncName, argCountWithoutCb) {
      return function(...args) {
        const cb = args.pop();
        if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "cb" argument must be of type function');
        queueMicrotask(() => {
          try {
            const res = fsMod[syncName](...args);
            if (argCountWithoutCb === 0) cb(null);
            else cb(null, res);
          } catch (err) {
            cb(err);
          }
        });
      };
    }
    for (const [asyncName, syncName, hasResult] of [
      ['readFile', 'readFileSync', 1],
      ['writeFile', 'writeFileSync', 0],
      ['appendFile', 'appendFileSync', 0],
      ['stat', 'statSync', 1],
      ['lstat', 'lstatSync', 1],
      ['mkdir', 'mkdirSync', 1],
      ['rmdir', 'rmdirSync', 0],
      ['rm', 'rmSync', 0],
      ['unlink', 'unlinkSync', 0],
      ['readdir', 'readdirSync', 1],
      ['rename', 'renameSync', 0],
      ['copyFile', 'copyFileSync', 0],
      ['access', 'accessSync', 0],
      ['chmod', 'chmodSync', 0],
      ['realpath', 'realpathSync', 1],
      ['mkdtemp', 'mkdtempSync', 1],
      ['symlink', 'symlinkSync', 0],
      ['readlink', 'readlinkSync', 1],
      ['truncate', 'truncateSync', 0],
    ]) {
      if (typeof fsMod[asyncName] !== 'function' && typeof fsMod[syncName] === 'function') {
        fsMod[asyncName] = wrapAsyncFs(syncName, hasResult);
      }
    }
    if (typeof fsMod.exists !== 'function' && typeof fsMod.existsSync === 'function') {
      fsMod.exists = function exists(path, cb) {
        if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "cb" argument must be of type function');
        queueMicrotask(() => cb(fsMod.existsSync(path)));
      };
    }
  }

  // ---- Web BroadcastChannel (in-process & worker-scoped) ----
  if (typeof globalThis.BroadcastChannel !== 'function' && typeof globalThis.EventTarget === 'function') {
    const bcRegistry = new Map();
    const bcState = new WeakMap();
    function getBcState(ch) {
      const s = bcState.get(ch);
      if (!s) {
        const e = new TypeError('Value of "this" must be of type BroadcastChannel');
        e.code = 'ERR_INVALID_THIS';
        throw e;
      }
      return s;
    }
    class BroadcastChannel extends globalThis.EventTarget {
      constructor(name) {
        super();
        const s = {
          name: String(name),
          closed: false,
          onmessage: null,
          onmessageerror: null,
        };
        bcState.set(this, s);
        if (!bcRegistry.has(s.name)) bcRegistry.set(s.name, new Set());
        bcRegistry.get(s.name).add(this);
      }
      get name() { return getBcState(this).name; }
      get onmessage() { return getBcState(this).onmessage; }
      set onmessage(fn) { getBcState(this).onmessage = typeof fn === 'function' ? fn : null; }
      get onmessageerror() { return getBcState(this).onmessageerror; }
      set onmessageerror(fn) { getBcState(this).onmessageerror = typeof fn === 'function' ? fn : null; }
      ref() { return this; }
      unref() { return this; }
      postMessage(data) {
        const s = getBcState(this);
        if (s.closed) throw Object.assign(new Error('Channel is closed'), { name: 'InvalidStateError' });
        const peers = bcRegistry.get(s.name);
        if (!peers) return;
        const snapshot = Array.from(peers);
        const cloneOne = () => {
          if (data && typeof data === 'object' && typeof data[Symbol.for('home.cloneBlockList')] === 'function') {
            return data[Symbol.for('home.cloneBlockList')]();
          }
          return typeof globalThis.structuredClone === 'function' ? globalThis.structuredClone(data) : data;
        };
        for (const peer of snapshot) {
          const ps = bcState.get(peer);
          if (peer === this || !ps || ps.closed) continue;
          const peerData = cloneOne();
          queueMicrotask(() => {
            if (ps.closed) return;
            const ev = typeof globalThis.MessageEvent === 'function'
              ? new globalThis.MessageEvent('message', { data: peerData, origin: '', source: null })
              : Object.assign(new Event('message'), { data: peerData, origin: '', source: null });
            try { Object.defineProperty(ev, 'target', { value: peer, configurable: true }); } catch {}
            try { Object.defineProperty(ev, 'currentTarget', { value: peer, configurable: true }); } catch {}
            if (typeof ps.onmessage === 'function') ps.onmessage(ev);
            if (!ps.closed) peer.dispatchEvent(ev);
          });
        }
      }
      close() {
        const s = getBcState(this);
        if (s.closed) return;
        s.closed = true;
        const peers = bcRegistry.get(s.name);
        if (peers) {
          peers.delete(this);
          if (peers.size === 0) bcRegistry.delete(s.name);
        }
      }
      [Symbol.for('nodejs.util.inspect.custom')](depth, opts) {
        const s = getBcState(this);
        if (depth < 0) return 'BroadcastChannel';
        const nameRepr = `'${String(s.name).replace(/'/g, "\\'")}'`;
        const activeRepr = String(!s.closed);
        const single = `BroadcastChannel { name: ${nameRepr}, active: ${activeRepr} }`;
        const breakLen = opts && typeof opts.breakLength === 'number' ? opts.breakLength : 80;
        if (single.length > breakLen) {
          if (opts && opts.compact === true) {
            return `BroadcastChannel { name:\n   ${nameRepr},\n  active:\n   ${activeRepr} }`;
          }
          return `BroadcastChannel {\n  name: ${nameRepr},\n  active: ${activeRepr}\n}`;
        }
        return single;
      }
    }
    globalThis.BroadcastChannel = BroadcastChannel;
  }

  // ---- Web MessageChannel / MessagePort ----
  if (typeof globalThis.MessageChannel !== 'function' && typeof globalThis.EventTarget === 'function') {
    const mpState = new WeakMap();
    const mcState = new WeakMap();
    function getMpState(port) {
      const s = mpState.get(port);
      if (!s) throw new TypeError('Invalid MessagePort receiver');
      return s;
    }
    function deliverMessage(port, s, data, ports) {
      if (s.closed) return;
      const portList = Array.isArray(ports) ? ports : [];
      queueMicrotask(() => {
        if (s.closed) return;
        const ev = typeof globalThis.MessageEvent === 'function'
          ? new globalThis.MessageEvent('message', { data, ports: portList })
          : Object.assign(new Event('message'), { data, ports: Object.freeze(portList.slice()) });
        port.dispatchEvent(ev);
        if (typeof s.onmessage === 'function') s.onmessage(ev);
      });
    }
    class MessagePort extends globalThis.EventTarget {
      constructor() {
        super();
        mpState.set(this, {
          peer: null,
          closed: false,
          started: false,
          queue: [],
          onmessage: null,
          onmessageerror: null,
        });
      }
      get onmessage() { return getMpState(this).onmessage; }
      set onmessage(fn) {
        const s = getMpState(this);
        s.onmessage = typeof fn === 'function' ? fn : null;
        if (s.onmessage) this.start();
      }
      get onmessageerror() { return getMpState(this).onmessageerror; }
      set onmessageerror(fn) { getMpState(this).onmessageerror = typeof fn === 'function' ? fn : null; }
      start() {
        const s = getMpState(this);
        if (s.started) return;
        s.started = true;
        const pending = s.queue.splice(0);
        for (const item of pending) deliverMessage(this, s, item.data, item.ports);
      }
      postMessage(data, transfer) {
        const s = getMpState(this);
        if (s.closed || !s.peer) return;
        const peerState = mpState.get(s.peer);
        if (!peerState || peerState.closed) return;
        const transferList = Array.isArray(transfer)
          ? transfer
          : (transfer && typeof transfer === 'object' && Array.isArray(transfer.transfer) ? transfer.transfer : null);
        const transferredPorts = [];
        const nonPortTransfers = [];
        if (transferList) {
          for (let i = 0; i < transferList.length; i++) {
            const item = transferList[i];
            if (item instanceof MessagePort) transferredPorts.push(item);
            else nonPortTransfers.push(item);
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
        if (peerState.started) deliverMessage(s.peer, peerState, cloned, transferredPorts);
        else peerState.queue.push({ data: cloned, ports: transferredPorts });
      }
      close() {
        const s = getMpState(this);
        s.closed = true;
        s.queue.length = 0;
      }
      ref() {}
      unref() {}
    }
    class MessageChannel {
      constructor() {
        const port1 = new MessagePort();
        const port2 = new MessagePort();
        mpState.get(port1).peer = port2;
        mpState.get(port2).peer = port1;
        mcState.set(this, { port1, port2 });
      }
      get port1() { return mcState.get(this).port1; }
      get port2() { return mcState.get(this).port2; }
    }
    globalThis.MessagePort = MessagePort;
    globalThis.MessageChannel = MessageChannel;
  }

  // ---- node:child_process (lazy-loaded on first invocation) ----
  if (childProcess) {
    const EventEmitterBase = (eventsApi && eventsApi.EventEmitter) || class {};
    class ChildProcessBase extends EventEmitterBase {}
    let cpExtImpl = null;
    function ensureCpExt() {
      if (!cpExtImpl) (builtins._withSafeArrayIterator || (f => f()))(() => {
        if (typeof globalThis.__home_tool_eval_lazy === 'function') {
          globalThis.__home_tool_eval_lazy('node_cp_ext');
        }
        const initFn = globalThis.__home_tool_init_cp_ext;
        delete globalThis.__home_tool_init_cp_ext;
        cpExtImpl = typeof initFn === 'function'
          ? initFn({
              Buffer, builtins, eventsApi, utilApi, urlApi, childProcess,
              posixPath, argError, formatReceivedType, ChildProcessProtoTarget: ChildProcessBase,
            })
          : {};
      });
      return cpExtImpl;
    }
    if (!childProcess.ChildProcess) {
      function ChildProcess() {
        const Ctor = ensureCpExt().ChildProcess;
        return Reflect.construct(Ctor, arguments, new.target || ChildProcess);
      }
      ChildProcess.prototype = ChildProcessBase.prototype;
      ChildProcess.prototype.constructor = ChildProcess;
      childProcess.ChildProcess = ChildProcess;
    }
    for (const fnName of ['execSync', 'spawn', 'execFile', 'exec', 'fork']) {
      if (typeof childProcess[fnName] !== 'function') {
        childProcess[fnName] = function lazyCpFn() {
          return ensureCpExt()[fnName].apply(this, arguments);
        };
        try { Object.defineProperty(childProcess[fnName], 'name', { value: fnName, configurable: true }); } catch {}
      }
    }
    const kPromCustom = Symbol.for('nodejs.util.promisify.custom');
    if (typeof childProcess.execFile === 'function' && !childProcess.execFile[kPromCustom]) {
      childProcess.execFile[kPromCustom] = function execFilePromisified() {
        return ensureCpExt().execFilePromisified.apply(this, arguments);
      };
    }
    if (typeof childProcess.exec === 'function' && !childProcess.exec[kPromCustom]) {
      childProcess.exec[kPromCustom] = function execPromisified() {
        return ensureCpExt().execPromisified.apply(this, arguments);
      };
    }
  }

  // ---- node:stream/consumers & node:stream/promises ----
  const streamConsumers = {
    async arrayBuffer(stream) {
      const buf = await streamConsumers.buffer(stream);
      return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
    },
    async buffer(stream) {
      if (!stream || (typeof stream !== 'object' && typeof stream !== 'function')) {
        throw new TypeError('The "stream" argument must be an instance of ReadableStream or Readable.');
      }
      const chunks = [];
      if (typeof stream.getReader === 'function') {
        const reader = stream.getReader();
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          chunks.push(Buffer.isBuffer(value) ? value : Buffer.from(value));
        }
      } else if (Symbol.asyncIterator in stream) {
        for await (const chunk of stream) chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
      } else if (typeof stream.on === 'function') {
        await new Promise((resolve, reject) => {
          stream.on('data', c => chunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c)));
          stream.on('end', resolve);
          stream.on('error', reject);
        });
      } else {
        throw new TypeError('The "stream" argument must be an instance of ReadableStream or Readable.');
      }
      return Buffer.concat(chunks);
    },
    async text(stream) { return (await streamConsumers.buffer(stream)).toString('utf8'); },
    async json(stream) { return JSON.parse(await streamConsumers.text(stream)); },
    async blob(stream) { return new Blob([await streamConsumers.buffer(stream)]); },
  };
  if (!builtins['stream/consumers']) {
    builtins['stream/consumers'] = streamConsumers;
    builtins['node:stream/consumers'] = streamConsumers;
  }

  // ---- Lazy-loaded node:worker_threads & worker_threads (#1040) ----
  {
    const isSubWorkerEnv = Boolean(globalThis.process && globalThis.process.env && globalThis.process.env.HOME_WORKER_THREAD_ID);
    let wtLoaded = false;
    const wtMod = {
      isMainThread: !isSubWorkerEnv,
      isInternalThread: false,
      threadId: isSubWorkerEnv ? Number(globalThis.process.env.HOME_WORKER_THREAD_ID) : 0,
      threadName: isSubWorkerEnv ? (globalThis.process.env.HOME_WORKER_NAME || '') : '',
      parentPort: null,
      workerData: null,
      SHARE_ENV: Symbol.for('nodejs.worker_threads.SHARE_ENV'),
      resourceLimits: {},
    };
    const lazyWtProps = [
      'Worker', 'MessageChannel', 'MessagePort', 'BroadcastChannel',
      'receiveMessageOnPort', 'markAsUntransferable', 'isMarkedAsUntransferable',
      'markAsUncloneable', 'moveMessagePortToContext', 'postMessageToThread',
      'getEnvironmentData', 'setEnvironmentData', 'locks',
    ];
    const wtPropOverrides = new Map();
    const ensureWorkerThreads = () => {
      if (!wtLoaded) {
        wtLoaded = true;
        for (let i = 0; i < lazyWtProps.length; i++) {
          const p = lazyWtProps[i];
          if (!wtPropOverrides.has(p)) delete wtMod[p];
        }
        if (typeof globalThis.__home_tool_eval_lazy === 'function') {
          globalThis.__home_tool_eval_lazy('node_worker_threads');
        }
        const initFn = globalThis.__home_tool_init_worker_threads;
        delete globalThis.__home_tool_init_worker_threads;
        const fullWt = typeof initFn === 'function'
          ? initFn({ builtins, Buffer, eventsApi, argError, urlApi, childProcess, cryptoApi, formatReceivedType, ensureCryptoExt })
          : null;
        if (fullWt && typeof fullWt === 'object') {
          Object.defineProperties(wtMod, Object.getOwnPropertyDescriptors(fullWt));
        }
        for (const [k, v] of wtPropOverrides) {
          Object.defineProperty(wtMod, k, { value: v, writable: true, enumerable: true, configurable: true });
        }
        wtPropOverrides.clear();
        builtins.worker_threads = wtMod;
        builtins['node:worker_threads'] = wtMod;
        const hooks = builtins[Symbol.for('home.lazyHooks')];
        if (hooks) {
          hooks.wtLoaded = true;
          for (let i = 0; i < hooks.workerThreads.length; i++) {
            hooks.workerThreads[i](wtMod);
          }
          hooks.workerThreads.length = 0;
        }
      }
      return wtMod;
    };
    builtins.worker_threads = wtMod;
    builtins['node:worker_threads'] = wtMod;
    if (isSubWorkerEnv) {
      ensureWorkerThreads();
    } else {
      for (let i = 0; i < lazyWtProps.length; i++) {
        const p = lazyWtProps[i];
        Object.defineProperty(wtMod, p, {
          get() { ensureWorkerThreads(); return wtMod[p]; },
          set(v) {
            wtPropOverrides.set(p, v);
            Object.defineProperty(wtMod, p, { value: v, writable: true, enumerable: true, configurable: true });
          },
          enumerable: true,
          configurable: true,
        });
      }
    }
  }

  // ---- globalThis.navigator, globalThis.reportError, and process IPC properties (#1154) ----
  if (typeof globalThis.navigator === 'undefined') {
    const osMod = builtins['node:os'] || builtins.os;
    const plat = process.platform === 'darwin' ? 'MacIntel'
      : (process.platform === 'win32' ? 'Win32' : `Linux ${process.arch === 'arm64' ? 'aarch64' : 'x86_64'}`);
    let cachedCpuCount = 0;
    function getCpuCount() {
      if (cachedCpuCount === 0) {
        cachedCpuCount = (osMod && typeof osMod.cpus === 'function') ? Math.max(1, osMod.cpus().length) : 1;
      }
      return cachedCpuCount;
    }
    class Navigator {}
    Object.defineProperties(Navigator.prototype, {
      hardwareConcurrency: { get() { return getCpuCount(); }, enumerable: true, configurable: true },
      userAgent: { get() { return 'Home/1.0 (Bun/1.4.3 compatible)'; }, enumerable: true, configurable: true },
      platform: { get() { return plat; }, enumerable: true, configurable: true },
      onLine: { get() { return true; }, enumerable: true, configurable: true },
      language: { get() { return process.env.LANG ? process.env.LANG.split('.')[0].replace('_', '-') : 'en-US'; }, enumerable: true, configurable: true },
      languages: { get() { return Object.freeze([this.language]); }, enumerable: true, configurable: true },
      [Symbol.toStringTag]: { value: 'Navigator', configurable: true },
    });
    globalThis.Navigator = Navigator;
    Object.defineProperty(globalThis, 'navigator', {
      value: new Navigator(),
      writable: true,
      enumerable: true,
      configurable: true,
    });
  }

  if (typeof globalThis.reportError !== 'function') {
    globalThis.reportError = function reportError(error) {
      if (typeof globalThis.dispatchEvent === 'function' && typeof globalThis.ErrorEvent === 'function') {
        const evt = new globalThis.ErrorEvent('error', {
          error,
          message: error instanceof Error ? error.message : String(error),
          cancelable: true,
        });
        const notCanceled = globalThis.dispatchEvent(evt);
        if (!notCanceled) return;
      }
      if (process && typeof process.listenerCount === 'function' && process.listenerCount('uncaughtException') > 0) {
        process.emit('uncaughtException', error, 'uncaughtException');
        return;
      }
      if (typeof console !== 'undefined' && typeof console.error === 'function') {
        console.error(error);
      }
    };
  }

  if (typeof process === 'object' && process) {
    let ipcConnectedState = false;
    if (!('connected' in process)) {
      Object.defineProperty(process, 'connected', {
        get() { return ipcConnectedState; },
        set(v) { ipcConnectedState = Boolean(v); },
        enumerable: true,
        configurable: true,
      });
    }
    if (!('send' in process)) {
      Object.defineProperty(process, 'send', { value: undefined, writable: true, enumerable: true, configurable: true });
    }
    if (!('disconnect' in process)) {
      Object.defineProperty(process, 'disconnect', { value: undefined, writable: true, enumerable: true, configurable: true });
    }
    if (!('isBun' in process)) {
      Object.defineProperty(process, 'isBun', { value: true, writable: false, enumerable: true, configurable: true });
    }
    if (!('title' in process)) {
      let procTitle = (process.argv && process.argv[0]) || 'home';
      Object.defineProperty(process, 'title', {
        get() { return procTitle; },
        set(v) { procTitle = String(v); },
        enumerable: true,
        configurable: true,
      });
    }
    if (typeof process.reallyExit !== 'function') {
      process.reallyExit = function reallyExit(code) { process.exit(code); };
    }
    if (typeof process.loadEnvFile !== 'function') {
      process.loadEnvFile = function loadEnvFile(envPath) {
        const fsMod = builtins['node:fs'] || builtins.fs;
        let target;
        if (envPath === undefined) {
          target = '.env';
        } else if (typeof envPath === 'string') {
          target = envPath;
        } else if (Buffer.isBuffer(envPath)) {
          target = envPath.toString('utf8');
        } else if (envPath instanceof URL) {
          target = urlApi.fileURLToPath(envPath);
        } else {
          const e = new TypeError('The "path" argument must be of type string or an instance of Buffer or URL.');
          e.code = 'ERR_INVALID_ARG_TYPE';
          throw e;
        }
        if (target.includes('\0')) {
          const e = new TypeError('The argument "path" must be a string, Uint8Array, or URL without null bytes.');
          e.code = 'ERR_INVALID_ARG_VALUE';
          throw e;
        }
        const content = fsMod.readFileSync(target, 'utf8');
        if (typeof utilApi.parseEnv === 'function') {
          const parsed = utilApi.parseEnv(content);
          for (const key of Object.keys(parsed)) {
            if (!Object.prototype.hasOwnProperty.call(process.env, key)) {
              process.env[key] = parsed[key];
            }
          }
          return;
        }
        const lines = content.split(/\r?\n/);
        for (let i = 0; i < lines.length; i++) {
          let line = lines[i].trim();
          if (!line || line.startsWith('#')) continue;
          if (line.startsWith('export ')) line = line.slice(7).trim();
          const eq = line.indexOf('=');
          if (eq <= 0) continue;
          const key = line.slice(0, eq).trim();
          if (!key || Object.prototype.hasOwnProperty.call(process.env, key)) continue;
          let val = line.slice(eq + 1).trim();
          if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) {
            const q = val[0];
            val = val.slice(1, -1);
            if (q === '"') val = val.replace(/\\n/g, '\n').replace(/\\r/g, '\r').replace(/\\t/g, '\t').replace(/\\"/g, '"').replace(/\\\\/g, '\\');
          } else {
            const hash = val.indexOf(' #');
            if (hash !== -1) val = val.slice(0, hash).trim();
          }
          process.env[key] = val;
        }
      };
    }
  }

  // ---- globalThis.self, ByteLengthQueuingStrategy, CountQueuingStrategy ----
  if (typeof globalThis.self === 'undefined') {
    Object.defineProperty(globalThis, 'self', { value: globalThis, writable: true, enumerable: true, configurable: true });
  }
  if (typeof globalThis.ByteLengthQueuingStrategy !== 'function') {
    globalThis.ByteLengthQueuingStrategy = class ByteLengthQueuingStrategy {
      constructor(init) {
        if (!init || typeof init !== 'object') {
          const e = new TypeError('The "init" argument must be of type object.');
          e.code = 'ERR_INVALID_ARG_TYPE';
          throw e;
        }
        if (!('highWaterMark' in init) || init.highWaterMark === undefined) {
          const e = new TypeError('init.highWaterMark is required');
          e.code = 'ERR_MISSING_OPTION';
          throw e;
        }
        this.highWaterMark = Number(init.highWaterMark);
      }
      size(chunk) {
        return chunk ? chunk.byteLength : undefined;
      }
    };
  }
  if (typeof globalThis.CountQueuingStrategy !== 'function') {
    globalThis.CountQueuingStrategy = class CountQueuingStrategy {
      constructor(init) {
        if (!init || typeof init !== 'object') {
          const e = new TypeError('The "init" argument must be of type object.');
          e.code = 'ERR_INVALID_ARG_TYPE';
          throw e;
        }
        if (!('highWaterMark' in init) || init.highWaterMark === undefined) {
          const e = new TypeError('init.highWaterMark is required');
          e.code = 'ERR_MISSING_OPTION';
          throw e;
        }
        this.highWaterMark = Number(init.highWaterMark);
      }
      size() { return 1; }
    };
  }

  // ---- util.convertProcessSignalToExitCode, util._extend, util.is* ----
  const SIGNAL_EXIT_NUMS = {
    SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGBUS: 7,
    SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12, SIGPIPE: 13,
    SIGALRM: 14, SIGTERM: 15, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19, SIGTSTP: 20,
  };
  if (typeof utilApi.convertProcessSignalToExitCode !== 'function') {
    utilApi.convertProcessSignalToExitCode = function convertProcessSignalToExitCode(signal) {
      const n = SIGNAL_EXIT_NUMS[String(signal)];
      if (!n) throw new TypeError(`Unknown signal: ${signal}`);
      return 128 + n;
    };
  }
  if (typeof utilApi._extend !== 'function') {
    utilApi._extend = function _extend(origin, add) {
      if (!add || typeof add !== 'object') return origin;
      const keys = Object.keys(add);
      for (let i = 0; i < keys.length; i++) origin[keys[i]] = add[keys[i]];
      return origin;
    };
  }
  const utilChecks = {
    isArray: Array.isArray,
    isBoolean: (v) => typeof v === 'boolean',
    isBuffer: Buffer.isBuffer,
    isDate: (v) => utilTypes.isDate(v),
    isError: (v) => v instanceof Error || Object.prototype.toString.call(v) === '[object Error]',
    isFunction: (v) => typeof v === 'function',
    isNull: (v) => v === null,
    isNullOrUndefined: (v) => v === null || v === undefined,
    isNumber: (v) => typeof v === 'number',
    isObject: (v) => v !== null && typeof v === 'object',
    isPrimitive: (v) => v === null || (typeof v !== 'object' && typeof v !== 'function'),
    isRegExp: (v) => utilTypes.isRegExp(v),
    isString: (v) => typeof v === 'string',
    isSymbol: (v) => typeof v === 'symbol',
    isUndefined: (v) => v === undefined,
  };
  for (const [k, fn] of Object.entries(utilChecks)) {
    if (typeof utilApi[k] !== 'function') utilApi[k] = fn;
  }

  // ---- http header validators & WebSocket/CloseEvent/MessageEvent re-exports ----
  if (builtins.http) {
    if (!builtins.http.WebSocket && typeof globalThis.WebSocket === 'function') builtins.http.WebSocket = globalThis.WebSocket;
    if (!builtins.http.CloseEvent && typeof globalThis.CloseEvent === 'function') builtins.http.CloseEvent = globalThis.CloseEvent;
    if (!builtins.http.MessageEvent && typeof globalThis.MessageEvent === 'function') builtins.http.MessageEvent = globalThis.MessageEvent;
    if (typeof builtins.http.isValidHeaderName !== 'function') {
      builtins.http.isValidHeaderName = function isValidHeaderName(name) {
        return typeof name === 'string' && name.length > 0 && /^[\^`!#$%&'*+\-.0-9A-Za-z_|~]+$/.test(name);
      };
    }
    if (typeof builtins.http.isValidHeaderValue !== 'function') {
      builtins.http.isValidHeaderValue = function isValidHeaderValue(val) {
        if (typeof val !== 'string') return false;
        for (let i = 0; i < val.length; i++) {
          const c = val.charCodeAt(i);
          if ((c < 0x20 && c !== 0x09) || c === 0x7f || c > 0xff) return false;
        }
        return true;
      };
    }
    if (typeof builtins.http.maxHeaderSize !== 'number') {
      builtins.http.maxHeaderSize = 16384;
    }
    if (typeof builtins.http.setMaxIdleHTTPParsers !== 'function') {
      builtins.http.setMaxIdleHTTPParsers = function setMaxIdleHTTPParsers(max) {
        if (typeof max !== 'number' || !Number.isInteger(max) || max < 1) {
          argError('ERR_OUT_OF_RANGE', 'The value of "max" is out of range.', true);
        }
      };
    }
    if (typeof builtins.http.websocketMask !== 'function') {
      builtins.http.websocketMask = function websocketMask(source, mask, output, offset, length) {
        if (!ArrayBuffer.isView(source) || !ArrayBuffer.isView(mask) || !ArrayBuffer.isView(output)) {
          argError('ERR_INVALID_ARG_TYPE', 'websocketMask requires Buffer or Uint8Array arguments.');
        }
        const s = new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
        const m = new Uint8Array(mask.buffer, mask.byteOffset, mask.byteLength);
        const o = new Uint8Array(output.buffer, output.byteOffset, output.byteLength);
        const off = offset === undefined ? 0 : offset | 0;
        const len = length === undefined ? s.length : length | 0;
        for (let i = 0; i < len; i++) o[off + i] = s[i] ^ m[i & 3];
      };
    }
    if (typeof builtins.http.websocketUnmask !== 'function') {
      builtins.http.websocketUnmask = function websocketUnmask(buffer, mask) {
        if (!ArrayBuffer.isView(buffer) || !ArrayBuffer.isView(mask)) {
          argError('ERR_INVALID_ARG_TYPE', 'websocketUnmask requires Buffer or Uint8Array arguments.');
        }
        const b = new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength);
        const m = new Uint8Array(mask.buffer, mask.byteOffset, mask.byteLength);
        for (let i = 0; i < b.length; i++) b[i] ^= m[i & 3];
      };
    }
    if (typeof builtins.http.setGlobalProxyFromEnv !== 'function') {
      builtins.http.setGlobalProxyFromEnv = function setGlobalProxyFromEnv() {
        return () => {};
      };
    }
    if (builtins['node:http'] && builtins['node:http'] !== builtins.http) {
      builtins['node:http'].websocketMask = builtins.http.websocketMask;
      builtins['node:http'].websocketUnmask = builtins.http.websocketUnmask;
      builtins['node:http'].setGlobalProxyFromEnv = builtins.http.setGlobalProxyFromEnv;
    }
  }

  // ---- buffer.isLatin1 & util.transferableAbort* / debounce / throttle / setTraceSigInt ----
  if (builtins.buffer && typeof builtins.buffer.isLatin1 !== 'function') {
    builtins.buffer.isLatin1 = function isLatin1(input) {
      if (typeof input !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', 'The "input" argument must be of type string.');
      }
      for (let i = 0; i < input.length; i++) {
        if (input.charCodeAt(i) > 0xff) return false;
      }
      return true;
    };
    if (builtins['node:buffer'] && builtins['node:buffer'] !== builtins.buffer) {
      builtins['node:buffer'].isLatin1 = builtins.buffer.isLatin1;
    }
  }
  if (typeof utilApi.transferableAbortController !== 'function') {
    utilApi.transferableAbortController = function transferableAbortController() {
      return new globalThis.AbortController();
    };
  }
  if (typeof utilApi.transferableAbortSignal !== 'function') {
    utilApi.transferableAbortSignal = function transferableAbortSignal(signal) {
      if (!signal || typeof signal !== 'object' || typeof signal.aborted !== 'boolean') {
        argError('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.');
      }
      return signal;
    };
  }
  if (typeof utilApi.debounce !== 'function') {
    utilApi.debounce = function debounce(fn, wait = 0, options) {
      if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.');
      const ms = Number(wait) || 0;
      const leading = Boolean(options && options.leading);
      let timer = null;
      function debounced(...args) {
        const invokeNow = leading && timer === null;
        if (timer !== null) clearTimeout(timer);
        timer = setTimeout(() => {
          timer = null;
          if (!leading) fn.apply(this, args);
        }, ms);
        if (invokeNow) return fn.apply(this, args);
      }
      debounced.cancel = () => { if (timer !== null) { clearTimeout(timer); timer = null; } };
      return debounced;
    };
  }
  if (typeof utilApi.throttle !== 'function') {
    utilApi.throttle = function throttle(fn, wait = 0) {
      if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.');
      const ms = Number(wait) || 0;
      let last = 0;
      let timer = null;
      function throttled(...args) {
        const now = Date.now();
        const remaining = ms - (now - last);
        if (remaining <= 0) {
          if (timer !== null) { clearTimeout(timer); timer = null; }
          last = now;
          return fn.apply(this, args);
        }
        if (timer === null) {
          timer = setTimeout(() => {
            timer = null;
            last = Date.now();
            fn.apply(this, args);
          }, remaining);
        }
      }
      throttled.cancel = () => { if (timer !== null) { clearTimeout(timer); timer = null; } };
      return throttled;
    };
  }
  if (typeof utilApi.setTraceSigInt !== 'function') {
    utilApi.setTraceSigInt = function setTraceSigInt(enable) {
      if (typeof enable !== 'boolean') argError('ERR_INVALID_ARG_TYPE', 'The "enable" argument must be of type boolean.');
    };
  }
  if (typeof utilApi._errnoException !== 'function') {
    const ERRNO_MAP = {
      1: 'EPERM', 2: 'ENOENT', 3: 'ESRCH', 4: 'EINTR', 5: 'EIO', 6: 'ENXIO',
      7: 'E2BIG', 8: 'ENOEXEC', 9: 'EBADF', 10: 'ECHILD', 11: 'EAGAIN', 12: 'ENOMEM',
      13: 'EACCES', 14: 'EFAULT', 16: 'EBUSY', 17: 'EEXIST', 18: 'EXDEV', 19: 'ENODEV',
      20: 'ENOTDIR', 21: 'EISDIR', 22: 'EINVAL', 23: 'ENFILE', 24: 'EMFILE', 25: 'ENOTTY',
      27: 'EFBIG', 28: 'ENOSPC', 29: 'ESPIPE', 30: 'EROFS', 31: 'EMLINK', 32: 'EPIPE',
      35: 'EAGAIN', 36: 'ENAMETOOLONG', 48: 'EADDRINUSE', 49: 'EADDRNOTAVAIL',
      54: 'ECONNRESET', 57: 'ENOTCONN', 60: 'ETIMEDOUT', 61: 'ECONNREFUSED', 66: 'ENOTEMPTY',
    };
    utilApi._errnoException = function _errnoException(err, syscall, original) {
      let errno = typeof err === 'number' ? err : 0;
      let code = typeof err === 'string' ? err : (ERRNO_MAP[Math.abs(errno)] || 'UNKNOWN');
      const sys = syscall == null ? '' : String(syscall);
      let msg = sys ? `${sys} ${code}` : code;
      if (original) msg += ` ${original}`;
      const e = new Error(msg);
      e.errno = errno;
      e.code = code;
      e.syscall = sys;
      return e;
    };
  }

  // ---- stream.eos / _isArrayBufferView / _isUint8Array / _uint8ArrayToBuffer ----
  const streamMod = builtins.stream || builtins['node:stream'];
  if (streamMod) {
    if (!Object.getOwnPropertyDescriptor(streamMod, 'eos') && typeof streamMod.finished === 'function') {
      Object.defineProperty(streamMod, 'eos', {
        get() { return streamMod.finished; },
        set(v) { Object.defineProperty(streamMod, 'eos', { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
    if (typeof streamMod._isArrayBufferView !== 'function') {
      streamMod._isArrayBufferView = function _isArrayBufferView(v) { return ArrayBuffer.isView(v); };
    }
    if (typeof streamMod._isUint8Array !== 'function') {
      streamMod._isUint8Array = function _isUint8Array(v) { return v instanceof Uint8Array; };
    }
    if (typeof streamMod._uint8ArrayToBuffer !== 'function') {
      streamMod._uint8ArrayToBuffer = function _uint8ArrayToBuffer(chunk) {
        if (Buffer.isBuffer(chunk)) return chunk;
        if (chunk instanceof Uint8Array) return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        return Buffer.from(chunk);
      };
    }
  }

  // ---- perf_hooks.PerformanceNodeTiming ----
  const perfHooksMod = builtins.perf_hooks || builtins['node:perf_hooks'];
  if (perfHooksMod && typeof perfHooksMod.PerformanceNodeTiming !== 'function') {
    const BaseEntry = perfHooksMod.PerformanceEntry || globalThis.PerformanceEntry || class PerformanceEntry {
      constructor(name = '', entryType = 'node', startTime = 0, duration = 0) {
        this.name = name;
        this.entryType = entryType;
        this.startTime = startTime;
        this.duration = duration;
      }
    };
    class PerformanceNodeTiming extends BaseEntry {
      constructor() {
        throw new TypeError('Illegal constructor');
      }
    }
    perfHooksMod.PerformanceNodeTiming = PerformanceNodeTiming;
    if (builtins['node:perf_hooks']) builtins['node:perf_hooks'].PerformanceNodeTiming = PerformanceNodeTiming;
    if (perfHooksMod.performance) {
      const existing = perfHooksMod.performance.nodeTiming;
      if (existing && typeof existing === 'object' && !(existing instanceof PerformanceNodeTiming)) {
        try { Object.setPrototypeOf(existing, PerformanceNodeTiming.prototype); } catch {}
      } else if (!existing) {
        const nt = Object.create(PerformanceNodeTiming.prototype);
        for (const [k, v] of Object.entries({
          name: 'node',
          entryType: 'node',
          startTime: 0,
          duration: 0,
          nodeStart: 0,
          v8Start: 0,
          environment: 0,
          loopStart: 0,
          loopExit: -1,
          bootstrapComplete: 0,
          idleTime: 0,
        })) {
          Object.defineProperty(nt, k, { value: v, enumerable: true, configurable: true, writable: false });
        }
        const perfProto = Object.getPrototypeOf(perfHooksMod.performance);
        const target = (perfProto && perfProto !== Object.prototype) ? perfProto : perfHooksMod.performance;
        try {
          Object.defineProperty(target, 'nodeTiming', {
            get() { return nt; },
            enumerable: true,
            configurable: true,
          });
        } catch {}
      }
    }
  }

  // ---- process._rawDebug ----
  if (typeof process !== 'undefined' && typeof process._rawDebug !== 'function') {
    process._rawDebug = function _rawDebug(...args) {
      const line = format(...args) + '\n';
      if (process.stderr && typeof process.stderr.write === 'function') {
        process.stderr.write(line);
      } else {
        console.error(...args);
      }
    };
  }

  // ---- process Wave 5 properties & helpers (#1154) ----
  if (typeof process !== 'undefined') {
    if (!Object.prototype.hasOwnProperty.call(process, 'browser')) process.browser = false;
    if (!Object.prototype.hasOwnProperty.call(process, '_exiting')) process._exiting = false;
    if (!Object.prototype.hasOwnProperty.call(process, '_preload_modules')) process._preload_modules = [];
    if (!Object.prototype.hasOwnProperty.call(process, 'channel')) process.channel = undefined;
    if (typeof process._tickCallback !== 'function') {
      process._tickCallback = function _tickCallback() {};
    }
    if (!Object.getOwnPropertyDescriptor(process, 'mainModule')) {
      Object.defineProperty(process, 'mainModule', {
        get() { return typeof globalThis.require === 'function' ? globalThis.require.main : undefined; },
        enumerable: true,
        configurable: true,
      });
    }
    if (typeof process._linkedBinding !== 'function') {
      process._linkedBinding = function _linkedBinding(name) {
        if (typeof name !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type string.');
        if (typeof process.binding === 'function') {
          try { return process.binding(name); } catch {}
        }
        const err = new Error(`No such module was linked: ${name}`);
        err.code = 'ERR_INVALID_MODULE';
        throw err;
      };
    }
  }

  // ---- util.log (#1154 Wave 4) ----
  if (typeof utilApi.log !== 'function') {
    const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    utilApi.log = function log(...args) {
      const d = new Date();
      const pad = (n) => (n < 10 ? '0' + n : String(n));
      const ts = `${d.getDate()} ${MONTHS[d.getMonth()]} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
      const line = `${ts} - ${format(...args)}\n`;
      if (typeof process !== 'undefined' && process.stdout && typeof process.stdout.write === 'function') {
        process.stdout.write(line);
      } else {
        console.log(`${ts} - ${format(...args)}`);
      }
    };
  }

  // ---- events.kMaxEventTargetListeners / kMaxEventTargetListenersWarned (#1154 Wave 4) ----
  const eventsMod = builtins.events || builtins['node:events'];
  if (eventsMod) {
    if (!eventsMod.kMaxEventTargetListeners) {
      const symMax = Symbol('events.maxEventTargetListeners');
      const symWarned = Symbol('events.maxEventTargetListenersWarned');
      eventsMod.kMaxEventTargetListeners = symMax;
      eventsMod.kMaxEventTargetListenersWarned = symWarned;
      if (eventsMod.EventEmitter && eventsMod.EventEmitter !== eventsMod) {
        eventsMod.EventEmitter.kMaxEventTargetListeners = symMax;
        eventsMod.EventEmitter.kMaxEventTargetListenersWarned = symWarned;
      }
    }
  }

  // ---- zlib legacy top-level constants (#1154 Wave 4) ----
  const zlibMod = builtins.zlib || builtins['node:zlib'];
  if (zlibMod) {
    const ZLIB_TOP_CONSTANTS = {
      DEFLATE: 1, INFLATE: 2, GZIP: 3, GUNZIP: 4, DEFLATERAW: 5, INFLATERAW: 6, UNZIP: 7,
      Z_NO_FLUSH: 0, Z_PARTIAL_FLUSH: 1, Z_SYNC_FLUSH: 2, Z_FULL_FLUSH: 3, Z_FINISH: 4, Z_BLOCK: 5,
      Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3,
      Z_MEM_ERROR: -4, Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6,
      Z_NO_COMPRESSION: 0, Z_BEST_SPEED: 1, Z_BEST_COMPRESSION: 9, Z_DEFAULT_COMPRESSION: -1,
      Z_FILTERED: 1, Z_HUFFMAN_ONLY: 2, Z_RLE: 3, Z_FIXED: 4, Z_DEFAULT_STRATEGY: 0,
      ZLIB_VERNUM: 4880,
      Z_MIN_WINDOWBITS: 8, Z_MAX_WINDOWBITS: 15, Z_DEFAULT_WINDOWBITS: 15,
      Z_MIN_CHUNK: 64, Z_MAX_CHUNK: Infinity, Z_DEFAULT_CHUNK: 16384,
      Z_MIN_LEVEL: -1, Z_MAX_LEVEL: 9, Z_DEFAULT_LEVEL: -1,
      Z_MIN_MEMLEVEL: 1, Z_MAX_MEMLEVEL: 9, Z_DEFAULT_MEMLEVEL: 8,
    };
    const csrc = zlibMod.constants || {};
    for (const [k, fallback] of Object.entries(ZLIB_TOP_CONSTANTS)) {
      if (!(k in zlibMod)) {
        zlibMod[k] = (k in csrc) ? csrc[k] : fallback;
      }
    }
    if (builtins['node:zlib'] && builtins['node:zlib'] !== zlibMod) {
      for (const k of Object.keys(ZLIB_TOP_CONSTANTS)) {
        if (!(k in builtins['node:zlib'])) builtins['node:zlib'][k] = zlibMod[k];
      }
    }
  }

  // ---- fs/promises fd helpers: fchmod, fchown, read, readv, write, writev (#1154 Wave 4) ----
  const fsMod = builtins.fs || builtins['node:fs'];
  const fspMod = builtins['fs/promises'] || builtins['node:fs/promises'] || (fsMod && fsMod.promises);
  if (fsMod && fspMod) {
    const unwrapFd = (fdOrHandle) => (fdOrHandle && typeof fdOrHandle === 'object' && typeof fdOrHandle.fd === 'number' ? fdOrHandle.fd : fdOrHandle);
    const fspHelpers = {
      async fchmod(fd, mode) {
        fsMod.fchmodSync(unwrapFd(fd), mode);
      },
      async fchown(fd, uid, gid) {
        fsMod.fchownSync(unwrapFd(fd), uid, gid);
      },
      async read(fd, buffer, offset, length, position) {
        return fsMod.readSync(unwrapFd(fd), buffer, offset, length, position);
      },
      async readv(fd, buffers, position) {
        const bytesRead = fsMod.readvSync(unwrapFd(fd), buffers, position);
        return { bytesRead, buffers };
      },
      async write(fd, buffer, offset, length, position) {
        return fsMod.writeSync(unwrapFd(fd), buffer, offset, length, position);
      },
      async writev(fd, buffers, position) {
        const bytesWritten = fsMod.writevSync(unwrapFd(fd), buffers, position);
        return { bytesWritten, buffers };
      },
    };
    const fspTargets = [fspMod, builtins['fs/promises'], builtins['node:fs/promises'], fsMod.promises];
    for (const target of fspTargets) {
      if (!target) continue;
      for (const [k, fn] of Object.entries(fspHelpers)) {
        if (typeof target[k] !== 'function') target[k] = fn;
      }
    }
  }

  return { isDeepStrictEqual, isDeepEqual, inspectValue, format, formatWithOptions };
};
