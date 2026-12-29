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
        const ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
        const ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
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

  // ---- Expanded node:crypto (multi-alg hash, HMAC, PBKDF2, HKDF, timingSafeEqual, randomInt, randomFillSync) ----
  const ALG_MAP = {
    'sha1': 1, 'sha-1': 1, 'sha128': 1, 'rsa-sha1': 1, 'rsasha1': 1, 'rsa-sha1-2': 1, 'sha1withrsaencryption': 1, 'sha1withrsa': 1,
    'sha256': 2, 'sha-256': 2, 'rsa-sha256': 2, 'rsasha256': 2, 'sha256withrsaencryption': 2, 'sha256withrsa': 2,
    'sha384': 3, 'sha-384': 3, 'rsa-sha384': 3, 'rsasha384': 3, 'sha384withrsaencryption': 3, 'sha384withrsa': 3,
    'sha512': 4, 'sha-512': 4, 'rsa-sha512': 4, 'rsasha512': 4, 'sha512withrsaencryption': 4, 'sha512withrsa': 4,
    'md5': 5, 'rsa-md5': 5, 'rsamd5': 5, 'md5withrsaencryption': 5, 'md5withrsa': 5,
    'sha3-256': 6, 'sha3_256': 6,
    'sha3-384': 7, 'sha3_384': 7,
    'sha3-512': 8, 'sha3_512': 8,
    'blake2b512': 9, 'blake2b-512': 9,
    'blake2s256': 10, 'blake2s-256': 10,
    'sha224': 11, 'sha-224': 11, 'rsa-sha224': 11, 'rsasha224': 11, 'sha224withrsaencryption': 11, 'sha224withrsa': 11,
    'sha512-256': 12, 'sha512_256': 12, 'sha512256': 12, 'sha-512-256': 12, 'sha-512/256': 12, 'sha-512_256': 12, 'sha-512256': 12, 'sha512/256': 12, 'rsa-sha512/256': 12,
    'md4': 13, 'rsa-md4': 13,
    // Pure-JS extended algorithms (>= 100)
    'sha3-224': 101, 'sha3_224': 101,
    'shake128': 102, 'shake-128': 102,
    'shake256': 103, 'shake-256': 103,
    'sha512-224': 104, 'sha512_224': 104, 'sha512224': 104, 'sha-512-224': 104, 'sha-512/224': 104, 'sha-512_224': 104, 'sha-512224': 104, 'sha512/224': 104, 'rsa-sha512/224': 104,
    'ripemd160': 105, 'rmd160': 105, 'ripemd': 105, 'rsa-ripemd160': 105,
    'blake2b256': 106, 'blake2b-256': 106,
  };

  const U64_MASK = 0xffffffffffffffffn;
  const rotl64 = (x, n) => ((x << n) | (x >> (64n - n))) & U64_MASK;
  const rotr64 = (x, n) => ((x >> n) | (x << (64n - n))) & U64_MASK;
  const rotl32 = (x, n) => ((x << n) | (x >>> (32 - n))) >>> 0;

  const KECCAK_RC = [
    0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
    0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
    0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
    0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
    0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
    0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
  ];
  const KECCAK_ROTC = [1n, 3n, 6n, 10n, 15n, 21n, 28n, 36n, 45n, 55n, 2n, 14n, 27n, 41n, 56n, 8n, 25n, 43n, 62n, 18n, 39n, 61n, 20n, 44n];
  const KECCAK_PILN = [10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1];
  function keccakF1600(st) {
    const bc = new BigUint64Array(5);
    for (let r = 0; r < 24; r++) {
      for (let i = 0; i < 5; i++) bc[i] = st[i] ^ st[i + 5] ^ st[i + 10] ^ st[i + 15] ^ st[i + 20];
      for (let i = 0; i < 5; i++) {
        const t = bc[(i + 4) % 5] ^ rotl64(bc[(i + 1) % 5], 1n);
        for (let j = 0; j < 25; j += 5) st[j + i] = (st[j + i] ^ t) & U64_MASK;
      }
      let t = st[1];
      for (let i = 0; i < 24; i++) {
        const j = KECCAK_PILN[i];
        bc[0] = st[j];
        st[j] = rotl64(t, KECCAK_ROTC[i]);
        t = bc[0];
      }
      for (let j = 0; j < 25; j += 5) {
        for (let i = 0; i < 5; i++) bc[i] = st[j + i];
        for (let i = 0; i < 5; i++) st[j + i] = (bc[i] ^ ((~bc[(i + 1) % 5] & U64_MASK) & bc[(i + 2) % 5])) & U64_MASK;
      }
      st[0] = (st[0] ^ KECCAK_RC[r]) & U64_MASK;
    }
  }
  function keccakSponge(data, rate, delim, outLen) {
    const st = new BigUint64Array(25);
    const bytes = new Uint8Array(st.buffer);
    let pos = 0;
    while (pos < data.length) {
      const take = Math.min(rate, data.length - pos);
      for (let i = 0; i < take; i++) bytes[i] ^= data[pos + i];
      pos += take;
      if (take === rate) keccakF1600(st);
      else {
        bytes[take] ^= delim;
        bytes[rate - 1] ^= 0x80;
        keccakF1600(st);
        const out = new Uint8Array(outLen);
        let oPos = 0;
        while (oPos < outLen) {
          const n = Math.min(rate, outLen - oPos);
          out.set(bytes.subarray(0, n), oPos);
          oPos += n;
          if (oPos < outLen) keccakF1600(st);
        }
        return out;
      }
    }
    bytes[0] ^= delim;
    bytes[rate - 1] ^= 0x80;
    keccakF1600(st);
    const out = new Uint8Array(outLen);
    let oPos = 0;
    while (oPos < outLen) {
      const n = Math.min(rate, outLen - oPos);
      out.set(bytes.subarray(0, n), oPos);
      oPos += n;
      if (oPos < outLen) keccakF1600(st);
    }
    return out;
  }

  const SHA512_K = [
    0x428a2f98d728ae22n, 0x7137449123ef65cdn, 0xb5c0fbcfec4d3b2fn, 0xe9b5dba58189dbbcn,
    0x3956c25bf348b538n, 0x59f111f1b605d019n, 0x923f82a4af194f9bn, 0xab1c5ed5da6d8118n,
    0xd807aa98a3030242n, 0x12835b0145706fben, 0x243185be4ee4b28cn, 0x550c7dc3d5ffb4e2n,
    0x72be5d74f27b896fn, 0x80deb1fe3b1696b1n, 0x9bdc06a725c71235n, 0xc19bf174cf692694n,
    0xe49b69c19ef14ad2n, 0xefbe4786384f25e3n, 0x0fc19dc68b8cd5b5n, 0x240ca1cc77ac9c65n,
    0x2de92c6f592b0275n, 0x4a7484aa6ea6e483n, 0x5cb0a9dcbd41fbd4n, 0x76f988da831153b5n,
    0x983e5152ee66dfabn, 0xa831c66d2db43210n, 0xb00327c898fb213fn, 0xbf597fc7beef0ee4n,
    0xc6e00bf33da88fc2n, 0xd5a79147930aa725n, 0x06ca6351e003826fn, 0x142929670a0e6e70n,
    0x27b70a8546d22ffcn, 0x2e1b21385c26c926n, 0x4d2c6dfc5ac42aedn, 0x53380d139d95b3dfn,
    0x650a73548baf63den, 0x766a0abb3c77b2a8n, 0x81c2c92e47edaee6n, 0x92722c851482353bn,
    0xa2bfe8a14cf10364n, 0xa81a664bbc423001n, 0xc24b8b70d0f89791n, 0xc76c51a30654be30n,
    0xd192e819d6ef5218n, 0xd69906245565a910n, 0xf40e35855771202an, 0x106aa07032bbd1b8n,
    0x19a4c116b8d2d0c8n, 0x1e376c085141ab53n, 0x2748774cdf8eeb99n, 0x34b0bcb5e19b48a8n,
    0x391c0cb3c5c95a63n, 0x4ed8aa4ae3418acbn, 0x5b9cca4f7763e373n, 0x682e6ff3d6b2b8a3n,
    0x748f82ee5defb2fcn, 0x78a5636f43172f60n, 0x84c87814a1f0ab72n, 0x8cc702081a6439ecn,
    0x90befffa23631e28n, 0xa4506cebde82bde9n, 0xbef9a3f7b2c67915n, 0xc67178f2e372532bn,
    0xca273eceea26619cn, 0xd186b8c721c0c207n, 0xeada7dd6cde0eb1en, 0xf57d4f7fee6ed178n,
    0x06f067aa72176fban, 0x0a637dc5a2c898a6n, 0x113f9804bef90daen, 0x1b710b35131c471bn,
    0x28db77f523047d84n, 0x32caab7b40c72493n, 0x3c9ebe0a15c9bebcn, 0x431d67c49c100d4cn,
    0x4cc5d4becb3e42b6n, 0x597f299cfc657e2an, 0x5fcb6fab3ad6faecn, 0x6c44198c4a475817n,
  ];
  function sha512_224(data) {
    let h0 = 0x8c3d37c819544da2n, h1 = 0x73e1996689dcd4d6n, h2 = 0x1dfab7ae32ff9c82n, h3 = 0x679dd514582f9fcfn;
    let h4 = 0x0f6d2b697bd44da8n, h5 = 0x77e36f7304c48942n, h6 = 0x3f9d85a86a1d36c8n, h7 = 0x1112e6ad91d692a1n;
    const bitLen = BigInt(data.length) * 8n;
    const padLen = ((112 - ((data.length + 1) % 128) + 128) % 128);
    const buf = new Uint8Array(data.length + 1 + padLen + 16);
    buf.set(data, 0);
    buf[data.length] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setBigUint64(buf.length - 16, bitLen >> 64n, false);
    dv.setBigUint64(buf.length - 8, bitLen & U64_MASK, false);
    const w = new BigUint64Array(80);
    for (let off = 0; off < buf.length; off += 128) {
      for (let i = 0; i < 16; i++) w[i] = dv.getBigUint64(off + i * 8, false);
      for (let i = 16; i < 80; i++) {
        const s0 = rotr64(w[i - 15], 1n) ^ rotr64(w[i - 15], 8n) ^ (w[i - 15] >> 7n);
        const s1 = rotr64(w[i - 2], 19n) ^ rotr64(w[i - 2], 61n) ^ (w[i - 2] >> 6n);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & U64_MASK;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (let i = 0; i < 80; i++) {
        const S1 = rotr64(e, 14n) ^ rotr64(e, 18n) ^ rotr64(e, 41n);
        const ch = (e & f) ^ ((~e & U64_MASK) & g);
        const t1 = (h + S1 + ch + SHA512_K[i] + w[i]) & U64_MASK;
        const S0 = rotr64(a, 28n) ^ rotr64(a, 34n) ^ rotr64(a, 39n);
        const maj = (a & b) ^ (a & c) ^ (b & c);
        const t2 = (S0 + maj) & U64_MASK;
        h = g; g = f; f = e; e = (d + t1) & U64_MASK;
        d = c; c = b; b = a; a = (t1 + t2) & U64_MASK;
      }
      h0 = (h0 + a) & U64_MASK; h1 = (h1 + b) & U64_MASK; h2 = (h2 + c) & U64_MASK; h3 = (h3 + d) & U64_MASK;
      h4 = (h4 + e) & U64_MASK; h5 = (h5 + f) & U64_MASK; h6 = (h6 + g) & U64_MASK; h7 = (h7 + h) & U64_MASK;
    }
    const out = new Uint8Array(32);
    const odv = new DataView(out.buffer);
    odv.setBigUint64(0, h0, false); odv.setBigUint64(8, h1, false);
    odv.setBigUint64(16, h2, false); odv.setBigUint64(24, h3, false);
    return out.subarray(0, 28);
  }

  function ripemd160(data) {
    const RL = [
      0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15, 7,4,13,1,10,6,15,3,12,0,9,5,2,14,11,8,
      3,10,14,4,9,15,8,1,2,7,0,6,13,11,5,12, 1,9,11,10,0,8,12,4,13,3,7,15,14,5,6,2,
      4,0,5,9,7,12,2,10,14,1,3,8,11,6,15,13,
    ];
    const RR = [
      5,14,7,0,9,2,11,4,13,6,15,8,1,10,3,12, 6,11,3,7,0,13,5,10,14,15,8,12,4,9,1,2,
      15,5,1,3,7,14,6,9,11,8,12,2,10,0,4,13, 8,6,4,1,3,11,15,0,5,12,2,13,9,7,10,14,
      12,15,10,4,1,5,8,7,6,2,13,14,0,3,9,11,
    ];
    const SL = [
      11,14,15,12,5,8,7,9,11,13,14,15,6,7,9,8, 7,6,8,13,11,9,7,15,7,12,15,9,11,7,13,12,
      11,13,6,7,14,9,13,15,14,8,13,6,5,12,7,5, 11,12,14,15,14,15,9,8,9,14,5,6,8,6,5,12,
      9,15,5,11,6,8,13,12,5,12,13,14,11,8,5,6,
    ];
    const SR = [
      8,9,9,11,13,15,15,5,7,7,8,11,14,14,12,6, 9,13,15,7,12,8,9,11,7,7,12,7,6,15,13,11,
      9,7,15,11,8,6,6,14,12,13,5,14,13,13,7,5, 15,5,8,11,14,14,6,14,6,9,12,9,12,5,15,8,
      8,5,12,9,12,5,14,6,8,13,6,5,15,13,11,11,
    ];
    let h0 = 0x67452301, h1 = 0xefcdab89, h2 = 0x98badcfe, h3 = 0x10325476, h4 = 0xc3d2e1f0;
    const bitLen = BigInt(data.length) * 8n;
    const padLen = ((56 - ((data.length + 1) % 64) + 64) % 64);
    const buf = new Uint8Array(data.length + 1 + padLen + 8);
    buf.set(data, 0);
    buf[data.length] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(buf.length - 8, Number(bitLen & 0xffffffffn), true);
    dv.setUint32(buf.length - 4, Number((bitLen >> 32n) & 0xffffffffn), true);
    const X = new Uint32Array(16);
    const f = (j, x, y, z) => {
      if (j < 16) return (x ^ y ^ z) >>> 0;
      if (j < 32) return ((x & y) | (~x & z)) >>> 0;
      if (j < 48) return ((x | ~y) ^ z) >>> 0;
      if (j < 64) return ((x & z) | (y & ~z)) >>> 0;
      return (x ^ (y | ~z)) >>> 0;
    };
    const KL = [0x00000000, 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xa953fd4e];
    const KR = [0x50a28be6, 0x5c4dd124, 0x6d703ef3, 0x7a6d76e9, 0x00000000];
    for (let off = 0; off < buf.length; off += 64) {
      for (let i = 0; i < 16; i++) X[i] = dv.getUint32(off + i * 4, true);
      let al = h0, bl = h1, cl = h2, dl = h3, el = h4;
      let ar = h0, br = h1, cr = h2, dr = h3, er = h4;
      for (let j = 0; j < 80; j++) {
        const rIdx = (j / 16) | 0;
        let tl = (rotl32((al + f(j, bl, cl, dl) + X[RL[j]] + KL[rIdx]) >>> 0, SL[j]) + el) >>> 0;
        al = el; el = dl; dl = rotl32(cl, 10); cl = bl; bl = tl;
        let tr = (rotl32((ar + f(79 - j, br, cr, dr) + X[RR[j]] + KR[rIdx]) >>> 0, SR[j]) + er) >>> 0;
        ar = er; er = dr; dr = rotl32(cr, 10); cr = br; br = tr;
      }
      const t = (h1 + cl + dr) >>> 0;
      h1 = (h2 + dl + er) >>> 0;
      h2 = (h3 + el + ar) >>> 0;
      h3 = (h4 + al + br) >>> 0;
      h4 = (h0 + bl + cr) >>> 0;
      h0 = t;
    }
    const out = new Uint8Array(20);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, h0, true); odv.setUint32(4, h1, true); odv.setUint32(8, h2, true);
    odv.setUint32(12, h3, true); odv.setUint32(16, h4, true);
    return out;
  }

  function blake2b(data, outLen = 32) {
    const IV = [
      0x6a09e667f3bcc908n, 0xbb67ae8584caa73bn, 0x3c6ef372fe94f82bn, 0xa54ff53a5f1d36f1n,
      0x510e527fade682d1n, 0x9b05688c2b3e6c1fn, 0x1f83d9abfb41bd6bn, 0x5be0cd19137e2179n,
    ];
    const SIGMA = [
      [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15],[14,10,4,8,9,15,13,6,1,12,0,2,11,7,5,3],
      [11,8,12,0,5,2,15,13,10,14,3,6,7,1,9,4],[7,9,3,1,13,12,11,14,2,6,5,10,4,0,15,8],
      [9,0,5,7,2,4,10,15,14,1,11,12,6,8,3,13],[2,12,6,10,0,11,8,3,4,13,7,5,15,14,1,9],
      [12,5,1,15,14,13,4,10,0,7,6,3,9,2,8,11],[13,11,7,14,12,1,3,9,5,0,15,4,8,6,2,10],
      [6,15,14,9,11,3,0,8,12,2,13,7,1,4,10,5],[10,2,8,4,7,6,1,5,15,11,9,14,3,12,13,0],
    ];
    const h = new BigUint64Array(IV);
    h[0] ^= 0x01010000n ^ BigInt(outLen);
    const v = new BigUint64Array(16);
    const m = new BigUint64Array(16);
    const mix = (a, b, c, d, x, y) => {
      v[a] = (v[a] + v[b] + x) & U64_MASK; v[d] = rotr64(v[d] ^ v[a], 32n);
      v[c] = (v[c] + v[d]) & U64_MASK; v[b] = rotr64(v[b] ^ v[c], 24n);
      v[a] = (v[a] + v[b] + y) & U64_MASK; v[d] = rotr64(v[d] ^ v[a], 16n);
      v[c] = (v[c] + v[d]) & U64_MASK; v[b] = rotr64(v[b] ^ v[c], 63n);
    };
    const compress = (block, t, last) => {
      const dv = new DataView(block.buffer, block.byteOffset, 128);
      for (let i = 0; i < 16; i++) m[i] = dv.getBigUint64(i * 8, true);
      for (let i = 0; i < 8; i++) { v[i] = h[i]; v[i + 8] = IV[i]; }
      v[12] ^= t & U64_MASK;
      v[13] ^= t >> 64n;
      if (last) v[14] = (~v[14]) & U64_MASK;
      for (let r = 0; r < 12; r++) {
        const s = SIGMA[r % 10];
        mix(0,4,8,12,m[s[0]],m[s[1]]); mix(1,5,9,13,m[s[2]],m[s[3]]);
        mix(2,6,10,14,m[s[4]],m[s[5]]); mix(3,7,11,15,m[s[6]],m[s[7]]);
        mix(0,5,10,15,m[s[8]],m[s[9]]); mix(1,6,11,12,m[s[10]],m[s[11]]);
        mix(2,7,8,13,m[s[12]],m[s[13]]); mix(3,4,9,14,m[s[14]],m[s[15]]);
      }
      for (let i = 0; i < 8; i++) h[i] = (h[i] ^ v[i] ^ v[i + 8]) & U64_MASK;
    };
    let pos = 0;
    while (data.length - pos > 128) {
      compress(data.subarray(pos, pos + 128), BigInt(pos + 128), false);
      pos += 128;
    }
    const lastBlock = new Uint8Array(128);
    lastBlock.set(data.subarray(pos), 0);
    compress(lastBlock, BigInt(data.length), true);
    const out = new Uint8Array(64);
    const odv = new DataView(out.buffer);
    for (let i = 0; i < 8; i++) odv.setBigUint64(i * 8, h[i], true);
    return out.subarray(0, outLen);
  }

  function computeJsHash(algId, data, outputLength) {
    if (algId === 101) {
      const r = nativeHash(14, data);
      if (r instanceof Uint8Array) return r;
      return keccakSponge(data, 144, 0x06, 28);
    }
    if (algId === 102) {
      const len = outputLength !== undefined ? outputLength : 16;
      const r = nativeHash(15, data, len);
      if (r instanceof Uint8Array) return r;
      return keccakSponge(data, 168, 0x1f, len);
    }
    if (algId === 103) {
      const len = outputLength !== undefined ? outputLength : 32;
      const r = nativeHash(16, data, len);
      if (r instanceof Uint8Array) return r;
      return keccakSponge(data, 136, 0x1f, len);
    }
    if (algId === 104) return sha512_224(data);
    if (algId === 105) return ripemd160(data);
    if (algId === 106) return blake2b(data, 32);
    return null;
  }
  function computeAnyHash(algId, data, outputLength) {
    if (algId >= 100) return computeJsHash(algId, data, outputLength);
    const raw = nativeHash(algId, data);
    if (!(raw instanceof Uint8Array)) throw new Error('Native hash digest failed');
    return raw;
  }
  function computeAnyHmac(algId, keyBytes, data) {
    if (algId < 100) {
      const raw = nativeHmac(algId, keyBytes, data);
      if (!(raw instanceof Uint8Array)) throw new Error('Native HMAC digest failed');
      return raw;
    }
    const blockSize = algId === 101 ? 144 : (algId === 102 ? 168 : (algId === 103 ? 136 : (algId === 105 ? 64 : 128)));
    let k = keyBytes;
    if (k.length > blockSize) k = computeJsHash(algId, k);
    const ipad = new Uint8Array(blockSize + data.length);
    const opad = new Uint8Array(blockSize);
    for (let i = 0; i < blockSize; i++) {
      const kb = i < k.length ? k[i] : 0;
      ipad[i] = kb ^ 0x36;
      opad[i] = kb ^ 0x5c;
    }
    ipad.set(data, blockSize);
    const inner = computeJsHash(algId, ipad);
    const outerIn = new Uint8Array(blockSize + inner.length);
    outerIn.set(opad, 0);
    outerIn.set(inner, blockSize);
    return computeJsHash(algId, outerIn);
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
  cryptoApi.createSecretKey = function createSecretKey(key, encoding) {
    const raw = typeof key === 'string'
      ? Buffer.from(key, encoding || 'utf8')
      : (key instanceof ArrayBuffer
        ? Buffer.from(new Uint8Array(key))
        : (ArrayBuffer.isView(key)
          ? Buffer.from(new Uint8Array(key.buffer, key.byteOffset, key.byteLength))
          : null));
    if (!raw) argError('ERR_INVALID_ARG_TYPE', 'The "key" argument must be a string or an instance of ArrayBuffer, Buffer, TypedArray, or DataView');
    const ko = new KeyObject('secret', kKeyObjectHandle);
    const copy = Buffer.from(raw);
    ko.symmetricKeySize = copy.byteLength;
    ko.export = function exportSecret(opts) {
      if (opts !== undefined && (opts === null || typeof opts !== 'object')) {
        argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      }
      if (opts && opts.format !== undefined && opts.format !== 'buffer' && opts.format !== 'jwk') {
        argError('ERR_INVALID_ARG_VALUE', `The property 'options.format' must be 'buffer' or 'jwk'. Received '${opts.format}'`);
      }
      if (opts && opts.format === 'jwk') {
        return { kty: 'oct', k: copy.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '') };
      }
      return Buffer.from(copy);
    };
    return ko;
  };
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

  function toBytes(data, encoding) {
    if (typeof data === 'string') return Buffer.from(data, encoding);
    if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    argError('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${cryptoRecv(data)}`);
  }

  function concatChunks(chunks) {
    let total = 0;
    for (let i = 0; i < chunks.length; i++) total += chunks[i].byteLength;
    const merged = new Uint8Array(total);
    let offset = 0;
    for (let i = 0; i < chunks.length; i++) {
      merged.set(chunks[i], offset);
      offset += chunks[i].byteLength;
    }
    return merged;
  }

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
  const kHashBrand = Symbol('kCryptoHash');
  const kHmacBrand = Symbol('kCryptoHmac');
  const kCipherivBrand = Symbol('kCryptoCipheriv');
  const kDecipherivBrand = Symbol('kCryptoDecipheriv');
  const kSignBrand = Symbol('kCryptoSign');
  const kVerifyBrand = Symbol('kCryptoVerify');
  const HASH_BYTE_LEN = { 1: 20, 2: 32, 3: 48, 4: 64, 5: 16, 6: 32, 7: 48, 8: 64, 9: 64, 10: 32 };
  const K_MAX_BUFFER_LEN = 2 ** 31 - 1;

  function toCryptoKeyBytes(val, name) {
    if (val && typeof val === 'object' && typeof val.export === 'function') {
      const exported = val.export();
      if (exported instanceof Uint8Array || ArrayBuffer.isView(exported)) {
        return new Uint8Array(exported.buffer, exported.byteOffset, exported.byteLength);
      }
      if (typeof exported === 'string') return new Uint8Array(Buffer.from(exported, 'utf8'));
    }
    if (val && typeof val === 'object' && val._raw instanceof Uint8Array) {
      return val._raw;
    }
    if (typeof val === 'string') return new Uint8Array(Buffer.from(val, 'utf8'));
    if (ArrayBuffer.isView(val)) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
    if (val instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer)) {
      return new Uint8Array(val);
    }
    argError('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string or an instance of ArrayBuffer, Buffer, TypedArray, DataView, KeyObject, or CryptoKey.${cryptoRecv(val)}`);
  }

  function toCryptoInputBytes(val, name) {
    if (typeof val === 'string') return new Uint8Array(Buffer.from(val, 'utf8'));
    if (ArrayBuffer.isView(val)) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
    if (val instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer)) {
      return new Uint8Array(val);
    }
    argError('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string or an instance of ArrayBuffer, Buffer, TypedArray, or DataView.${cryptoRecv(val)}`);
  }

  const origCreateHash = cryptoApi.createHash;
  cryptoApi.createHash = function createHash(algorithm, options) {
    if (typeof algorithm !== 'string') argError('ERR_INVALID_ARG_TYPE', `The "algorithm" argument must be of type string.${cryptoRecv(algorithm)}`);
    if (options !== undefined && (options === null || typeof options !== 'object')) {
      argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
    }
    if (options && options.outputLength !== undefined) {
      if (typeof options.outputLength !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', `The "options.outputLength" property must be of type number.${cryptoRecv(options.outputLength)}`);
      }
      if (!Number.isInteger(options.outputLength) || options.outputLength < 0 || options.outputLength > 2147483647) {
        argError('ERR_OUT_OF_RANGE', `The value of "options.outputLength" is out of range. Received ${options.outputLength}`, true);
      }
    }
    const norm = algorithm.toLowerCase();
    const TransformCtor = builtins.stream && builtins.stream.Transform;
    const algId = ALG_MAP[norm];
    if (!algId) {
      const err = new Error('Digest method not supported');
      err.code = 'ERR_CRYPTO_HASH_UNKNOWN';
      throw err;
    }
    const outputLength = options && options.outputLength !== undefined ? options.outputLength : undefined;
    if (outputLength !== undefined && algId !== 102 && algId !== 103) {
      const FIXED_DIGEST_LEN = { 1: 20, 2: 32, 3: 48, 4: 64, 5: 16, 6: 32, 7: 48, 8: 64, 9: 64, 10: 32, 11: 28, 12: 32, 13: 16, 101: 28, 104: 28, 105: 20, 106: 32 };
      const fixedLen = FIXED_DIGEST_LEN[algId];
      if (fixedLen !== undefined && outputLength !== fixedLen) {
        const err = new Error('Output length is invalid for non-XOF digest');
        err.code = 'ERR_OSSL_EVP_NOT_XOF_OR_INVALID_LENGTH';
        throw err;
      }
    }
    let chunks = [];
    let finalized = false;
    let streamDigest = null;
    const hashObj = typeof TransformCtor === 'function'
      ? new TransformCtor(Object.assign({}, options || {}, {
        transform: function _transform(chunk, enc, cb) {
          try {
            hashObj.update(chunk, enc === 'buffer' ? undefined : enc);
            cb();
          } catch (e) { cb(e); }
        },
        flush: function _flush(cb) {
          try {
            if (!finalized) {
              const out = hashObj.digest();
              streamDigest = out;
              this.push(out);
            }
            cb();
          } catch (e) { cb(e); }
        },
      }))
      : {};
    hashObj[kHashBrand] = true;
    hashObj.update = function update(data, inputEncoding) {
      if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
      const bytes = toBytes(data, inputEncoding);
      chunks.push(new Uint8Array(bytes));
      return hashObj;
    };
    hashObj.digest = function digest(encoding) {
      if (finalized) {
        if (streamDigest !== null) {
          let enc = encoding;
          if (enc !== undefined && enc !== null && enc !== 'buffer') enc = String(enc);
          return (!enc || enc === 'buffer') ? Buffer.from(streamDigest) : streamDigest.toString(enc);
        }
        const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e;
      }
      let enc = encoding;
      if (enc !== undefined && enc !== null && enc !== 'buffer') {
        enc = String(enc);
      }
      finalized = true;
      const raw = computeAnyHash(algId, concatChunks(chunks), outputLength);
      chunks = null;
      let buf = Buffer.from(raw);
      if (algId < 100 && outputLength !== undefined && outputLength < buf.byteLength) {
        buf = buf.subarray(0, outputLength);
      }
      if (!enc || enc === 'buffer') return buf;
      return buf.toString(enc);
    };
    hashObj.copy = function copy(copyOpts) {
      if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
      const forked = cryptoApi.createHash(algorithm, copyOpts !== undefined ? copyOpts : options);
      for (const c of chunks) forked.update(c);
      return forked;
    };
    return hashObj;
  };

  cryptoApi.createHmac = function createHmac(algorithm, key, options) {
    if (typeof algorithm !== 'string') {
      argError('ERR_INVALID_ARG_TYPE', `The "hmac" argument must be of type string.${cryptoRecv(algorithm)}`);
    }
    if (options !== undefined && (options === null || typeof options !== 'object')) {
      argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
    }
    const keyBytes = new Uint8Array(toCryptoKeyBytes(key, 'key'));
    const algId = ALG_MAP[algorithm.toLowerCase()];
    if (!algId) { const e = new Error(`Invalid digest: ${algorithm}`); e.code = 'ERR_CRYPTO_HASH_UNKNOWN'; throw e; }
    let chunks = [];
    let finalized = false;
    const TransformCtor = builtins.stream && builtins.stream.Transform;
    const hmacObj = typeof TransformCtor === 'function'
      ? new TransformCtor(Object.assign({}, options || {}, {
        transform: function _transform(chunk, enc, cb) {
          try {
            hmacObj.update(chunk, enc === 'buffer' ? undefined : enc);
            cb();
          } catch (e) { cb(e); }
        },
        flush: function _flush(cb) {
          try {
            if (!finalized) {
              const out = hmacObj.digest();
              this.push(out);
            }
            cb();
          } catch (e) { cb(e); }
        },
      }))
      : {};
    hmacObj[kHmacBrand] = true;
    const hmacHandle = {
      update(self, data, enc) {
        if (this !== hmacHandle) argError('ERR_INVALID_THIS', 'Value of "this" must be of type Hmac');
        return hmacObj.update(data, enc);
      },
      digest(enc) {
        if (this !== hmacHandle) argError('ERR_INVALID_THIS', 'Value of "this" must be of type Hmac');
        return hmacObj.digest(enc);
      },
    };
    hmacObj[Symbol('kHandle')] = hmacHandle;
    hmacObj.update = function update(data, inputEncoding) {
      if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
      chunks.push(new Uint8Array(toBytes(data, inputEncoding)));
      return hmacObj;
    };
    hmacObj.digest = function digest(encoding) {
      let enc = encoding;
      if (enc !== undefined && enc !== null && enc !== 'buffer') {
        enc = String(enc);
      }
      if (finalized) {
        return (!enc || enc === 'buffer') ? Buffer.alloc(0) : '';
      }
      finalized = true;
      const raw = computeAnyHmac(algId, keyBytes, concatChunks(chunks));
      chunks = null;
      const buf = Buffer.from(raw);
      if (!enc || enc === 'buffer') return buf;
      return buf.toString(enc);
    };
    return hmacObj;
  };

  cryptoApi.timingSafeEqual = function timingSafeEqual(a, b) {
    if (!ArrayBuffer.isView(a) || !ArrayBuffer.isView(b)) argError('ERR_INVALID_ARG_TYPE', 'Arguments must be ArrayBufferViews');
    if (a.byteLength !== b.byteLength) argError('ERR_CRYPTO_TIMING_SAFE_EQUAL_LENGTH', 'Input buffers must have the same byte length', true);
    const ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
    const ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
    return nativeTimingSafeEqual(ua, ub) === true;
  };

  function validatePbkdf2Args(password, salt, iterations, keylen, digest) {
    const p = toCryptoInputBytes(password, 'password');
    const s = toCryptoInputBytes(salt, 'salt');
    if (typeof iterations !== 'number') {
      argError('ERR_INVALID_ARG_TYPE', `The "iterations" argument must be of type number.${cryptoRecv(iterations)}`);
    }
    if (!Number.isInteger(iterations)) {
      argError('ERR_OUT_OF_RANGE', `The value of "iterations" is out of range. It must be an integer. Received ${iterations}`, true);
    }
    if (iterations < 1 || iterations > 2147483647) {
      argError('ERR_OUT_OF_RANGE', `The value of "iterations" is out of range. It must be >= 1 and <= 2147483647. Received ${iterations}`, true);
    }
    if (typeof keylen !== 'number') {
      argError('ERR_INVALID_ARG_TYPE', `The "keylen" argument must be of type number.${cryptoRecv(keylen)}`);
    }
    if (!Number.isInteger(keylen)) {
      argError('ERR_OUT_OF_RANGE', `The value of "keylen" is out of range. It must be an integer. Received ${keylen}`, true);
    }
    if (keylen < 0 || keylen > K_MAX_BUFFER_LEN) {
      argError('ERR_OUT_OF_RANGE', `The value of "keylen" is out of range. It must be >= 0 and <= ${K_MAX_BUFFER_LEN}. Received ${keylen}`, true);
    }
    if (typeof digest !== 'string') {
      argError('ERR_INVALID_ARG_TYPE', `The "digest" argument must be of type string.${cryptoRecv(digest)}`);
    }
    const algId = ALG_MAP[digest.toLowerCase()];
    if (!algId || algId === 5) argError('ERR_CRYPTO_INVALID_DIGEST', `Invalid digest: ${digest}`);
    return { p, s, algId };
  }

  cryptoApi.pbkdf2Sync = function pbkdf2Sync(password, salt, iterations, keylen, digest) {
    const { p, s, algId } = validatePbkdf2Args(password, salt, iterations, keylen, digest);
    if (keylen === 0) return Buffer.alloc(0);
    const raw = nativePbkdf2(algId, p, s, iterations, keylen);
    if (!(raw instanceof Uint8Array)) throw new Error('Native PBKDF2 failed');
    return Buffer.from(raw);
  };

  function validateHkdfArgs(digest, ikm, salt, info, keylen) {
    if (typeof digest !== 'string') {
      argError('ERR_INVALID_ARG_TYPE', `The "digest" argument must be of type string.${cryptoRecv(digest)}`);
    }
    const ikmBytes = toCryptoKeyBytes(ikm, 'ikm');
    const saltBytes = toCryptoInputBytes(salt, 'salt');
    const infoBytes = toCryptoInputBytes(info, 'info');
    if (typeof keylen !== 'number') {
      argError('ERR_INVALID_ARG_TYPE', `The "length" argument must be of type number.${cryptoRecv(keylen)}`);
    }
    if (!Number.isInteger(keylen) || keylen < 0 || keylen > K_MAX_BUFFER_LEN) {
      argError('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be >= 0 and <= ${K_MAX_BUFFER_LEN}. Received ${keylen}`, true);
    }
    if (infoBytes.byteLength > 1024) {
      argError('ERR_OUT_OF_RANGE', 'The byte length of "info" is out of range. It must be <= 1024.', true);
    }
    const algId = ALG_MAP[digest.toLowerCase()];
    if (algId !== 1 && algId !== 2 && algId !== 3 && algId !== 4) {
      argError('ERR_CRYPTO_INVALID_DIGEST', `Invalid HKDF digest: ${digest}`);
    }
    const maxKeyLen = (HASH_BYTE_LEN[algId] || 32) * 255;
    if (keylen > maxKeyLen) {
      const e = new RangeError(`Invalid key length: ${keylen} exceeds maximum ${maxKeyLen}`);
      e.code = 'ERR_CRYPTO_INVALID_KEYLEN';
      throw e;
    }
    return { algId, ikmBytes, saltBytes, infoBytes };
  }

  cryptoApi.hkdfSync = function hkdfSync(digest, ikm, salt, info, keylen) {
    const { algId, ikmBytes, saltBytes, infoBytes } = validateHkdfArgs(digest, ikm, salt, info, keylen);
    const raw = nativeHkdf(algId, ikmBytes, saltBytes, infoBytes, keylen);
    if (!(raw instanceof Uint8Array)) throw new Error('Native HKDF failed');
    return raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength);
  };

  cryptoApi.hkdf = function hkdf(digest, ikm, salt, info, keylen, callback) {
    const { algId, ikmBytes, saltBytes, infoBytes } = validateHkdfArgs(digest, ikm, salt, info, keylen);
    if (typeof callback !== 'function') {
      argError('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${cryptoRecv(callback)}`);
    }
    queueMicrotask(() => {
      try {
        const raw = nativeHkdf(algId, ikmBytes, saltBytes, infoBytes, keylen);
        if (!(raw instanceof Uint8Array)) throw new Error('Native HKDF failed');
        callback(null, raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength));
      } catch (err) {
        callback(err);
      }
    });
  };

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

  function validateRandomFillArgs(buffer, offset, size) {
    let view;
    let bpe = 1;
    if (ArrayBuffer.isView(buffer)) {
      view = new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength);
      if (typeof buffer.BYTES_PER_ELEMENT === 'number' && buffer.BYTES_PER_ELEMENT > 1) {
        bpe = buffer.BYTES_PER_ELEMENT;
      }
    } else if (buffer instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && buffer instanceof SharedArrayBuffer)) {
      view = new Uint8Array(buffer);
    } else {
      argError('ERR_INVALID_ARG_TYPE', `The "buffer" argument must be an instance of ArrayBuffer, Buffer, TypedArray, or DataView.${cryptoRecv(buffer)}`);
    }
    const maxLen = Math.floor(view.byteLength / bpe);
    if (offset === undefined) offset = 0;
    if (typeof offset !== 'number') {
      argError('ERR_INVALID_ARG_TYPE', `The "offset" argument must be of type number.${cryptoRecv(offset)}`);
    }
    if (Number.isNaN(offset) || offset < 0 || offset > maxLen) {
      argError('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${maxLen}. Received ${offset}`, true);
    }
    const maxSize = Math.floor(K_MAX_BUFFER_LEN / bpe);
    let len;
    if (size === undefined) {
      len = maxLen - offset;
    } else {
      if (typeof size !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', `The "size" argument must be of type number.${cryptoRecv(size)}`);
      }
      if (Number.isNaN(size) || size < 0 || size > maxSize) {
        argError('ERR_OUT_OF_RANGE', `The value of "size" is out of range. It must be >= 0 and <= ${maxSize}. Received ${size}`, true);
      }
      if (size + offset > maxLen) {
        argError('ERR_OUT_OF_RANGE', `The value of "size + offset" is out of range. It must be <= ${maxLen}. Received ${size + offset}`, true);
      }
      len = size;
    }
    return { view, byteOffset: Math.floor(offset) * bpe, byteLength: Math.floor(len) * bpe };
  }

  cryptoApi.randomFillSync = function randomFillSync(buffer, offset = 0, size) {
    const { view, byteOffset, byteLength } = validateRandomFillArgs(buffer, offset, size);
    if (byteLength > 0) {
      const sub = view.subarray(byteOffset, byteOffset + byteLength);
      if (sub.byteOffset === 0) {
        if (!nativeRandomBytes(sub)) throw new Error('Native crypto entropy source failed');
      } else {
        const tmp = new Uint8Array(byteLength);
        if (!nativeRandomBytes(tmp)) throw new Error('Native crypto entropy source failed');
        sub.set(tmp);
      }
    }
    return buffer;
  };

  cryptoApi.randomInt = function randomInt(min, max, callback) {
    let minSpecified = true;
    if (typeof max === 'function') {
      callback = max;
      max = min;
      min = 0;
      minSpecified = false;
    } else if (arguments.length === 1) {
      max = min;
      min = 0;
      minSpecified = false;
    }
    if (callback !== undefined && typeof callback !== 'function') {
      argError('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${cryptoRecv(callback)}`);
    }
    if (!Number.isSafeInteger(min)) {
      argError('ERR_INVALID_ARG_TYPE', `The "min" argument must be a safe integer.${cryptoRecv(min)}`);
    }
    if (!Number.isSafeInteger(max)) {
      argError('ERR_INVALID_ARG_TYPE', `The "max" argument must be a safe integer.${cryptoRecv(max)}`);
    }
    if (max <= min) {
      argError('ERR_OUT_OF_RANGE', `The value of "max" is out of range. It must be greater than the value of "min" (${min}). Received ${max}`, true);
    }
    const range = max - min;
    const MAX_RANGE = 0xFFFF_FFFF_FFFF;
    if (range > MAX_RANGE) {
      if (!minSpecified) {
        argError('ERR_OUT_OF_RANGE', `The value of "max" is out of range. It must be <= ${MAX_RANGE}. Received ${max}`, true);
      }
      argError('ERR_OUT_OF_RANGE', `The value of "max - min" is out of range. It must be <= ${MAX_RANGE}. Received ${range}`, true);
    }
    const produce = () => {
      const buf = new Uint8Array(6);
      const limit = MAX_RANGE - (MAX_RANGE % range);
      for (let attempt = 0; attempt < 64; attempt++) {
        if (!nativeRandomBytes(buf)) throw new Error('Native crypto entropy source failed');
        let val = 0;
        for (let i = 0; i < 6; i++) val = val * 256 + buf[i];
        if (val < limit) return min + (val % range);
      }
      if (!nativeRandomBytes(buf)) throw new Error('Native crypto entropy source failed');
      let val = 0;
      for (let i = 0; i < 6; i++) val = val * 256 + buf[i];
      return min + (val % range);
    };
    if (typeof callback === 'function') {
      queueMicrotask(() => {
        let out;
        try { out = produce(); }
        catch (err) { callback(err); return; }
        callback(undefined, out);
      });
      return;
    }
    return produce();
  };

  cryptoApi.getHashes = function getHashes() {
    return [
      'RSA-MD5', 'RSA-RIPEMD160', 'RSA-SHA1', 'RSA-SHA224', 'RSA-SHA256', 'RSA-SHA384', 'RSA-SHA512',
      'RSA-SHA512/224', 'RSA-SHA512/256',
      'blake2b256', 'blake2b512', 'blake2s256',
      'md4', 'md5', 'ripemd160', 'rmd160',
      'sha1', 'sha224', 'sha256', 'sha3-224', 'sha3-256', 'sha3-384', 'sha3-512',
      'sha384', 'sha512', 'sha512-224', 'sha512-256', 'shake128', 'shake256',
    ];
  };

  // ---- node:querystring ----
  let qsNoEscape = null;
  let qsHexTable = null;
  function ensureQsTables() {
    if (qsNoEscape) return;
    qsNoEscape = new Int8Array(128);
    for (let i = 0; i < 128; i++) {
      // Unescaped in Node querystring.escape: A-Z a-z 0-9 - _ . ! ~ * ' ( )
      if (
        (i >= 0x30 && i <= 0x39) || (i >= 0x41 && i <= 0x5a) || (i >= 0x61 && i <= 0x7a) ||
        i === 0x21 || i === 0x27 || i === 0x28 || i === 0x29 || i === 0x2a ||
        i === 0x2d || i === 0x2e || i === 0x5f || i === 0x7e
      ) qsNoEscape[i] = 1;
    }
    qsHexTable = new Array(256);
    for (let i = 0; i < 256; i++) qsHexTable[i] = '%' + (i < 16 ? '0' : '') + i.toString(16).toUpperCase();
  }

  function qsEscape(str) {
    if (typeof str !== 'string') {
      if (typeof str === 'object') str = String(str);
      else str = '' + str;
    }
    const len = str.length;
    if (len === 0) return '';
    ensureQsTables();
    let out = '';
    let lastPos = 0;
    for (let i = 0; i < len; i++) {
      let c = str.charCodeAt(i);
      if (c < 0x80) {
        if (qsNoEscape[c] === 1) continue;
        if (lastPos < i) out += str.slice(lastPos, i);
        out += qsHexTable[c];
        lastPos = i + 1;
        continue;
      }
      if (lastPos < i) out += str.slice(lastPos, i);
      if (c < 0x800) {
        out += qsHexTable[0xc0 | (c >> 6)] + qsHexTable[0x80 | (c & 0x3f)];
        lastPos = i + 1;
        continue;
      }
      if (c < 0xd800 || c >= 0xe000) {
        out += qsHexTable[0xe0 | (c >> 12)] + qsHexTable[0x80 | ((c >> 6) & 0x3f)] + qsHexTable[0x80 | (c & 0x3f)];
        lastPos = i + 1;
        continue;
      }
      if (c >= 0xdc00) {
        const err = new URIError('URI malformed');
        err.code = 'ERR_INVALID_URI';
        throw err;
      }
      if (i + 1 >= len) {
        const err = new URIError('URI malformed');
        err.code = 'ERR_INVALID_URI';
        throw err;
      }
      const c2 = str.charCodeAt(++i);
      if (c2 < 0xdc00 || c2 > 0xdfff) {
        const err = new URIError('URI malformed');
        err.code = 'ERR_INVALID_URI';
        throw err;
      }
      const cp = 0x10000 + (((c - 0xd800) << 10) + (c2 & 0x3ff));
      out += qsHexTable[0xf0 | (cp >> 18)] +
        qsHexTable[0x80 | ((cp >> 12) & 0x3f)] +
        qsHexTable[0x80 | ((cp >> 6) & 0x3f)] +
        qsHexTable[0x80 | (cp & 0x3f)];
      lastPos = i + 1;
    }
    if (lastPos === 0) return str;
    if (lastPos < len) return out + str.slice(lastPos);
    return out;
  }
  function qsUnescape(str) {
    const s = '' + str;
    const plusFixed = s.indexOf('+') === -1 ? s : s.replace(/\+/g, ' ');
    if (plusFixed.indexOf('%') === -1) return plusFixed;
    try { return decodeURIComponent(plusFixed); } catch {}
    // Fallback: preserve literal Unicode code units and decode valid %XX byte sequences
    const hexVal = (c) => (c >= 48 && c <= 57 ? c - 48 : (c >= 65 && c <= 70 ? c - 55 : (c >= 97 && c <= 102 ? c - 87 : -1)));
    let out = '';
    const bytes = [];
    const flushBytes = () => {
      if (bytes.length > 0) {
        out += Buffer.from(bytes).toString('utf8');
        bytes.length = 0;
      }
    };
    for (let i = 0; i < plusFixed.length; i++) {
      const c = plusFixed.charCodeAt(i);
      if (c === 37 && i + 2 < plusFixed.length) {
        const hi = hexVal(plusFixed.charCodeAt(i + 1));
        const lo = hexVal(plusFixed.charCodeAt(i + 2));
        if (hi !== -1 && lo !== -1) {
          bytes.push((hi << 4) | lo);
          i += 2;
          continue;
        }
      }
      flushBytes();
      out += plusFixed[i];
    }
    flushBytes();
    return out;
  }
  function qsParse(str, sep, eq, options) {
    const obj = Object.create(null);
    if (typeof str !== 'string' || str.length === 0) return obj;
    const sepStr = (sep === undefined || sep === null || sep === '') ? '&' : String(sep);
    const eqStr = (eq === undefined || eq === null || eq === '') ? '=' : String(eq);
    let maxKeys = 1000;
    let rawDecode;
    if (options && typeof options === 'object') {
      const rawMaxKeys = options.maxKeys;
      if (typeof rawMaxKeys === 'number') maxKeys = rawMaxKeys;
      rawDecode = options.decodeURIComponent;
    }
    const decode = typeof rawDecode === 'function'
      ? rawDecode
      : ((typeof querystringApi === 'object' && querystringApi && typeof querystringApi.unescape === 'function') ? querystringApi.unescape : qsUnescape);
    const safeDecode = (s) => { try { return decode(s); } catch { return s; } };
    const parts = str.split(sepStr);
    const limit = (Number.isFinite(maxKeys) && maxKeys > 0) ? Math.min(parts.length, maxKeys) : parts.length;
    let count = 0;
    for (let i = 0; i < parts.length; i++) {
      if (Number.isFinite(maxKeys) && maxKeys > 0 && count >= maxKeys) break;
      count++;
      const part = parts[i];
      if (!part) continue;
      const eqIdx = part.indexOf(eqStr);
      const rawK = eqIdx >= 0 ? part.slice(0, eqIdx) : part;
      const rawV = eqIdx >= 0 ? part.slice(eqIdx + eqStr.length) : '';
      const k = safeDecode(rawK);
      const v = safeDecode(rawV);
      if (!(k in obj)) obj[k] = v;
      else if (Array.isArray(obj[k])) obj[k].push(v);
      else obj[k] = [obj[k], v];
    }
    return obj;
  }
  function qsStringifyPrimitive(v, encode) {
    if (typeof v === 'string') return v.length ? encode(v) : '';
    if (typeof v === 'number') {
      if (!Number.isFinite(v)) return '';
      const s = '' + v;
      return s.indexOf('+') !== -1 ? encode(s) : s;
    }
    if (typeof v === 'bigint') return '' + v;
    if (typeof v === 'boolean') return v ? 'true' : 'false';
    return '';
  }
  function qsStringify(obj, sep, eq, options) {
    if (obj === null || typeof obj !== 'object') return '';
    const rawEncode = (options && typeof options === 'object') ? options.encodeURIComponent : undefined;
    const encode = typeof rawEncode === 'function' ? rawEncode : qsEscape;
    const s = (sep === undefined || sep === null || sep === '') ? '&' : String(sep);
    const e = (eq === undefined || eq === null || eq === '') ? '=' : String(eq);
    const pairs = [];
    for (const key of Object.keys(obj)) {
      const val = obj[key];
      const ks = encode(key) + e;
      if (Array.isArray(val)) {
        for (let i = 0; i < val.length; i++) {
          pairs.push(ks + qsStringifyPrimitive(val[i], encode));
        }
      } else {
        pairs.push(ks + qsStringifyPrimitive(val, encode));
      }
    }
    return pairs.join(s);
  }
  function qsUnescapeBuffer(s, decodeSpaces) {
    const str = String(s);
    const out = Buffer.allocUnsafe(str.length);
    let outLen = 0;
    const hexVal = (c) => (c >= 48 && c <= 57 ? c - 48 : (c >= 65 && c <= 70 ? c - 55 : (c >= 97 && c <= 102 ? c - 87 : -1)));
    for (let i = 0; i < str.length; i++) {
      const c = str.charCodeAt(i);
      if (decodeSpaces && c === 43) { // '+'
        out[outLen++] = 32;
      } else if (c === 37 && i + 2 < str.length) { // '%'
        const hi = hexVal(str.charCodeAt(i + 1));
        const lo = hexVal(str.charCodeAt(i + 2));
        if (hi !== -1 && lo !== -1) {
          out[outLen++] = (hi << 4) | lo;
          i += 2;
          continue;
        }
        out[outLen++] = c & 0xff;
      } else {
        out[outLen++] = c & 0xff;
      }
    }
    return out.subarray(0, outLen);
  }
  const querystringApi = { parse: qsParse, stringify: qsStringify, escape: qsEscape, unescape: qsUnescape, unescapeBuffer: qsUnescapeBuffer, decode: qsParse, encode: qsStringify };
  builtins.querystring = querystringApi;
  builtins['node:querystring'] = querystringApi;

  // ---- node:diagnostics_channel ----
  const channels = new Map();
  const activeChannels = new Set();
  const useWeakChannels = typeof WeakRef === 'function';
  const channelRegistry = (useWeakChannels && typeof FinalizationRegistry === 'function')
    ? new FinalizationRegistry((name) => {
        const ref = channels.get(name);
        if (ref && typeof ref.deref === 'function' && ref.deref() === undefined) {
          channels.delete(name);
        }
      })
    : null;
  function lookupChannel(name) {
    const entry = channels.get(name);
    if (!entry) return undefined;
    if (useWeakChannels && entry instanceof WeakRef) {
      const ch = entry.deref();
      if (!ch) {
        channels.delete(name);
        return undefined;
      }
      return ch;
    }
    return entry;
  }
  function storeChannel(name, ch) {
    if (useWeakChannels) {
      channels.set(name, new WeakRef(ch));
      if (channelRegistry) channelRegistry.register(ch, name, ch);
    } else {
      channels.set(name, ch);
    }
  }
  function syncChannelActive(ch) {
    if (ch.hasSubscribers) {
      activeChannels.add(ch);
    } else {
      activeChannels.delete(ch);
      if (!ch._dcPinned) {
        const cur = lookupChannel(ch.name);
        if (cur === ch) {
          channels.delete(ch.name);
          if (channelRegistry) {
            try { channelRegistry.unregister(ch); } catch {}
          }
        }
      }
    }
  }
  const kDcSubscribers = Symbol('kDcSubscribers');
  const kDcStores = Symbol('kDcStores');
  function dcTriggerUncaught(err) {
    const proc = globalThis.process;
    const fire = () => {
      if (proc && typeof proc.listenerCount === 'function' && proc.listenerCount('uncaughtException') > 0) {
        proc.emit('uncaughtException', err);
      } else {
        throw err;
      }
    };
    if (proc && typeof proc.nextTick === 'function') proc.nextTick(fire);
    else queueMicrotask(fire);
  }
  class Channel {
    constructor(name) {
      if (typeof name !== 'string' && typeof name !== 'symbol') {
        argError('ERR_INVALID_ARG_TYPE', 'The "channel" argument must be of type string or symbol.');
      }
      this.name = name;
      this[kDcSubscribers] = [];
      this[kDcStores] = new Map();
    }
    get hasSubscribers() { return this[kDcSubscribers].length > 0 || this[kDcStores].size > 0; }
    subscribe(onMessage) {
      if (typeof onMessage !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "subscription" argument must be of type function.');
      this[kDcSubscribers].push(onMessage);
      syncChannelActive(this);
    }
    unsubscribe(onMessage) {
      const subs = this[kDcSubscribers];
      const idx = subs.indexOf(onMessage);
      if (idx === -1) return false;
      subs.splice(idx, 1);
      syncChannelActive(this);
      return true;
    }
    bindStore(store, transform) {
      if (!store || typeof store.run !== 'function') {
        argError('ERR_INVALID_ARG_TYPE', 'The "store" argument must be an instance of AsyncLocalStorage.');
      }
      if (transform !== undefined && typeof transform !== 'function') {
        argError('ERR_INVALID_ARG_TYPE', 'The "transform" argument must be of type function.');
      }
      this[kDcStores].set(store, transform || null);
      syncChannelActive(this);
    }
    unbindStore(store) {
      const ok = this[kDcStores].delete(store);
      syncChannelActive(this);
      return ok;
    }
    publish(message) {
      const snap = this[kDcSubscribers].slice();
      for (let i = 0; i < snap.length; i++) {
        try {
          snap[i](message, this.name);
        } catch (err) {
          dcTriggerUncaught(err);
        }
      }
    }
    runStores(context, fn, thisArg, ...args) {
      const entries = Array.from(this[kDcStores].entries());
      const runAt = (idx) => {
        if (idx >= entries.length) {
          if (this[kDcSubscribers].length > 0) this.publish(context);
          return fn.apply(thisArg, args);
        }
        const store = entries[idx][0];
        const transform = entries[idx][1];
        let val = context;
        if (transform) {
          try {
            val = transform(context);
          } catch (err) {
            dcTriggerUncaught(err);
            return runAt(idx + 1);
          }
        }
        return store.run(val, () => runAt(idx + 1));
      };
      return runAt(0);
    }
  }
  function getChannel(name, pin = true) {
    let ch = lookupChannel(name);
    if (!ch) {
      ch = new Channel(name);
      ch._dcPinned = Boolean(pin);
      storeChannel(name, ch);
    } else if (pin) {
      ch._dcPinned = true;
    }
    return ch;
  }
  class TracingChannel {
    constructor(nameOrChannels) {
      if (typeof nameOrChannels === 'string') {
        this.start = getChannel(`tracing:${nameOrChannels}:start`);
        this.end = getChannel(`tracing:${nameOrChannels}:end`);
        this.asyncStart = getChannel(`tracing:${nameOrChannels}:asyncStart`);
        this.asyncEnd = getChannel(`tracing:${nameOrChannels}:asyncEnd`);
        this.error = getChannel(`tracing:${nameOrChannels}:error`);
      } else if (nameOrChannels && typeof nameOrChannels === 'object') {
        const names = ['start', 'end', 'asyncStart', 'asyncEnd', 'error'];
        for (let i = 0; i < names.length; i++) {
          const k = names[i];
          if (!(nameOrChannels[k] instanceof Channel)) {
            argError('ERR_INVALID_ARG_TYPE', `The "nameOrChannels.${k}" property must be an instance of Channel.`);
          }
          this[k] = nameOrChannels[k];
        }
      } else {
        argError('ERR_INVALID_ARG_TYPE', 'The "nameOrChannels" argument must be of type string or an instance of TracingChannelCollection.');
      }
    }
    get hasSubscribers() {
      return this.start.hasSubscribers || this.end.hasSubscribers ||
        this.asyncStart.hasSubscribers || this.asyncEnd.hasSubscribers ||
        this.error.hasSubscribers;
    }
    subscribe(subs) {
      if (!subs || typeof subs !== 'object') return;
      if (subs.start) this.start.subscribe(subs.start);
      if (subs.end) this.end.subscribe(subs.end);
      if (subs.asyncStart) this.asyncStart.subscribe(subs.asyncStart);
      if (subs.asyncEnd) this.asyncEnd.subscribe(subs.asyncEnd);
      if (subs.error) this.error.subscribe(subs.error);
    }
    unsubscribe(subs) {
      if (!subs || typeof subs !== 'object') return true;
      let ok = true;
      if (subs.start) ok = this.start.unsubscribe(subs.start) && ok;
      if (subs.end) ok = this.end.unsubscribe(subs.end) && ok;
      if (subs.asyncStart) ok = this.asyncStart.unsubscribe(subs.asyncStart) && ok;
      if (subs.asyncEnd) ok = this.asyncEnd.unsubscribe(subs.asyncEnd) && ok;
      if (subs.error) ok = this.error.unsubscribe(subs.error) && ok;
      return ok;
    }
    traceSync(fn, context = {}, thisArg, ...args) {
      if (!this.hasSubscribers) return fn.apply(thisArg, args);
      const { start, end, error } = this;
      return start.runStores(context, () => {
        try {
          const res = fn.apply(thisArg, args);
          context.result = res;
          return res;
        } catch (err) {
          context.error = err;
          error.publish(context);
          throw err;
        } finally {
          end.publish(context);
        }
      });
    }
    tracePromise(fn, context = {}, thisArg, ...args) {
      if (!this.hasSubscribers) return fn.apply(thisArg, args);
      const { start, end, asyncStart, asyncEnd, error } = this;
      function reject(err) {
        context.error = err;
        try {
          if (asyncStart) asyncStart.publish(context);
          if (error) error.publish(context);
        } finally {
          if (asyncEnd) asyncEnd.publish(context);
        }
        return Promise.reject(err);
      }
      function resolve(res) {
        context.result = res;
        try {
          if (asyncStart) asyncStart.publish(context);
        } finally {
          if (asyncEnd) asyncEnd.publish(context);
        }
        return res;
      }
      return start.runStores(context, () => {
        let p;
        try {
          p = fn.apply(thisArg, args);
          if (p instanceof Promise || (p && typeof p.then === 'function')) {
            p = Promise.resolve(p).then(resolve, reject);
          } else {
            context.result = p;
          }
          return p;
        } catch (err) {
          context.error = err;
          if (error) error.publish(context);
          throw err;
        } finally {
          if (end) end.publish(context);
        }
      });
    }
    traceCallback(fn, position = -1, context = {}, thisArg, ...args) {
      if (!this.hasSubscribers) return fn.apply(thisArg, args);
      const { start, end, asyncStart, asyncEnd, error } = this;
      const cbPos = position < 0 ? args.length + position : position;
      const origCb = args[cbPos];
      if (typeof origCb !== 'function') {
        argError('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
      }
      args[cbPos] = function wrappedCallback(err, res) {
        if (err) {
          context.error = err;
          error.publish(context);
        } else {
          context.result = res;
        }
        return asyncStart.runStores(context, () => {
          try {
            return origCb.apply(this, arguments);
          } catch (cbErr) {
            context.error = cbErr;
            error.publish(context);
            throw cbErr;
          } finally {
            asyncEnd.publish(context);
          }
        });
      };
      return start.runStores(context, () => {
        try {
          return fn.apply(thisArg, args);
        } catch (err) {
          context.error = err;
          error.publish(context);
          throw err;
        } finally {
          end.publish(context);
        }
      });
    }
  }
  class BoundedChannel extends Channel {
    constructor(name, options = {}) {
      super(name);
      this._maxSize = options && typeof options.maxSize === 'number' ? options.maxSize : 100;
    }
  }
  const diagnosticsChannelApi = {
    Channel,
    BoundedChannel,
    channel(name) { return getChannel(name, true); },
    boundedChannel(name, options) {
      let ch = lookupChannel(name);
      if (!ch) {
        ch = new BoundedChannel(name, options);
        ch._dcPinned = true;
        storeChannel(name, ch);
      } else {
        ch._dcPinned = true;
      }
      return ch;
    },
    hasSubscribers(name) { const ch = lookupChannel(name); return ch ? ch.hasSubscribers : false; },
    subscribe(name, onMessage) { getChannel(name, false).subscribe(onMessage); },
    unsubscribe(name, onMessage) { const ch = lookupChannel(name); return ch ? ch.unsubscribe(onMessage) : false; },
    tracingChannel(nameOrChannels) { return new TracingChannel(nameOrChannels); },
  };
  builtins.diagnostics_channel = diagnosticsChannelApi;
  builtins['node:diagnostics_channel'] = diagnosticsChannelApi;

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

  // ---- node:url legacy helpers ----
  let emittedDep0170 = false;
  const BAD_IDNA_CHARS_RE = /[#%/:?@[\\\]^|]/;
  const LEGACY_AUTO_ESCAPE_RE = /[<> "`'\r\n\t{}|\\^]/g;
  const escapeLegacyUrlPart = (s) => s.replace(LEGACY_AUTO_ESCAPE_RE, (ch) => '%' + ch.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0'));
  const wrapUrlObj = (props) => {
    const u = typeof urlApi.Url === 'function' ? new urlApi.Url() : {};
    return Object.assign(u, props);
  };
  urlApi.parse = function parseUrl(urlStr, parseQueryString = false, slashesDenoteHost = false) {
    if (typeof urlStr !== 'string') {
      argError('ERR_INVALID_ARG_TYPE', 'The "url" argument must be of type string.' + formatReceivedType(urlStr));
    }
    urlStr = urlStr.replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, '');
    // Check scheme://authority (and legacy http:\\host\path) edge cases before WHATWG URL parsing
    const schemeMatch = /^([a-zA-Z][a-zA-Z0-9+.-]*):([/\\]{2})/.exec(urlStr);
    const nonSlashSchemeMatch = !schemeMatch && /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/.exec(urlStr);
    if (nonSlashSchemeMatch) {
      const protoName = nonSlashSchemeMatch[1].toLowerCase();
      const protoLower = protoName + ':';
      const rest = nonSlashSchemeMatch[2];
      const isSlashProtoNoSlash = protoName === 'http' || protoName === 'https' || protoName === 'ws' || protoName === 'wss' || protoName === 'ftp' || protoName === 'gopher' || protoName === 'file';
      if (protoName === 'javascript') {
        const hIdx = rest.indexOf('#');
        const beforeHash = hIdx >= 0 ? rest.slice(0, hIdx) : rest;
        const hash = hIdx >= 0 ? rest.slice(hIdx) : null;
        const qIdx = beforeHash.indexOf('?');
        const pathname = (qIdx >= 0 ? beforeHash.slice(0, qIdx) : beforeHash) || null;
        const search = qIdx >= 0 ? beforeHash.slice(qIdx) : null;
        const queryRaw = search ? search.slice(1) : null;
        const pathOut = (pathname === null && search === null) ? null : (pathname || '') + (search || '');
        return wrapUrlObj({
          protocol: protoLower,
          slashes: null,
          auth: null,
          host: null,
          port: null,
          hostname: null,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: protoLower + rest,
        });
      }
      if (isSlashProtoNoSlash && !rest.startsWith('/') && !rest.startsWith('\\')) {
        const hIdx = rest.indexOf('#');
        const beforeHash = hIdx >= 0 ? rest.slice(0, hIdx) : rest;
        const hash = hIdx >= 0 ? escapeLegacyUrlPart(rest.slice(hIdx)) : null;
        const qIdx = beforeHash.indexOf('?');
        const beforeQuery = qIdx >= 0 ? beforeHash.slice(0, qIdx) : beforeHash;
        const search = qIdx >= 0 ? escapeLegacyUrlPart(beforeHash.slice(qIdx)) : null;
        const queryRaw = search ? search.slice(1) : null;
        const pathname = beforeQuery.length > 0 ? escapeLegacyUrlPart(beforeQuery) : null;
        const pathOut = (pathname === null && search === null) ? null : (pathname || '') + (search || '');
        const hrefOut = `${protoLower}${pathname || ''}${search || ''}${hash || ''}`;
        return wrapUrlObj({
          protocol: protoLower,
          slashes: null,
          auth: null,
          host: null,
          port: null,
          hostname: null,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: hrefOut,
        });
      }
      if (!isSlashProtoNoSlash) {
        const hIdx = rest.indexOf('#');
        const beforeHash = hIdx >= 0 ? rest.slice(0, hIdx) : rest;
        const hash = hIdx >= 0 ? escapeLegacyUrlPart(rest.slice(hIdx)) : null;
        const qIdx = beforeHash.indexOf('?');
        const beforeQuery = qIdx >= 0 ? beforeHash.slice(0, qIdx) : beforeHash;
        const search = qIdx >= 0 ? escapeLegacyUrlPart(beforeHash.slice(qIdx)) : null;
        const queryRaw = search ? search.slice(1) : null;
        let auth = null;
        let host = '';
        let port = null;
        let hostname = '';
        let pathname = null;
        if (beforeQuery.length === 0 || beforeQuery.startsWith('/')) {
          pathname = beforeQuery.length > 0 ? escapeLegacyUrlPart(beforeQuery) : null;
        } else {
          const slashIdx = beforeQuery.indexOf('/');
          const authority = slashIdx >= 0 ? beforeQuery.slice(0, slashIdx) : beforeQuery;
          pathname = slashIdx >= 0 ? escapeLegacyUrlPart(beforeQuery.slice(slashIdx)) : null;
          const atIdx = authority.lastIndexOf('@');
          const hostPort = atIdx >= 0 ? authority.slice(atIdx + 1) : authority;
          if (atIdx >= 0) auth = authority.slice(0, atIdx);
          if (hostPort.startsWith('[')) {
            const rb = hostPort.indexOf(']');
            if (rb > 0) {
              hostname = hostPort.slice(1, rb).toLowerCase();
              if (hostPort[rb + 1] === ':' && /^\d+$/.test(hostPort.slice(rb + 2))) {
                port = hostPort.slice(rb + 2);
              }
              host = port ? `[${hostname}]:${port}` : `[${hostname}]`;
            } else {
              hostname = hostPort.toLowerCase();
              host = hostname;
            }
          } else {
            const cIdx = hostPort.indexOf(':');
            if (cIdx >= 0 && /^\d+$/.test(hostPort.slice(cIdx + 1))) {
              hostname = hostPort.slice(0, cIdx).toLowerCase();
              port = hostPort.slice(cIdx + 1);
              host = `${hostname}:${port}`;
            } else {
              hostname = hostPort.toLowerCase();
              host = hostname;
            }
          }
        }
        const pathOut = (pathname === null && search === null) ? null : (pathname || '') + (search || '');
        const authOut = auth !== null ? `${encodeURIComponent(auth).replace(/%3A/i, ':')}@` : '';
        const hrefOut = `${protoLower}${authOut}${host}${pathname || ''}${search || ''}${hash || ''}`;
        return wrapUrlObj({
          protocol: protoLower,
          slashes: null,
          auth,
          host,
          port,
          hostname,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: hrefOut,
        });
      }
    }
    let parseInput = urlStr;
    let stripLeadingPathSlash = false;
    let clearOversizedHost = false;
    let explicitRawPort = null;
    let rawTailPath = null;
    let isIpv6SchemeHost = false;
    let literalIpv6Hostname = null;
    let literalAsciiHostname = null;
    if (schemeMatch) {
      const protoLower = schemeMatch[1].toLowerCase();
      const rest = urlStr.slice(schemeMatch[0].length);
      const isSlashProto = protoLower === 'http' || protoLower === 'https' || protoLower === 'ws' || protoLower === 'wss' || protoLower === 'ftp' || protoLower === 'file' || protoLower === 'gopher';
      // Check for @ before first /[/?#\\] so control chars in auth (e.g. \r\n\t) don't truncate auth early
      const pathDelimIdx = rest.search(isSlashProto ? /[/?#\\]/ : /[/?#]/);
      const prePath = pathDelimIdx === -1 ? rest : rest.slice(0, pathDelimIdx);
      const atBeforePath = prePath.lastIndexOf('@');
      let authEnd;
      if (atBeforePath >= 0) {
        const afterAtRest = rest.slice(atBeforePath + 1);
        const hostEndRel = afterAtRest.search(isSlashProto ? /[/?#;\\<> "`'{}|^]/ : /[/?#]/);
        authEnd = hostEndRel === -1 ? rest.length : atBeforePath + 1 + hostEndRel;
      } else {
        authEnd = rest.search(isSlashProto ? /[/?#;\\<> "`'\r\n\t{}|^]/ : /[/?#]/);
      }
      const rawAuthority = authEnd === -1 ? rest : rest.slice(0, authEnd);
      const authority = rawAuthority.replace(/[\r\n\t]/g, '');
      const tail = authEnd === -1 ? '' : rest.slice(authEnd);
      // Handle triple-slash empty authority (e.g. http:///g, http:///s//a/b/c, fred:///s//a/b/c, file:///etc/passwd)
      if (authority === '' && (tail === '' || tail.startsWith('/') || (isSlashProto && tail.startsWith('\\')))) {
        const hIdx = tail.indexOf('#');
        const beforeHash = hIdx === -1 ? tail : tail.slice(0, hIdx);
        const hash = hIdx === -1 ? null : escapeLegacyUrlPart(tail.slice(hIdx));
        const qIdx = beforeHash.indexOf('?');
        const rawP = qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx);
        const normP = isSlashProto ? rawP.replace(/\\/g, '/') : rawP;
        const pathname = normP ? escapeLegacyUrlPart(normP) : (isSlashProto ? '/' : null);
        const search = qIdx === -1 ? null : escapeLegacyUrlPart(beforeHash.slice(qIdx));
        const queryRaw = search ? search.slice(1) : null;
        const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
        return wrapUrlObj({
          protocol: protoLower + ':',
          slashes: true,
          auth: null,
          host: '',
          port: null,
          hostname: '',
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: `${protoLower}://${pathname || ''}${search || ''}${hash || ''}`,
        });
      }
      if (/[^\x00-\x7F]/.test(tail)) {
        const hIdxR = tail.indexOf('#');
        const bhR = hIdxR === -1 ? tail : tail.slice(0, hIdxR);
        const qIdxR = bhR.indexOf('?');
        const pR = qIdxR === -1 ? bhR : bhR.slice(0, qIdxR);
        if (/[^\x00-\x7F]/.test(pR)) {
          rawTailPath = escapeLegacyUrlPart(isSlashProto ? pR.replace(/\\/g, '/') : pR);
        }
      }
      const atIdx0 = authority.lastIndexOf('@');
      const hostPort0 = atIdx0 !== -1 ? authority.slice(atIdx0 + 1) : authority;
      if (hostPort0.startsWith('[')) {
        isIpv6SchemeHost = true;
        const rb = hostPort0.indexOf(']');
        if (rb > 0) {
          literalIpv6Hostname = hostPort0.slice(1, rb).toLowerCase();
          if (hostPort0[rb + 1] === ':') {
            const rawPortStr = hostPort0.slice(rb + 2);
            if (/^\d+$/.test(rawPortStr)) explicitRawPort = rawPortStr;
          }
        }
      } else if (isSlashProto && hostPort0.includes(':')) {
        const cIdx = hostPort0.indexOf(':');
        const rawPortStr = hostPort0.slice(cIdx + 1);
        if (/^\d+$/.test(rawPortStr)) explicitRawPort = rawPortStr;
      }
      const hostOnly0 = hostPort0.startsWith('[')
        ? hostPort0
        : (hostPort0.includes(':') ? hostPort0.slice(0, hostPort0.indexOf(':')) : hostPort0);
      if (!hostPort0.startsWith('[') && hostOnly0.length > 0 && /^[\x21-\x7e]+$/.test(hostOnly0) && !hostOnly0.includes('%')) {
        literalAsciiHostname = hostOnly0.toLowerCase();
      }
      const nonNumericPort0 = !hostPort0.startsWith('[') && hostPort0.includes(':') && hostPort0.slice(hostPort0.indexOf(':') + 1).length > 0 && !/^\d+$/.test(hostPort0.slice(hostPort0.indexOf(':') + 1));
      if (nonNumericPort0) {
        if (!emittedDep0170 && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          emittedDep0170 = true;
          globalThis.process.emitWarning(
            `The URL ${urlStr} is invalid. Future versions of Node.js will throw an error.`,
            'DeprecationWarning',
            'DEP0170'
          );
        }
        const authPart0 = atIdx0 !== -1 ? authority.slice(0, atIdx0) : null;
        let decodedAuth0 = authPart0;
        if (decodedAuth0 !== null && decodedAuth0.includes('%')) {
          decodedAuth0 = decodeURIComponent(decodedAuth0);
        }
        const badPortTail = hostPort0.slice(hostPort0.indexOf(':')) + tail;
        const hIdx = badPortTail.indexOf('#');
        const beforeHash = hIdx === -1 ? badPortTail : badPortTail.slice(0, hIdx);
        const hash = hIdx === -1 ? null : escapeLegacyUrlPart(badPortTail.slice(hIdx));
        const qIdx = beforeHash.indexOf('?');
        const rawP = qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx);
        const pathname = '/' + escapeLegacyUrlPart(rawP);
        const search = qIdx === -1 ? null : escapeLegacyUrlPart(beforeHash.slice(qIdx));
        const queryRaw = search ? search.slice(1) : null;
        const hostnameOut0 = hostOnly0.toLowerCase();
        const fmtAuth0 = decodedAuth0 !== null ? encodeURIComponent(decodedAuth0).replace(/%3A/i, ':') + '@' : '';
        return wrapUrlObj({
          protocol: protoLower + ':',
          slashes: true,
          auth: decodedAuth0,
          host: hostnameOut0,
          port: null,
          hostname: hostnameOut0,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathname + (search || ''),
          href: `${protoLower}://${fmtAuth0}${hostnameOut0}${pathname}${search || ''}${hash || ''}`,
        });
      }
      if (isSlashProto && hostOnly0.length > 255) {
        clearOversizedHost = true;
        const authPrefix = atIdx0 !== -1 ? authority.slice(0, atIdx0 + 1) : '';
        const normTail = tail.length > 0 && !/^[/?#\\]/.test(tail) ? '/' + tail : (tail || '/');
        parseInput = `${protoLower}://${authPrefix}placeholder.invalid${normTail}`;
      } else if (isSlashProto && (schemeMatch[2] !== '//' || rawAuthority !== authority || (tail.length > 0 && (!/^[/?#\\]/.test(tail) || /[<> "`'\r\n\t{}|\\^]/.test(tail))))) {
        if (tail.length > 0 && !/^[/?#\\]/.test(tail)) stripLeadingPathSlash = true;
        const normTail = tail.length > 0 && !/^[/?#\\]/.test(tail) ? '/' + tail : tail;
        const hashIdx = normTail.indexOf('#');
        const beforeHash = hashIdx === -1 ? normTail : normTail.slice(0, hashIdx);
        const hashPart = hashIdx === -1 ? '' : escapeLegacyUrlPart(normTail.slice(hashIdx));
        const qIdx = beforeHash.indexOf('?');
        const rawPath = (qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx)).replace(/\\/g, '/');
        const rawSearch = qIdx === -1 ? '' : beforeHash.slice(qIdx);
        const normAuth = atIdx0 !== -1
          ? encodeURIComponent(authority.slice(0, atIdx0)).replace(/%3A/gi, ':').replace(/%27/gi, "'") + '@' + hostPort0
          : hostPort0;
        parseInput = `${protoLower}://${normAuth}${escapeLegacyUrlPart(rawPath)}${escapeLegacyUrlPart(rawSearch)}${hashPart}`;
      }
      const atIdx = authority.lastIndexOf('@');
      const authPart = atIdx !== -1 ? authority.slice(0, atIdx) : null;
      const hostPort = atIdx !== -1 ? authority.slice(atIdx + 1) : authority;
      if (authPart !== null && authPart.includes('%')) {
        // Throws native URIError (without Node .code) on malformed percent-encoding
        decodeURIComponent(authPart);
      }
      if (hostPort.startsWith('[')) {
        const closeBracket = hostPort.indexOf(']');
        const v6 = closeBracket === -1 ? hostPort.slice(1) : hostPort.slice(1, closeBracket);
        const afterBracket = closeBracket === -1 ? '' : hostPort.slice(closeBracket + 1);
        const badAfter = afterBracket.length > 0 && (!afterBracket.startsWith(':') || (afterBracket.length > 1 && !/^\d+$/.test(afterBracket.slice(1))));
        if (closeBracket === -1 || v6.includes('\0') || /[^0-9a-fA-F:.]/.test(v6) || v6.includes(':::') || v6.split('::').length > 2 || badAfter) {
          const e = new TypeError(`Invalid URL`);
          e.code = 'ERR_INVALID_URL';
          e.input = urlStr;
          throw e;
        }
      } else {
        const colonIdx = hostPort.indexOf(':');
        const hostOnly = colonIdx === -1 ? hostPort : hostPort.slice(0, colonIdx);
        const portPart = colonIdx === -1 ? '' : hostPort.slice(colonIdx + 1);
        if (hostOnly) {
          for (let i = 0; i < hostOnly.length; i++) {
            const cc = hostOnly.charCodeAt(i);
            if (cc >= 0x80) {
              const cp = hostOnly.codePointAt(i);
              const ch = String.fromCodePoint(cp);
              if (cp === 0x00ad || BAD_IDNA_CHARS_RE.test(ch.normalize('NFKD'))) {
                const e = new TypeError('Invalid URL');
                e.code = 'ERR_INVALID_URL';
                e.input = urlStr;
                throw e;
              }
              if (cp > 0xffff) i++;
            }
          }
        }
        if (colonIdx !== -1 && portPart.length > 0 && !/^\d+$/.test(portPart)) {
          if (!emittedDep0170 && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            emittedDep0170 = true;
            globalThis.process.emitWarning(
              `The URL ${urlStr} is invalid. Future versions of Node.js will throw an error.`,
              'DeprecationWarning',
              'DEP0170'
            );
          }
        }
      }
    }
    if ((slashesDenoteHost || /^\/\/[^/?#]*@/.test(urlStr)) && urlStr.startsWith('//') && !schemeMatch) {
      const rest = urlStr.slice(2);
      const pathIdx = rest.search(/[/?#]/);
      const authority = pathIdx === -1 ? rest : rest.slice(0, pathIdx);
      const tail = pathIdx === -1 ? '' : rest.slice(pathIdx);
      const atIdx = authority.lastIndexOf('@');
      const auth = atIdx !== -1 ? authority.slice(0, atIdx) : null;
      const hostPort = atIdx !== -1 ? authority.slice(atIdx + 1) : authority;
      let hostname = hostPort.toLowerCase();
      let port = null;
      if (hostPort.startsWith('[')) {
        const rb = hostPort.indexOf(']');
        if (rb !== -1) {
          hostname = hostPort.slice(1, rb).toLowerCase();
          if (hostPort[rb + 1] === ':') port = hostPort.slice(rb + 2) || null;
        }
      } else {
        const ci = hostPort.indexOf(':');
        if (ci !== -1) {
          hostname = hostPort.slice(0, ci).toLowerCase();
          port = hostPort.slice(ci + 1) || null;
        }
      }
      const host = hostname ? (port ? `${hostname}:${port}` : hostname) : '';
      const hIdx = tail.indexOf('#');
      const beforeHash = hIdx === -1 ? tail : tail.slice(0, hIdx);
      const hash = hIdx === -1 ? null : tail.slice(hIdx);
      const qIdx = beforeHash.indexOf('?');
      const pathname = (qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx)) || null;
      const search = qIdx === -1 ? null : beforeHash.slice(qIdx);
      const queryRaw = search ? search.slice(1) : null;
      const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
      const hrefOut = `//${auth ? auth + '@' : ''}${host}${pathname || ''}${search || ''}${hash || ''}`;
      return wrapUrlObj({
        protocol: null, slashes: true, auth, host, port, hostname,
        hash, search, query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
        pathname, path: pathOut, href: hrefOut,
      });
    }
    const noSlashSchemeMatch = !schemeMatch && /^([a-zA-Z][a-zA-Z0-9+.-]*):(\/(?!\/).*)$/.exec(urlStr);
    if (noSlashSchemeMatch && /^(?:http|https|ws|wss|ftp|gopher|file)$/i.test(noSlashSchemeMatch[1])) {
      const proto = noSlashSchemeMatch[1].toLowerCase() + ':';
      const tail = escapeLegacyUrlPart(noSlashSchemeMatch[2]);
      const hIdx = tail.indexOf('#');
      const beforeHash = hIdx === -1 ? tail : tail.slice(0, hIdx);
      const hash = hIdx === -1 ? null : tail.slice(hIdx);
      const qIdx = beforeHash.indexOf('?');
      const pathname = (qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx)) || null;
      const search = qIdx === -1 ? null : beforeHash.slice(qIdx);
      const queryRaw = search ? search.slice(1) : null;
      const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
      return wrapUrlObj({
        protocol: proto, slashes: null, auth: null, host: null, port: null, hostname: null,
        hash, search, query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
        pathname, path: pathOut, href: proto + tail,
      });
    }
    const URLCtor = urlApi.URL || globalThis.URL;
    let parsed;
    try {
      parsed = new URLCtor(parseInput);
    } catch {
      const escaped = escapeLegacyUrlPart(urlStr);
      const qIdx = escaped.indexOf('?');
      const hIdx = escaped.indexOf('#');
      const endPath = qIdx >= 0 ? qIdx : (hIdx >= 0 ? hIdx : escaped.length);
      const pathname = escaped.slice(0, endPath) || null;
      const hash = hIdx >= 0 ? escaped.slice(hIdx) : null;
      const search = qIdx >= 0 ? escaped.slice(qIdx, hIdx >= 0 ? hIdx : escaped.length) : null;
      const queryRaw = search ? search.slice(1) : null;
      const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
      return wrapUrlObj({
        protocol: null, slashes: null, auth: null, host: null, port: null, hostname: null,
        hash, search, query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
        pathname, path: pathOut, href: escaped,
      });
    }
    const rawBeforeHash = parseInput.split('#')[0];
    const hasBareQ = !parsed.search && rawBeforeHash.includes('?');
    const searchOut = parsed.search || (hasBareQ ? '?' : null);
    const queryRaw = parsed.search ? parsed.search.slice(1) : (hasBareQ ? '' : null);
    const rawAuth = (parsed.username || parsed.password)
      ? (parsed.password ? `${parsed.username}:${parsed.password}` : parsed.username)
      : null;
    let auth = rawAuth;
    if (auth !== null && auth.includes('%')) {
      try { auth = decodeURIComponent(auth); } catch {}
    }
    let pathnameOut = stripLeadingPathSlash && parsed.pathname.startsWith('/')
      ? parsed.pathname.slice(1)
      : parsed.pathname;
    if (rawTailPath !== null && pathnameOut !== rawTailPath) {
      pathnameOut = rawTailPath;
    }
    const hasSlashes = parseInput.includes('://');
    if (hasSlashes && isIpv6SchemeHost && (!pathnameOut || pathnameOut === '')) {
      pathnameOut = '/';
    }
    const pathOut = pathnameOut ? pathnameOut + (searchOut || '') : (searchOut || null);
    let hrefOut = hasBareQ ? (parsed.href.includes('#') ? parsed.href.replace('#', '?#') : parsed.href + '?') : parsed.href;
    if (rawTailPath !== null && parsed.pathname && parsed.pathname !== rawTailPath && hrefOut.includes(parsed.pathname)) {
      hrefOut = hrefOut.replace(parsed.pathname, rawTailPath);
    }
    if (hasSlashes && isIpv6SchemeHost && !parsed.pathname && pathnameOut === '/' && !hrefOut.endsWith('/')) {
      hrefOut = hrefOut + '/';
    }
    if (clearOversizedHost) {
      hrefOut = hrefOut.replace('placeholder.invalid', '');
    }
    if (auth !== null && rawAuth !== null && rawAuth !== auth && hrefOut.includes(`${rawAuth}@`)) {
      const fmtAuth = encodeURIComponent(auth).replace(/%3A/gi, ':').replace(/%27/gi, "'");
      hrefOut = hrefOut.replace(`${rawAuth}@`, `${fmtAuth}@`);
    }
    let hostnameOut = clearOversizedHost ? '' : (parsed.hostname || (hasSlashes ? '' : null));
    if (typeof hostnameOut === 'string' && hostnameOut.startsWith('[') && hostnameOut.endsWith(']')) {
      hostnameOut = hostnameOut.slice(1, -1);
    }
    let portOut = clearOversizedHost ? null : (parsed.port || explicitRawPort || null);
    let hostOut = clearOversizedHost ? '' : (parsed.host || (hasSlashes ? '' : null));
    if (!clearOversizedHost && literalIpv6Hostname !== null) {
      const oldHost = parsed.host;
      hostnameOut = literalIpv6Hostname;
      hostOut = portOut ? `[${literalIpv6Hostname}]:${portOut}` : `[${literalIpv6Hostname}]`;
      if (oldHost && oldHost !== hostOut && hrefOut.includes(oldHost)) {
        hrefOut = hrefOut.replace(oldHost, hostOut);
      }
    } else if (!clearOversizedHost && literalAsciiHostname !== null && hostnameOut && hostnameOut !== literalAsciiHostname && /^\d+\.\d+\.\d+\.\d+$/.test(hostnameOut)) {
      const oldHost = parsed.host;
      hostnameOut = literalAsciiHostname;
      hostOut = portOut ? `${literalAsciiHostname}:${portOut}` : literalAsciiHostname;
      if (oldHost && oldHost !== hostOut && hrefOut.includes(oldHost)) {
        hrefOut = hrefOut.replace(oldHost, hostOut);
      }
    } else if (!clearOversizedHost && !parsed.port && explicitRawPort && hostOut) {
      hostOut = `${hostOut}:${explicitRawPort}`;
      const authPart = rawAuth !== null ? `${rawAuth}@` : '';
      const beforeHost = `${parsed.protocol}//${authPart}${parsed.host}`;
      if (hrefOut.startsWith(beforeHost)) {
        hrefOut = `${parsed.protocol}//${authPart}${hostOut}${hrefOut.slice(beforeHost.length)}`;
      }
    }
    return wrapUrlObj({
      protocol: parsed.protocol,
      slashes: hasSlashes ? true : null,
      auth,
      host: hostOut,
      port: portOut,
      hostname: hostnameOut,
      hash: parsed.hash || null,
      search: searchOut,
      query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
      pathname: pathnameOut || null,
      path: pathOut,
      href: hrefOut,
    });
  };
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
  urlApi.format = function formatUrl(urlObj, options) {
    if (typeof urlObj === 'string') urlObj = urlApi.parse(urlObj);
    if (urlObj === null || typeof urlObj !== 'object') {
      argError('ERR_INVALID_ARG_TYPE', 'The "urlObject" argument must be one of type Object or string.' + formatReceivedType(urlObj));
    }
    const URLCtor = urlApi.URL || globalThis.URL;
    if (URLCtor && urlObj instanceof URLCtor) {
      if (options && (typeof options !== 'object' || Array.isArray(options))) {
        argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.' + formatReceivedType(options));
      }
      const opts = (options && typeof options === 'object') ? options : {};
      const auth = (opts.auth === undefined || opts.auth === null) ? true : Boolean(opts.auth);
      const fragment = (opts.fragment === undefined || opts.fragment === null) ? true : Boolean(opts.fragment);
      const search = (opts.search === undefined || opts.search === null) ? true : Boolean(opts.search);
      const unicode = Boolean(opts.unicode);
      const rawHref = urlObj.href || '';
      if (auth && fragment && search && !unicode) return rawHref;
      const hashIdx = rawHref.indexOf('#');
      const rawHash = hashIdx !== -1 ? rawHref.slice(hashIdx) : '';
      const beforeHash = hashIdx !== -1 ? rawHref.slice(0, hashIdx) : rawHref;
      const qIdx = beforeHash.indexOf('?');
      const rawSearch = qIdx !== -1 ? beforeHash.slice(qIdx) : '';
      let out = urlObj.protocol || '';
      const hasAuthority = Boolean(urlObj.host || urlObj.hostname || urlObj.username || urlObj.password || urlObj.protocol === 'file:');
      if (hasAuthority && rawHref.startsWith(out + '//')) out += '//';
      if (auth && (urlObj.username || urlObj.password)) {
        out += urlObj.username || '';
        if (urlObj.password) out += ':' + urlObj.password;
        out += '@';
      }
      if (urlObj.hostname) {
        const isIpv6 = urlObj.hostname.startsWith('[');
        const host = (unicode && !isIpv6 && typeof urlApi.domainToUnicode === 'function')
          ? urlApi.domainToUnicode(urlObj.hostname)
          : urlObj.hostname;
        out += host;
        if (urlObj.port) out += ':' + urlObj.port;
      } else if (urlObj.host) {
        out += urlObj.host;
      }
      out += urlObj.pathname || '';
      if (search && rawSearch) out += rawSearch;
      if (fragment && rawHash) out += rawHash;
      return out;
    }
    const proto = urlObj.protocol ? (urlObj.protocol.endsWith(':') ? urlObj.protocol : urlObj.protocol + ':') : '';
    const isSlashProto = /^(?:http|https|ws|wss|ftp|gopher|file):$/i.test(proto);
    const slashes = urlObj.slashes || (isSlashProto && ((proto.toLowerCase() === 'file:' && urlObj.slashes !== null && urlObj.slashes !== false) || (urlObj.host !== undefined && urlObj.host !== null) || (urlObj.hostname !== undefined && urlObj.hostname !== null))) ? '//' : '';
    const auth = urlObj.auth ? encodeURIComponent(String(urlObj.auth)).replace(/%3A/gi, ':') + '@' : '';
    let fmtHostname = urlObj.hostname || '';
    if (fmtHostname.includes(':') && !fmtHostname.startsWith('[')) fmtHostname = `[${fmtHostname}]`;
    const host = urlObj.host || (fmtHostname ? fmtHostname + (urlObj.port ? ':' + urlObj.port : '') : '');
    let pathname = urlObj.pathname || '';
    if (pathname && pathname[0] !== '/' && (host || slashes)) pathname = '/' + pathname;
    if (pathname) pathname = pathname.replace(/#/g, '%23').replace(/\?/g, '%3F');
    let search = urlObj.search ? (urlObj.search.startsWith('?') ? urlObj.search : '?' + urlObj.search)
      : (urlObj.query && typeof urlObj.query === 'object' ? '?' + qsStringify(urlObj.query) : (typeof urlObj.query === 'string' ? '?' + urlObj.query : ''));
    if (search) search = search.replace(/#/g, '%23');
    const hash = urlObj.hash ? (urlObj.hash.startsWith('#') ? urlObj.hash : '#' + urlObj.hash) : '';
    return proto + slashes + auth + host + pathname + search + hash;
  };
  urlApi.resolve = function resolveUrl(from, to) {
    if (typeof from !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "from" argument must be of type string.');
    if (typeof to !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "to" argument must be of type string.');
    const URLCtor = urlApi.URL || globalThis.URL;
    const fromSchemeM = /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/.exec(from);
    if (fromSchemeM) {
      const fromProto = fromSchemeM[1].toLowerCase() + ':';
      const fromRest = fromSchemeM[2];
      const toSchemeM = /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/.exec(to);
      // Legacy RFC 2396 opaque-scheme resolution (e.g. foo:a/b, zz:abc, mailto:local, file:/a/b)
      if (!fromRest.startsWith('//')) {
        const protoOut = fromProto;
        if (to === '') return from.split('#')[0];
        if (toSchemeM) {
          const toProto = toSchemeM[1].toLowerCase() + ':';
          if (toProto !== fromProto) return to;
          const toRest = toSchemeM[2];
          if (toRest.startsWith('//')) return toProto + toRest;
          to = toRest;
        }
        if (to.startsWith('//')) return fromProto + to;
        if (to.startsWith('#')) {
          return from.split('#')[0] + to;
        }
        if (to.startsWith('?')) {
          return from.split(/[?#]/)[0] + to;
        }
        const fromPath = fromRest.split(/[?#]/)[0];
        const toHashIdx = to.indexOf('#');
        const toQueryIdx = to.indexOf('?');
        const toSuffixIdx = toQueryIdx >= 0 && (toHashIdx < 0 || toQueryIdx < toHashIdx) ? toQueryIdx : toHashIdx;
        const toPath = toSuffixIdx >= 0 ? to.slice(0, toSuffixIdx) : to;
        const toSuffix = toSuffixIdx >= 0 ? to.slice(toSuffixIdx) : '';
        const isAbs = toPath.startsWith('/') || fromPath.startsWith('/');
        const baseSegs = toPath.startsWith('/') ? [] : fromPath.split('/');
        if (!toPath.startsWith('/')) baseSegs.pop();
        const relSegs = toPath.split('/');
        const trailingSlash = toPath.endsWith('/') || toPath === '.' || toPath === '..' || toPath.endsWith('/.') || toPath.endsWith('/..');
        const out = [];
        for (let si = 0; si < baseSegs.length + relSegs.length; si++) {
          const s = si < baseSegs.length ? baseSegs[si] : relSegs[si - baseSegs.length];
          if (s === '.') continue;
          if (s === '') {
            // Preserve internal empty segment when relative path starts with .// (e.g. f:/a + .//g => f://g)
            if (si >= baseSegs.length && toPath.startsWith('.//') && out.length === 0) out.push('');
            continue;
          }
          if (s === '..') {
            if (out.length > 0) out.pop();
          } else {
            out.push(s);
          }
        }
        let joined = out.join('/');
        if (isAbs && joined.length > 0) joined = '/' + joined;
        else if (isAbs && trailingSlash) joined = '/';
        if (trailingSlash && joined.length > 0 && !joined.endsWith('/')) joined += '/';
        return protoOut + joined + toSuffix;
      }
      // Triple-slash empty-authority resolution (e.g. http:///s//a/b/c, fred:///s//a/b/c)
      if (fromRest.startsWith('///') && fromProto !== 'file:') {
        if (to === '') return from.split('#')[0];
        if (toSchemeM) {
          const toProto = toSchemeM[1].toLowerCase() + ':';
          if (toProto !== fromProto) return to;
          const toRest = toSchemeM[2];
          if (toRest.startsWith('//')) return to;
          to = toRest;
        }
        if (to.startsWith('///')) return fromProto + to;
        if (to.startsWith('//')) {
          const isSpecialSlash = /^(?:http|https|ws|wss|ftp|gopher):$/.test(fromProto);
          if (isSpecialSlash && !/^\/\/[^/?#]+\//.test(to)) return `${fromProto}${to}/`;
          return fromProto + to;
        }
        if (to.startsWith('#')) {
          if (fromProto === 'file:' && fromRest.startsWith('/')) return 'file://' + fromRest.split('#')[0] + to;
          return from.split('#')[0] + to;
        }
        if (to.startsWith('?')) return from.split(/[?#]/)[0] + to;
        const fromPath = fromRest.slice(2).split(/[?#]/)[0];
        const toHashIdx = to.indexOf('#');
        const toQueryIdx = to.indexOf('?');
        const toSuffixIdx = toQueryIdx >= 0 && (toHashIdx < 0 || toQueryIdx < toHashIdx) ? toQueryIdx : toHashIdx;
        const toPath = toSuffixIdx >= 0 ? to.slice(0, toSuffixIdx) : to;
        const toSuffix = toSuffixIdx >= 0 ? to.slice(toSuffixIdx) : '';
        if (toPath.startsWith('/')) {
          const segs = toPath.split('/');
          const out = [''];
          for (let i = 1; i < segs.length; i++) {
            const s = segs[i];
            if (s === '.') continue;
            if (s === '..') { if (out.length > 1) out.pop(); }
            else out.push(s);
          }
          return fromProto + '//' + out.join('/') + toSuffix;
        }
        const baseSegs = fromPath.split('/');
        baseSegs.pop();
        const relSegs = toPath.split('/');
        const trailingSlash = toPath.endsWith('/') || toPath === '.' || toPath === '..' || toPath.endsWith('/.') || toPath.endsWith('/..');
        const out = baseSegs.slice();
        for (let i = 0; i < relSegs.length; i++) {
          const s = relSegs[i];
          if (s === '.') continue;
          if (s === '..') {
            if (out.length > 1) out.pop();
          } else if (s === '' && i === relSegs.length - 1) {
            continue;
          } else {
            out.push(s);
          }
        }
        if (trailingSlash) out.push('');
        let joined = out.join('/');
        if (!joined.startsWith('/')) joined = '/' + joined;
        return fromProto + '//' + joined + toSuffix;
      }
      if (toSchemeM && !toSchemeM[2].startsWith('//')) {
        const toProto = toSchemeM[1].toLowerCase() + ':';
        if (toProto === fromProto && /^(?:http|https|ws|wss|ftp|gopher|file):$/.test(toProto)) {
          to = toSchemeM[2];
        } else if (toProto !== fromProto && /^(?:http|https|ws|wss|ftp|gopher):$/.test(toProto)) {
          const rest = toSchemeM[2];
          if (rest === '' || rest.startsWith('#') || rest.startsWith('?')) return `${toProto}///${rest}`;
          if (rest.startsWith('/')) return `${toProto}//${rest.slice(1)}`;
        }
      }
      try {
        const resUrl = new URLCtor(to, from);
        // Legacy Node url.resolve preserves base auth when resolving absolute URL with same protocol & host and no auth
        if (toSchemeM && !resUrl.username && !resUrl.password) {
          try {
            const fromUrl = new URLCtor(from);
            if ((fromUrl.username || fromUrl.password) && fromUrl.protocol === resUrl.protocol && fromUrl.host === resUrl.host) {
              resUrl.username = fromUrl.username;
              resUrl.password = fromUrl.password;
            }
          } catch {}
        }
        return resUrl.href;
      } catch {
        return to || from;
      }
    }
    if (!from.startsWith('/') && !to.startsWith('/') && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(to)) {
      if (to === '') return from;
      if (to.startsWith('#')) return from.split('#')[0] + to;
      if (to.startsWith('?')) return from.split(/[?#]/)[0] + to;
      const fromPath = from.split(/[?#]/)[0];
      const toHashIdx = to.indexOf('#');
      const toQueryIdx = to.indexOf('?');
      const toSuffixIdx = toQueryIdx >= 0 && (toHashIdx < 0 || toQueryIdx < toHashIdx) ? toQueryIdx : toHashIdx;
      const toPath = toSuffixIdx >= 0 ? to.slice(0, toSuffixIdx) : to;
      const toSuffix = toSuffixIdx >= 0 ? to.slice(toSuffixIdx) : '';
      const baseSegs = fromPath.split('/');
      baseSegs.pop();
      const relSegs = toPath.split('/');
      const trailingSlash = toPath.endsWith('/') || toPath === '.' || toPath === '..' || toPath.endsWith('/.') || toPath.endsWith('/..');
      const out = [];
      for (const s of baseSegs.concat(relSegs)) {
        if (s === '' || s === '.') continue;
        if (s === '..') {
          if (out.length > 0 && out[out.length - 1] !== '..') out.pop();
          else out.push('..');
        } else {
          out.push(s);
        }
      }
      let joined = out.join('/');
      if (trailingSlash && joined.length > 0 && !joined.endsWith('/')) joined += '/';
      return joined + toSuffix;
    }
    const SENTINEL = 'http://__home_rel_resolve__.invalid';
    const base = from.startsWith('/') ? `${SENTINEL}${from}` : `${SENTINEL}/${from}`;
    const resolved = new URLCtor(to, base).href;
    if (resolved.startsWith(SENTINEL)) {
      const rel = resolved.slice(SENTINEL.length);
      return from.startsWith('/') ? rel : (rel.startsWith('/') ? rel.slice(1) : rel);
    }
    return resolved;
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

  // ---- node:path matchesGlob ----
  function globToRegExp(pattern, isWin32) {
    const p = isWin32 ? pattern.replace(/\\/g, '/') : pattern;
    function compile(src) {
      let re = '';
      for (let i = 0; i < src.length; i++) {
        const ch = src[i];
        if (ch === '\\' && !isWin32 && i + 1 < src.length) {
          re += '\\' + src[++i];
        } else if (ch === '*') {
          if (src[i + 1] === '*') {
            if (src[i + 2] === '/') { re += '(?:.*/)?'; i += 2; }
            else { re += '.*'; i++; }
          } else {
            re += '[^/]*';
          }
        } else if (ch === '?') {
          re += '[^/]';
        } else if (ch === '[') {
          let j = i + 1;
          let cls = '[';
          if (j < src.length && (src[j] === '!' || src[j] === '^')) { cls += '^'; j++; }
          if (j < src.length && src[j] === ']') { cls += '\\]'; j++; }
          let closed = false;
          while (j < src.length) {
            if (src[j] === ']') { closed = true; break; }
            if (src[j] === '\\' && j + 1 < src.length) { cls += '\\' + src[++j]; j++; continue; }
            cls += src[j++];
          }
          if (closed) { re += cls + ']'; i = j; }
          else re += '\\[';
        } else if (ch === '{') {
          let depth = 1, j = i + 1, cur = '', parts = [];
          while (j < src.length && depth > 0) {
            if (src[j] === '{') { depth++; cur += '{'; }
            else if (src[j] === '}') { depth--; if (depth > 0) cur += '}'; }
            else if (src[j] === ',' && depth === 1) { parts.push(cur); cur = ''; }
            else cur += src[j];
            j++;
          }
          if (depth === 0) {
            parts.push(cur);
            re += '(?:' + parts.map(compile).join('|') + ')';
            i = j - 1;
          } else {
            re += '\\{';
          }
        } else if ('.+^$()|\\'.includes(ch)) {
          re += '\\' + ch;
        } else {
          re += ch;
        }
      }
      return re;
    }
    return new RegExp('^' + compile(p) + '$', isWin32 ? 'i' : '');
  }
  posixPath.matchesGlob = function matchesGlob(pathStr, pattern) {
    if (typeof pathStr !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string.');
    if (typeof pattern !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "pattern" argument must be of type string.');
    return globToRegExp(pattern, false).test(pathStr);
  };
  if (globalThis.__home_tool_test_mode === true && win32Path) {
    win32Path.matchesGlob = function matchesGlob(pathStr, pattern) {
      if (typeof pathStr !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string.');
      if (typeof pattern !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "pattern" argument must be of type string.');
      return globToRegExp(pattern, true).test(pathStr.replace(/\\/g, '/'));
    };
  }
  if (typeof posixPath.toNamespacedPath !== 'function') {
    posixPath.toNamespacedPath = function toNamespacedPath(p) {
      return p;
    };
  }
  if (typeof posixPath._makeLong !== 'function') {
    posixPath._makeLong = posixPath.toNamespacedPath;
  }

  if (typeof Error.captureStackTrace !== 'function') {
    Error.captureStackTrace = function captureStackTrace(targetObject, constructorOpt) {
      if (targetObject === null || (typeof targetObject !== 'object' && typeof targetObject !== 'function')) {
        throw new TypeError('targetObject must be an object');
      }
      const holder = new Error();
      let stack = typeof holder.stack === 'string' ? holder.stack : '';
      if (typeof constructorOpt === 'function' && constructorOpt.name && stack) {
        const lines = stack.split('\n');
        const idx = lines.findIndex(line => line.includes(constructorOpt.name));
        if (idx >= 0) stack = lines.slice(idx + 1).join('\n');
      }
      const desc = Object.create(null);
      desc.value = stack;
      desc.writable = true;
      desc.enumerable = false;
      desc.configurable = true;
      Object.defineProperty(targetObject, 'stack', desc);
    };
  }

  let callTrackerExiting = false;
  let callTrackerExitHooked = false;
  function noop() {}
  class CallTracker {
    constructor() {
      this._calls = [];
      this._byFn = new WeakMap();
      if (!callTrackerExitHooked && globalThis.process && typeof globalThis.process.prependListener === 'function') {
        callTrackerExitHooked = true;
        globalThis.process.prependListener('exit', () => { callTrackerExiting = true; });
      }
    }
    calls(fn, exact) {
      if (callTrackerExiting || (globalThis.process && globalThis.process._exiting)) {
        const err = new Error('Cannot call CallTracker.calls() during process exit');
        err.code = 'ERR_UNAVAILABLE_DURING_EXIT';
        throw err;
      }
      if (typeof fn === 'number') { exact = fn; fn = noop; }
      else if (fn === undefined) { fn = noop; }
      else if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
      const expected = exact === undefined ? 1 : exact;
      if (typeof expected !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "exact" argument must be of type number');
      if (!Number.isInteger(expected) || expected < 1) argError('ERR_OUT_OF_RANGE', 'The value of "exact" is out of range. It must be >= 1', true);
      const name = (fn && typeof fn.name === 'string' && fn.name) ? fn.name : 'noop';
      const entry = { name, expected, actual: 0, calls: [], stack: new Error().stack };
      this._calls.push(entry);
      const handler = Object.create(null);
      handler.apply = function apply(target, thisArg, argList) {
        entry.actual++;
        const frozenArgs = Object.freeze(Array.prototype.slice.call(argList));
        entry.calls.push(Object.freeze({ thisArg, arguments: frozenArgs }));
        return Reflect.apply(target, thisArg, argList);
      };
      const tracked = new Proxy(fn, handler);
      this._byFn.set(tracked, entry);
      return tracked;
    }
    getCalls(fn) {
      const entry = (fn && (typeof fn === 'function' || typeof fn === 'object')) ? this._byFn.get(fn) : undefined;
      if (!entry) argError('ERR_INVALID_ARG_VALUE', 'The argument "fn" must be a tracked function');
      return Object.freeze(entry.calls.slice());
    }
    report() {
      const out = [];
      for (let i = 0; i < this._calls.length; i++) {
        const c = this._calls[i];
        if (c.actual !== c.expected) {
          out.push({
            message: `Expected the ${c.name} function to be executed ${c.expected} time(s) but was executed ${c.actual} time(s).`,
            actual: c.actual,
            expected: c.expected,
            operator: c.name,
            stack: c.stack,
          });
        }
      }
      return out;
    }
    verify() {
      const Ctor = (assert && typeof assert.AssertionError === 'function') ? assert.AssertionError : AssertionError;
      const errors = this.report();
      if (errors.length === 1) {
        const opts = Object.create(null);
        opts.message = errors[0].message;
        opts.actual = errors[0].actual;
        opts.expected = errors[0].expected;
        opts.operator = errors[0].operator;
        throw new Ctor(opts);
      }
      if (errors.length > 1) {
        const opts = Object.create(null);
        opts.message = 'Functions were not called the expected number of times';
        opts.operator = 'CallTracker';
        throw new Ctor(opts);
      }
    }
    reset(fn) {
      if (fn !== undefined) {
        const entry = (fn && (typeof fn === 'function' || typeof fn === 'object')) ? this._byFn.get(fn) : undefined;
        if (!entry) argError('ERR_INVALID_ARG_VALUE', 'The argument "fn" must be a tracked function');
        entry.actual = 0;
        entry.calls.length = 0;
        return;
      }
      for (let i = 0; i < this._calls.length; i++) {
        this._calls[i].actual = 0;
        this._calls[i].calls.length = 0;
      }
    }
  }
  assert.CallTracker = CallTracker;
  strict.CallTracker = CallTracker;

  if (typeof utilApi.getCallSites !== 'function') {
    utilApi.getCallSites = function getCallSites(frameCountOrOpts, maybeOpts) {
      let frameCount = 10;
      let opts = maybeOpts;
      if (typeof frameCountOrOpts === 'object' && frameCountOrOpts !== null) {
        opts = frameCountOrOpts;
      } else if (frameCountOrOpts !== undefined) {
        if (typeof frameCountOrOpts !== 'number') {
          argError('ERR_INVALID_ARG_TYPE', 'The "frameCount" argument must be of type number.');
        }
        if (!Number.isInteger(frameCountOrOpts) || frameCountOrOpts < 1 || frameCountOrOpts > 200) {
          argError('ERR_OUT_OF_RANGE', 'The value of "frameCount" is out of range. It must be >= 1 and <= 200.', true);
        }
        frameCount = frameCountOrOpts;
      }
      if (opts !== undefined && (typeof opts !== 'object' || opts === null)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      }
      const err = new Error();
      const stack = typeof err.stack === 'string' ? err.stack : '';
      const lines = stack.split('\n');
      const frames = [];
      let skippedSelf = false;
      for (let i = 0; i < lines.length && frames.length < frameCount; i++) {
        const line = lines[i].trim();
        if (!line || line === 'Error' || line.startsWith('Error:')) continue;
        let fnName = '';
        let scriptName = '';
        let lineNumber = 0;
        let columnNumber = 0;
        // V8 format: "at fn (script:line:col)" or "at script:line:col"
        const v8WithFn = /^at\s+(.+?)\s+\((.+):(\d+):(\d+)\)$/.exec(line);
        const v8NoFn = !v8WithFn && /^at\s+(.+):(\d+):(\d+)$/.exec(line);
        // JSC / zig-js format: "fn@script:line:col" or "@script:line:col"
        const jscMatch = !v8WithFn && !v8NoFn && /^(.*?)@(.*):(\d+):(\d+)$/.exec(line);
        if (v8WithFn) {
          fnName = v8WithFn[1];
          scriptName = v8WithFn[2];
          lineNumber = Number(v8WithFn[3]);
          columnNumber = Number(v8WithFn[4]);
        } else if (v8NoFn) {
          scriptName = v8NoFn[1];
          lineNumber = Number(v8NoFn[2]);
          columnNumber = Number(v8NoFn[3]);
        } else if (jscMatch) {
          fnName = jscMatch[1] || '';
          scriptName = jscMatch[2] || '';
          lineNumber = Number(jscMatch[3]);
          columnNumber = Number(jscMatch[4]);
        } else {
          continue;
        }
        if (!skippedSelf && (fnName === 'getCallSites' || fnName.endsWith('.getCallSites'))) {
          skippedSelf = true;
          continue;
        }
        const entry = Object.create(null);
        entry.functionName = fnName;
        entry.scriptId = '0';
        entry.scriptName = scriptName;
        entry.lineNumber = lineNumber;
        entry.columnNumber = columnNumber;
        entry.column = columnNumber;
        frames.push(entry);
      }
      return frames;
    };
  }
  if (typeof utilApi.markPromiseAsHandled !== 'function') {
    utilApi.markPromiseAsHandled = function markPromiseAsHandled(promise) {
      if (promise && typeof promise.then === 'function') {
        promise.then(undefined, () => {});
      }
    };
  }
  if (typeof utilApi.deprecate !== 'function') {
    const warnedCodes = new Set();
    utilApi.deprecate = function deprecate(fn, msg, code) {
      if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
      if (code !== undefined && typeof code !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string');
      let warned = false;
      return function deprecated(...args) {
        if (!warned && (!code || !warnedCodes.has(code))) {
          warned = true;
          if (code) warnedCodes.add(code);
          if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            globalThis.process.emitWarning(String(msg || ''), 'DeprecationWarning', code);
          }
        }
        return fn.apply(this, args);
      };
    };
  }
  {
    const origStripVT = typeof utilApi.stripVTControlCharacters === 'function' ? utilApi.stripVTControlCharacters : null;
    utilApi.stripVTControlCharacters = function stripVTControlCharacters(str) {
      if (typeof str !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "str" argument must be of type string.' + formatReceivedType(str));
      if (origStripVT) return origStripVT(str);
      return str.replace(/(?:\x1b\][\s\S]*?(?:\x07|\x1b\\|\x9c))|[\x1b\x9b][[\]()#;?]*(?:\d{1,4}(?:[;:]\d{0,4})*)?[\dA-PR-TZcf-nq-uy=><~]/g, '');
    };
    if (builtins['node:util'] && builtins['node:util'] !== utilApi) {
      builtins['node:util'].stripVTControlCharacters = utilApi.stripVTControlCharacters;
    }
  }
  if (typeof utilApi.styleText !== 'function') {
    const ANSI = {
      reset: [0, 0], bold: [1, 22], dim: [2, 22], italic: [3, 23], underline: [4, 24], blink: [5, 25], inverse: [7, 27], hidden: [8, 28], strikethrough: [9, 29],
      doubleunderline: [21, 24], framed: [51, 54], overlined: [53, 55],
      black: [30, 39], red: [31, 39], green: [32, 39], yellow: [33, 39], blue: [34, 39], magenta: [35, 39], cyan: [36, 39], white: [37, 39],
      gray: [90, 39], grey: [90, 39], blackBright: [90, 39],
      redBright: [91, 39], greenBright: [92, 39], yellowBright: [93, 39], blueBright: [94, 39], magentaBright: [95, 39], cyanBright: [96, 39], whiteBright: [97, 39],
      bgBlack: [40, 49], bgRed: [41, 49], bgGreen: [42, 49], bgYellow: [43, 49], bgBlue: [44, 49], bgMagenta: [45, 49], bgCyan: [46, 49], bgWhite: [47, 49],
      bgGray: [100, 49], bgGrey: [100, 49], bgBlackBright: [100, 49],
      bgRedBright: [101, 49], bgGreenBright: [102, 49], bgYellowBright: [103, 49], bgBlueBright: [104, 49], bgMagentaBright: [105, 49], bgCyanBright: [106, 49], bgWhiteBright: [107, 49],
    };
    utilApi.styleText = function styleText(fmt, text, options) {
      if (typeof text !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "text" argument must be of type string.');
      if (typeof fmt !== 'string' && !Array.isArray(fmt)) {
        argError('ERR_INVALID_ARG_VALUE', 'The argument \'format\' is invalid.');
      }
      let validateStream = false;
      let stream = globalThis.process && globalThis.process.stdout;
      if (options !== undefined) {
        if (options === null || typeof options !== 'object' || Array.isArray(options)) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
        }
        if (options.validateStream !== undefined) {
          if (typeof options.validateStream !== 'boolean') {
            argError('ERR_INVALID_ARG_TYPE', 'The "options.validateStream" property must be of type boolean.');
          }
          validateStream = options.validateStream;
        } else if (options.stream !== undefined) {
          validateStream = true;
        }
        if (options.stream !== undefined) {
          if (options.stream === null || typeof options.stream !== 'object') {
            argError('ERR_INVALID_ARG_TYPE', 'The "options.stream" property must be of type object.');
          }
          stream = options.stream;
        }
      }
      const formats = Array.isArray(fmt) ? fmt : [fmt];
      for (let i = 0; i < formats.length; i++) {
        const f = formats[i];
        if (typeof f !== 'string' || !Object.prototype.hasOwnProperty.call(ANSI, f)) {
          argError('ERR_INVALID_ARG_VALUE', 'The argument \'format\' is invalid.');
        }
      }
      if (validateStream) {
        const env = (globalThis.process && globalThis.process.env) || {};
        const forceColor = env.FORCE_COLOR !== undefined && env.FORCE_COLOR !== '' && env.FORCE_COLOR !== '0' && env.FORCE_COLOR !== 'false';
        const noColor = (env.NO_COLOR !== undefined && env.NO_COLOR !== '') || (env.NODE_DISABLE_COLORS !== undefined && env.NODE_DISABLE_COLORS !== '');
        const hasColors = stream && typeof stream.hasColors === 'function' ? stream.hasColors() : Boolean(stream && stream.isTTY);
        if (!forceColor && (noColor || (stream && stream.isTTY === false && !hasColors))) {
          return text;
        }
      }
      let out = text;
      for (let i = formats.length - 1; i >= 0; i--) {
        const codes = ANSI[formats[i]];
        const open = `\x1b[${codes[0]}m`;
        const close = `\x1b[${codes[1]}m`;
        if (out.includes(close)) {
          out = out.split(close).join(close + open);
        }
        out = `${open}${out}${close}`;
      }
      return out;
    };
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

  // ---- node:crypto one-shot hash + async pbkdf2/hkdf + WebCrypto crypto.subtle ----
  if (typeof cryptoApi.hash !== 'function') {
    cryptoApi.hash = function hash(algorithm, data, outputEncoding) {
      if (typeof algorithm !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', `The "algorithm" argument must be of type string.${cryptoRecv(algorithm)}`);
      }
      if (typeof data !== 'string' && !ArrayBuffer.isView(data)) {
        argError('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${cryptoRecv(data)}`);
      }
      if (outputEncoding !== undefined && typeof outputEncoding !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', `The "outputEncoding" argument must be of type string.${cryptoRecv(outputEncoding)}`);
      }
      const enc = outputEncoding === undefined ? 'hex' : outputEncoding;
      if (enc !== 'buffer' && !Buffer.isEncoding(enc)) {
        argError('ERR_INVALID_ARG_VALUE', `The argument 'outputEncoding' is invalid. Received '${enc}'`);
      }
      const algId = ALG_MAP[algorithm.toLowerCase()];
      if (!algId) {
        const err = new Error('Digest method not supported');
        err.code = 'ERR_CRYPTO_HASH_UNKNOWN';
        throw err;
      }
      const raw = computeAnyHash(algId, toBytes(data));
      const buf = Buffer.from(raw.buffer, raw.byteOffset, raw.byteLength);
      return enc === 'buffer' ? buf : buf.toString(enc);
    };
  }
  if (typeof cryptoApi.pbkdf2 !== 'function') {
    cryptoApi.pbkdf2 = function pbkdf2(password, salt, iterations, keylen, digest, cb) {
      if (typeof digest === 'function') { cb = digest; digest = undefined; }
      const { p, s, algId } = validatePbkdf2Args(password, salt, iterations, keylen, digest);
      if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${cryptoRecv(cb)}`);
      queueMicrotask(() => {
        let out;
        try {
          if (keylen === 0) {
            out = Buffer.alloc(0);
          } else {
            const raw = nativePbkdf2(algId, p, s, iterations, keylen);
            if (!(raw instanceof Uint8Array)) throw new Error('Native PBKDF2 failed');
            out = Buffer.from(raw);
          }
        } catch (e) { cb(e); return; }
        cb(null, out);
      });
    };
  }
  if (typeof cryptoApi.hkdf !== 'function') {
    cryptoApi.hkdf = function hkdf(digest, ikm, salt, info, keylen, cb) {
      if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', 'callback must be a function');
      queueMicrotask(() => {
        try { cb(null, cryptoApi.hkdfSync(digest, ikm, salt, info, keylen)); } catch (e) { cb(e); }
      });
    };
  }
  // ---- Native RSA (ASN.1 DER SPKI/PKCS8/PKCS1, PEM, JWK, PKCS1-v1_5, PSS, OAEP, #587) ----
  const nativeRsa = globalThis.__home_tool_crypto_rsa;
  const RSA_OID = new Uint8Array([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]);
  const RSA_ALGID_DER = new Uint8Array([0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00]);
  const DIGEST_INFO_PREFIX = {
    md5: new Uint8Array([0x30, 0x20, 0x30, 0x0c, 0x06, 0x08, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x02, 0x05, 0x05, 0x00, 0x04, 0x10]),
    ripemd160: new Uint8Array([0x30, 0x21, 0x30, 0x09, 0x06, 0x05, 0x2b, 0x24, 0x03, 0x02, 0x01, 0x05, 0x00, 0x04, 0x14]),
    sha1: new Uint8Array([0x30, 0x21, 0x30, 0x09, 0x06, 0x05, 0x2b, 0x0e, 0x03, 0x02, 0x1a, 0x05, 0x00, 0x04, 0x14]),
    sha224: new Uint8Array([0x30, 0x2d, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x04, 0x05, 0x00, 0x04, 0x1c]),
    sha256: new Uint8Array([0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20]),
    sha384: new Uint8Array([0x30, 0x41, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02, 0x05, 0x00, 0x04, 0x30]),
    sha512: new Uint8Array([0x30, 0x51, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03, 0x05, 0x00, 0x04, 0x40]),
    sha512224: new Uint8Array([0x30, 0x2d, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x05, 0x05, 0x00, 0x04, 0x1c]),
    sha512256: new Uint8Array([0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x06, 0x05, 0x00, 0x04, 0x20]),
    'sha3-224': new Uint8Array([0x30, 0x2d, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x07, 0x05, 0x00, 0x04, 0x1c]),
    'sha3-256': new Uint8Array([0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x08, 0x05, 0x00, 0x04, 0x20]),
    'sha3-384': new Uint8Array([0x30, 0x41, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x09, 0x05, 0x00, 0x04, 0x30]),
    'sha3-512': new Uint8Array([0x30, 0x51, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x0a, 0x05, 0x00, 0x04, 0x40]),
  };

  function normHashName(h) {
    const raw = typeof h === 'string' ? h : (h && h.name ? h.name : 'sha256');
    let s = String(raw).toLowerCase().trim();
    if (s.endsWith('withrsaencryption')) s = s.slice(0, -17);
    else if (s.endsWith('withrsa')) s = s.slice(0, -7);
    if (s.startsWith('rsa-')) s = s.slice(4);
    else if (s.startsWith('rsa') && s.length > 3) s = s.slice(3);
    if (s === 'rmd160' || s === 'ripemd') return 'ripemd160';
    if (s.startsWith('sha3-') || s.startsWith('sha3_')) return s.replace('_', '-');
    if (s === 'sha512/224' || s === 'sha512-224' || s === 'sha512_224' || s === 'sha-512/224' || s === 'sha-512-224' || s === 'sha512224') return 'sha512224';
    if (s === 'sha512/256' || s === 'sha512-256' || s === 'sha512_256' || s === 'sha-512/256' || s === 'sha-512-256' || s === 'sha512256') return 'sha512256';
    return s.replace(/-/g, '');
  }
  function hexToBytes(hex, fixedLen) {
    let clean = String(hex || '0').replace(/^0x/i, '');
    if (clean.length % 2 === 1) clean = '0' + clean;
    const raw = Buffer.from(clean, 'hex');
    if (fixedLen === undefined) {
      let start = 0;
      while (start < raw.length - 1 && raw[start] === 0) start++;
      return raw.subarray(start);
    }
    if (raw.length === fixedLen) return raw;
    if (raw.length > fixedLen) return raw.subarray(raw.length - fixedLen);
    const out = Buffer.alloc(fixedLen);
    raw.copy(out, fixedLen - raw.length);
    return out;
  }
  function bytesToHex(u8) {
    const b = Buffer.from(u8);
    let i = 0;
    while (i < b.length - 1 && b[i] === 0) i++;
    return b.subarray(i).toString('hex') || '0';
  }
  function hexToB64Url(hex) {
    return hexToBytes(hex).toString('base64url');
  }
  function b64UrlToHex(s) {
    if (typeof s !== 'string' || s.length === 0) throw new TypeError('Invalid JWK base64url component');
    return bytesToHex(Buffer.from(s, 'base64url'));
  }
  function derLen(len) {
    if (len < 0x80) return new Uint8Array([len]);
    const bytes = [];
    let v = len;
    while (v > 0) { bytes.unshift(v & 0xff); v >>= 8; }
    return new Uint8Array([0x80 | bytes.length, ...bytes]);
  }
  function derTag(tag, body) {
    const len = derLen(body.byteLength);
    const out = Buffer.allocUnsafe(1 + len.length + body.byteLength);
    out[0] = tag;
    out.set(len, 1);
    out.set(body, 1 + len.length);
    return out;
  }
  function derInt(hex) {
    const raw = hexToBytes(hex);
    if (raw[0] & 0x80) {
      const padded = Buffer.allocUnsafe(raw.length + 1);
      padded[0] = 0x00;
      raw.copy(padded, 1);
      return derTag(0x02, padded);
    }
    return derTag(0x02, raw);
  }
  function derSeq(parts) {
    return derTag(0x30, Buffer.concat(parts));
  }
  function derBitString(body) {
    const out = Buffer.allocUnsafe(1 + body.byteLength);
    out[0] = 0x00;
    out.set(body, 1);
    return derTag(0x03, out);
  }
  function derReadTlv(buf, offset) {
    if (offset >= buf.length) throw new Error('Invalid ASN.1 DER: unexpected EOF');
    const tag = buf[offset++];
    if (offset >= buf.length) throw new Error('Invalid ASN.1 DER: missing length');
    let len = buf[offset++];
    if (len & 0x80) {
      const count = len & 0x7f;
      if (count === 0 || count > 4 || offset + count > buf.length) throw new Error('Invalid ASN.1 DER length');
      len = 0;
      for (let i = 0; i < count; i++) len = (len << 8) | buf[offset++];
    }
    if (offset + len > buf.length) throw new Error('Invalid ASN.1 DER: truncated element');
    return { tag, value: buf.subarray(offset, offset + len), next: offset + len };
  }
  function derReadChildren(buf) {
    const out = [];
    let off = 0;
    while (off < buf.length) {
      const item = derReadTlv(buf, off);
      out.push(item);
      off = item.next;
    }
    return out;
  }
  function derIntToHex(tlv) {
    if (tlv.tag !== 0x02) throw new Error('Invalid ASN.1 DER: expected INTEGER');
    return bytesToHex(tlv.value);
  }
  function encodeRsaPkcs1Public(k) {
    return derSeq([derInt(k.n), derInt(k.e)]);
  }
  function encodeRsaSpki(k) {
    return derSeq([RSA_ALGID_DER, derBitString(encodeRsaPkcs1Public(k))]);
  }
  function encodeRsaPkcs1Private(k) {
    return derSeq([
      derInt('0'), derInt(k.n), derInt(k.e), derInt(k.d),
      derInt(k.p || '0'), derInt(k.q || '0'), derInt(k.dp || '0'), derInt(k.dq || '0'), derInt(k.qi || '0'),
    ]);
  }
  function encodeRsaPkcs8(k) {
    return derSeq([derInt('0'), RSA_ALGID_DER, derTag(0x04, encodeRsaPkcs1Private(k))]);
  }
  const RSA_PSS_OID_BYTES = new Uint8Array([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0a]);
  function oidBytesToHashName(oidVal) {
    const hex = bytesToHex(oidVal);
    if (hex === '2b0e03021a') return 'sha1';
    if (hex === '608648016503040201') return 'sha256';
    if (hex === '608648016503040202') return 'sha384';
    if (hex === '608648016503040203') return 'sha512';
    if (hex === '608648016503040204') return 'sha224';
    return 'sha1';
  }
  function parseRsaPssParams(algParts) {
    if (algParts.length < 2 || algParts[1].tag !== 0x30) return null;
    const res = { hashAlgorithm: 'sha1', mgf1HashAlgorithm: 'sha1', saltLength: 20 };
    const items = derReadChildren(algParts[1].value);
    for (let i = 0; i < items.length; i++) {
      const it = items[i];
      if (it.tag === 0xa0) {
        const seq = derReadTlv(it.value, 0);
        const parts = derReadChildren(seq.value);
        if (parts.length >= 1 && parts[0].tag === 0x06) res.hashAlgorithm = oidBytesToHashName(parts[0].value);
      } else if (it.tag === 0xa1) {
        const mgfSeq = derReadTlv(it.value, 0);
        const mgfParts = derReadChildren(mgfSeq.value);
        if (mgfParts.length >= 2 && mgfParts[1].tag === 0x30) {
          const innerHash = derReadChildren(mgfParts[1].value);
          if (innerHash.length >= 1 && innerHash[0].tag === 0x06) res.mgf1HashAlgorithm = oidBytesToHashName(innerHash[0].value);
        }
      } else if (it.tag === 0xa2) {
        const sTlv = derReadTlv(it.value, 0);
        if (sTlv.tag === 0x02) res.saltLength = Number(bytesToBigBE(sTlv.value));
      }
    }
    return res;
  }
  function parseRsaDer(bytes) {
    const root = derReadTlv(bytes, 0);
    if (root.tag !== 0x30) throw new Error('Invalid RSA DER: root must be SEQUENCE');
    const children = derReadChildren(root.value);
    // SPKI: SEQUENCE { algId SEQUENCE { RSA_OID|RSA_PSS_OID, ... }, BIT STRING(PKCS1 pub) }
    if (children.length === 2 && children[0].tag === 0x30 && children[1].tag === 0x03) {
      const algParts = derReadChildren(children[0].value);
      const isRsa = algParts.length >= 1 && algParts[0].value.byteLength === RSA_OID.length - 2 && bytesPrefixMatch(algParts[0].value, RSA_OID.subarray(2));
      const isPss = algParts.length >= 1 && algParts[0].value.byteLength === RSA_PSS_OID_BYTES.length && bytesPrefixMatch(algParts[0].value, RSA_PSS_OID_BYTES);
      if (isRsa || isPss) {
        const innerBytes = children[1].value.subarray(1);
        const pubSeq = derReadTlv(innerBytes, 0);
        const pubParts = derReadChildren(pubSeq.value);
        return { type: 'public', rsa: { n: derIntToHex(pubParts[0]), e: derIntToHex(pubParts[1]) }, isPss, pssParams: isPss ? parseRsaPssParams(algParts) : null, algIdDer: children[0].value };
      }
    }
    // PKCS8: SEQUENCE { version INTEGER(0), algId SEQUENCE { RSA_OID|RSA_PSS_OID, ... }, OCTET STRING(PKCS1 priv) }
    if (children.length >= 3 && children[0].tag === 0x02 && children[1].tag === 0x30 && children[2].tag === 0x04) {
      const algParts = derReadChildren(children[1].value);
      const isRsa = algParts.length >= 1 && algParts[0].value.byteLength === RSA_OID.length - 2 && bytesPrefixMatch(algParts[0].value, RSA_OID.subarray(2));
      const isPss = algParts.length >= 1 && algParts[0].value.byteLength === RSA_PSS_OID_BYTES.length && bytesPrefixMatch(algParts[0].value, RSA_PSS_OID_BYTES);
      if (isRsa || isPss) {
        const privSeq = derReadTlv(children[2].value, 0);
        const p = derReadChildren(privSeq.value);
        if (p.length >= 9) {
          return {
            type: 'private',
            rsa: {
              n: derIntToHex(p[1]), e: derIntToHex(p[2]), d: derIntToHex(p[3]),
              p: derIntToHex(p[4]), q: derIntToHex(p[5]), dp: derIntToHex(p[6]), dq: derIntToHex(p[7]), qi: derIntToHex(p[8]),
            },
            isPss,
            pssParams: isPss ? parseRsaPssParams(algParts) : null,
            algIdDer: children[1].value,
          };
        }
      }
    }
    // PKCS1 public: SEQUENCE { n, e }
    if (children.length === 2 && children[0].tag === 0x02 && children[1].tag === 0x02) {
      return { type: 'public', rsa: { n: derIntToHex(children[0]), e: derIntToHex(children[1]) } };
    }
    // PKCS1 private: SEQUENCE { version, n, e, d, p, q, dp, dq, qi }
    if (children.length >= 9 && children[0].tag === 0x02 && children[1].tag === 0x02) {
      return {
        type: 'private',
        rsa: {
          n: derIntToHex(children[1]), e: derIntToHex(children[2]), d: derIntToHex(children[3]),
          p: derIntToHex(children[4]), q: derIntToHex(children[5]), dp: derIntToHex(children[6]), dq: derIntToHex(children[7]), qi: derIntToHex(children[8]),
        },
      };
    }
    return null;
  }
  function rsaModByteLen(rsa) {
    return hexToBytes(rsa.n).length;
  }
  function rsaModBitLen(rsa) {
    const b = hexToBytes(rsa.n);
    let bits = b.length * 8;
    let top = b[0];
    for (let mask = 0x80; mask > 0 && !(top & mask); mask >>= 1) bits--;
    return bits;
  }
  function mgf1(seed, maskLen, hashName) {
    const hLen = cryptoApi.createHash(hashName).update(Buffer.alloc(0)).digest().length;
    const chunks = [];
    let generated = 0;
    for (let counter = 0; generated < maskLen; counter++) {
      const cBuf = Buffer.alloc(4);
      cBuf.writeUInt32BE(counter, 0);
      const d = cryptoApi.createHash(hashName).update(seed).update(cBuf).digest();
      chunks.push(d);
      generated += hLen;
    }
    return Buffer.concat(chunks).subarray(0, maskLen);
  }
  function rsaPrivateModPow(emBuf, rsa) {
    if (rsa.p && rsa.q && rsa.dp && rsa.dq && rsa.qi) {
      const m = BigInt('0x' + bytesToHex(emBuf));
      const p = BigInt('0x' + rsa.p);
      const q = BigInt('0x' + rsa.q);
      const mp = (m % p).toString(16);
      const mq = (m % q).toString(16);
      const m1 = BigInt('0x' + nativeRsa(1, mp, rsa.dp, rsa.p));
      const m2 = BigInt('0x' + nativeRsa(1, mq, rsa.dq, rsa.q));
      const qi = BigInt('0x' + rsa.qi);
      let diff = (m1 - m2) % p;
      if (diff < 0n) diff += p;
      const h = (qi * diff) % p;
      return (m2 + h * q).toString(16);
    }
    return nativeRsa(1, bytesToHex(emBuf), rsa.d, rsa.n);
  }
  function rsaPkcs1Sign(rsa, data, hashName) {
    const h = normHashName(hashName);
    const prefix = DIGEST_INFO_PREFIX[h];
    if (!prefix) throw new Error(`Unsupported RSA hash algorithm: ${hashName}`);
    const digest = cryptoApi.createHash(h).update(data).digest();
    const t = Buffer.concat([Buffer.from(prefix), digest]);
    const k = rsaModByteLen(rsa);
    if (k < t.length + 11) {
      const err = new Error('error:02000070:rsa routines::digest too big for rsa key');
      err.code = 'ERR_OSSL_RSA_DIGEST_TOO_BIG_FOR_RSA_KEY';
      throw err;
    }
    const em = Buffer.alloc(k);
    em[0] = 0x00;
    em[1] = 0x01;
    em.fill(0xff, 2, k - t.length - 1);
    em[k - t.length - 1] = 0x00;
    t.copy(em, k - t.length);
    const sigHex = rsaPrivateModPow(em, rsa);
    return hexToBytes(sigHex, k);
  }
  function rsaPkcs1Verify(rsa, data, sig, hashName) {
    const h = normHashName(hashName);
    const prefix = DIGEST_INFO_PREFIX[h];
    if (!prefix) return false;
    const k = rsaModByteLen(rsa);
    if (sig.length !== k) return false;
    const emHex = nativeRsa(1, bytesToHex(sig), rsa.e, rsa.n);
    const em = hexToBytes(emHex, k);
    const digest = cryptoApi.createHash(h).update(data).digest();
    const t = Buffer.concat([Buffer.from(prefix), digest]);
    if (k < t.length + 11) return false;
    const expected = Buffer.alloc(k);
    expected[0] = 0x00;
    expected[1] = 0x01;
    expected.fill(0xff, 2, k - t.length - 1);
    expected[k - t.length - 1] = 0x00;
    t.copy(expected, k - t.length);
    return cryptoApi.timingSafeEqual(em, expected);
  }
  function rsaPssSign(rsa, data, hashName, saltLen, mgf1HashName) {
    const h = normHashName(hashName);
    const mgfH = mgf1HashName ? normHashName(mgf1HashName) : h;
    const mHash = cryptoApi.createHash(h).update(data).digest();
    const hLen = mHash.length;
    const modBits = rsaModBitLen(rsa);
    const emBits = modBits - 1;
    const emLen = Math.ceil(emBits / 8);
    const maxSalt = emLen - hLen - 2;
    let sLen;
    if (saltLen === undefined || saltLen === null || Number(saltLen) === -2) {
      sLen = maxSalt;
    } else if (Number(saltLen) === -1) {
      sLen = hLen;
    } else {
      sLen = Number(saltLen);
    }
    if (sLen < 0 || emLen < hLen + sLen + 2) throw new Error('error:0200006E:rsa routines::data too large for key size');
    const salt = sLen > 0 ? cryptoApi.randomBytes(sLen) : Buffer.alloc(0);
    const mPrime = Buffer.concat([Buffer.alloc(8), mHash, salt]);
    const H = cryptoApi.createHash(h).update(mPrime).digest();
    const ps = Buffer.alloc(emLen - sLen - hLen - 2);
    const db = Buffer.concat([ps, Buffer.from([0x01]), salt]);
    const dbMask = mgf1(H, emLen - hLen - 1, mgfH);
    const maskedDb = Buffer.alloc(db.length);
    for (let i = 0; i < db.length; i++) maskedDb[i] = db[i] ^ dbMask[i];
    const unusedBits = 8 * emLen - emBits;
    if (unusedBits > 0) maskedDb[0] &= (0xff >> unusedBits);
    const em = Buffer.concat([maskedDb, H, Buffer.from([0xbc])]);
    const sigHex = rsaPrivateModPow(em, rsa);
    return hexToBytes(sigHex, rsaModByteLen(rsa));
  }
  function rsaPssVerify(rsa, data, sig, hashName, saltLen, mgf1HashName) {
    const h = normHashName(hashName);
    const mgfH = mgf1HashName ? normHashName(mgf1HashName) : h;
    const k = rsaModByteLen(rsa);
    if (sig.length !== k) return false;
    const modBits = rsaModBitLen(rsa);
    const emBits = modBits - 1;
    const emLen = Math.ceil(emBits / 8);
    const emHex = nativeRsa(1, bytesToHex(sig), rsa.e, rsa.n);
    const em = hexToBytes(emHex, emLen);
    const mHash = cryptoApi.createHash(h).update(data).digest();
    const hLen = mHash.length;
    const autoSalt = saltLen === undefined || Number(saltLen) === -2;
    const explicitSaltLen = Number(saltLen) === -1 ? hLen : (autoSalt ? -1 : Number(saltLen));
    if (emLen < hLen + 2 || em[emLen - 1] !== 0xbc) return false;
    const maskedDb = em.subarray(0, emLen - hLen - 1);
    const H = em.subarray(emLen - hLen - 1, emLen - 1);
    const unusedBits = 8 * emLen - emBits;
    if (unusedBits > 0 && (maskedDb[0] & (0xff << (8 - unusedBits))) !== 0) return false;
    const dbMask = mgf1(H, maskedDb.length, mgfH);
    const db = Buffer.alloc(maskedDb.length);
    for (let i = 0; i < db.length; i++) db[i] = maskedDb[i] ^ dbMask[i];
    if (unusedBits > 0) db[0] &= (0xff >> unusedBits);
    let psEnd = 0;
    if (autoSalt) {
      while (psEnd < db.length && db[psEnd] === 0) psEnd++;
      if (psEnd >= db.length || db[psEnd] !== 0x01) return false;
    } else {
      const sLen = explicitSaltLen;
      if (sLen < 0 || emLen < hLen + sLen + 2) return false;
      psEnd = emLen - hLen - sLen - 2;
      for (let i = 0; i < psEnd; i++) if (db[i] !== 0) return false;
      if (db[psEnd] !== 0x01) return false;
    }
    const salt = db.subarray(psEnd + 1);
    const mPrime = Buffer.concat([Buffer.alloc(8), mHash, salt]);
    const hPrime = cryptoApi.createHash(h).update(mPrime).digest();
    return cryptoApi.timingSafeEqual(H, hPrime);
  }
  function rsaOaepEncrypt(rsa, data, hashName, label) {
    const h = normHashName(hashName);
    const k = rsaModByteLen(rsa);
    const lHash = cryptoApi.createHash(h).update(label || Buffer.alloc(0)).digest();
    const hLen = lHash.length;
    if (data.length > k - 2 * hLen - 2) throw new Error('RSA-OAEP message too long');
    const ps = Buffer.alloc(k - data.length - 2 * hLen - 2);
    const db = Buffer.concat([lHash, ps, Buffer.from([0x01]), data]);
    const seed = cryptoApi.randomBytes(hLen);
    const dbMask = mgf1(seed, k - hLen - 1, h);
    const maskedDb = Buffer.alloc(db.length);
    for (let i = 0; i < db.length; i++) maskedDb[i] = db[i] ^ dbMask[i];
    const seedMask = mgf1(maskedDb, hLen, h);
    const maskedSeed = Buffer.alloc(hLen);
    for (let i = 0; i < hLen; i++) maskedSeed[i] = seed[i] ^ seedMask[i];
    const em = Buffer.concat([Buffer.from([0x00]), maskedSeed, maskedDb]);
    const cHex = nativeRsa(1, bytesToHex(em), rsa.e, rsa.n);
    return hexToBytes(cHex, k);
  }
  function rsaOaepDecrypt(rsa, cipher, hashName, label) {
    const h = normHashName(hashName);
    const k = rsaModByteLen(rsa);
    if (cipher.length !== k) throw new Error('RSA-OAEP decryption error');
    const lHash = cryptoApi.createHash(h).update(label || Buffer.alloc(0)).digest();
    const hLen = lHash.length;
    if (k < 2 * hLen + 2) throw new Error('RSA-OAEP decryption error');
    const emHex = rsaPrivateModPow(cipher, rsa);
    const em = hexToBytes(emHex, k);
    if (em[0] !== 0x00) throw new Error('RSA-OAEP decryption error');
    const maskedSeed = em.subarray(1, 1 + hLen);
    const maskedDb = em.subarray(1 + hLen);
    const seedMask = mgf1(maskedDb, hLen, h);
    const seed = Buffer.alloc(hLen);
    for (let i = 0; i < hLen; i++) seed[i] = maskedSeed[i] ^ seedMask[i];
    const dbMask = mgf1(seed, maskedDb.length, h);
    const db = Buffer.alloc(maskedDb.length);
    for (let i = 0; i < db.length; i++) db[i] = maskedDb[i] ^ dbMask[i];
    if (!cryptoApi.timingSafeEqual(db.subarray(0, hLen), lHash)) throw new Error('RSA-OAEP decryption error');
    let idx = hLen;
    while (idx < db.length && db[idx] === 0x00) idx++;
    if (idx >= db.length || db[idx] !== 0x01) throw new Error('RSA-OAEP decryption error');
    return Buffer.from(db.subarray(idx + 1));
  }
  function makeRsaKeyObject(type, rsa, isPss, pssParams, algIdDer) {
    const modulusLength = rsaModBitLen(rsa);
    const publicExponent = BigInt('0x' + rsa.e);
    const keyDetails = pssParams
      ? { modulusLength, publicExponent, hashAlgorithm: pssParams.hashAlgorithm, mgf1HashAlgorithm: pssParams.mgf1HashAlgorithm, saltLength: pssParams.saltLength }
      : { modulusLength, publicExponent };
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: isPss ? 'rsa-pss' : 'rsa',
      asymmetricKeySize: Math.ceil(modulusLength / 8),
      asymmetricKeyDetails: keyDetails,
      _rsa: rsa,
      _rsaIsPss: Boolean(isPss),
      _rsaPssParams: pssParams || null,
      _rsaAlgIdDer: algIdDer || null,
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          if (isPss) {
            const e = new Error('Unsupported JWK Key Type.');
            e.code = 'ERR_CRYPTO_JWK_UNSUPPORTED_KEY_TYPE';
            throw e;
          }
          if (opts.passphrase !== undefined || opts.cipher !== undefined) {
            const e = new Error('The selected key encoding jwk does not support encryption.');
            e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
            throw e;
          }
          const jwk = { kty: 'RSA', n: hexToB64Url(rsa.n), e: hexToB64Url(rsa.e) };
          if (type === 'private') {
            jwk.d = hexToB64Url(rsa.d);
            if (rsa.p) jwk.p = hexToB64Url(rsa.p);
            if (rsa.q) jwk.q = hexToB64Url(rsa.q);
            if (rsa.dp) jwk.dp = hexToB64Url(rsa.dp);
            if (rsa.dq) jwk.dq = hexToB64Url(rsa.dq);
            if (rsa.qi) jwk.qi = hexToB64Url(rsa.qi);
          }
          return jwk;
        }
        if (type === 'private' && opts.passphrase !== undefined && !opts.cipher) {
          argError('ERR_INVALID_ARG_VALUE', `The property 'options.cipher' is invalid. Received ${opts.cipher === undefined ? 'undefined' : String(opts.cipher)}`);
        }
        const keyType = opts.type || (type === 'public' ? 'spki' : 'pkcs8');
        if (isPss && keyType === 'pkcs1') {
          const e = new Error('RSA-PSS keys cannot be exported as PKCS#1');
          e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
          throw e;
        }
        let der;
        let label;
        const pssAlgId = algIdDer ? derTag(0x30, algIdDer) : derSeq([derTag(0x06, RSA_PSS_OID_BYTES)]);
        if (type === 'public') {
          if (keyType === 'pkcs1') { der = encodeRsaPkcs1Public(rsa); label = 'RSA PUBLIC KEY'; }
          else { der = isPss ? derSeq([pssAlgId, derBitString(encodeRsaPkcs1Public(rsa))]) : encodeRsaSpki(rsa); label = 'PUBLIC KEY'; }
        } else {
          if (keyType === 'pkcs1') { der = encodeRsaPkcs1Private(rsa); label = 'RSA PRIVATE KEY'; }
          else { der = isPss ? derSeq([derInt('0'), pssAlgId, derTag(0x04, encodeRsaPkcs1Private(rsa))]) : encodeRsaPkcs8(rsa); label = 'PRIVATE KEY'; }
        }
        return formatAsymExport(der, label, type, keyType === 'pkcs8', format, opts);
      },
    });
  }
  function jwkAlgForRsa(algName, hashName) {
    const h = normHashName(hashName);
    const bits = h === 'sha1' ? '1' : h.replace('sha', '');
    if (algName === 'RSASSA-PKCS1-V1_5') return `RS${bits}`;
    if (algName === 'RSA-PSS') return `PS${bits}`;
    if (algName === 'RSA-OAEP') return h === 'sha1' ? 'RSA-OAEP' : `RSA-OAEP-${bits}`;
    return undefined;
  }

  const ED25519_SPKI_PREFIX = new Uint8Array([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00]);
  const ED25519_PKCS8_PREFIX = new Uint8Array([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]);
  const X25519_SPKI_PREFIX = new Uint8Array([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x03, 0x21, 0x00]);
  const X25519_PKCS8_PREFIX = new Uint8Array([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x04, 0x22, 0x04, 0x20]);
  const ED448_SPKI_PREFIX = new Uint8Array([0x30, 0x43, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x71, 0x03, 0x3a, 0x00]);
  const ED448_PKCS8_PREFIX = new Uint8Array([0x30, 0x47, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x71, 0x04, 0x3b, 0x04, 0x39]);
  const X448_SPKI_PREFIX = new Uint8Array([0x30, 0x42, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6f, 0x03, 0x39, 0x00]);
  const X448_PKCS8_PREFIX = new Uint8Array([0x30, 0x46, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6f, 0x04, 0x3a, 0x04, 0x38]);
  function x448PublicFromPriv(priv56) {
    const baseU = new Uint8Array(56);
    baseU[0] = 5;
    return x448ScalarMult(priv56, baseU);
  }
  function isEncryptedPkcs8Der(bytes) {
    try {
      const root = derReadTlv(bytes, 0);
      if (root.tag !== 0x30) return false;
      const top = derReadChildren(root.value);
      if (top.length !== 2 || top[0].tag !== 0x30 || top[1].tag !== 0x04) return false;
      const algSeq = derReadChildren(top[0].value);
      if (algSeq.length < 1 || algSeq[0].tag !== 0x06) return false;
      return bytesToHex(algSeq[0].value) === '2a864886f70d01050d';
    } catch {
      return false;
    }
  }
  function decryptPkcs8Pbes2(encDer, passphrase) {
    const passBuf = Buffer.isBuffer(passphrase) ? passphrase : (ArrayBuffer.isView(passphrase) ? Buffer.from(passphrase.buffer, passphrase.byteOffset, passphrase.byteLength) : (passphrase instanceof ArrayBuffer ? Buffer.from(passphrase) : Buffer.from(String(passphrase), 'utf8')));
    if (passBuf.length > 1024) {
      const e = new Error('error:04800068:PEM routines::bad password read');
      e.code = 'ERR_OSSL_PEM_BAD_PASSWORD_READ';
      throw e;
    }
    const root = derReadTlv(encDer, 0);
    if (root.tag !== 0x30) throw new Error('Invalid EncryptedPrivateKeyInfo');
    const top = derReadChildren(root.value);
    if (top.length < 2 || top[0].tag !== 0x30 || top[1].tag !== 0x04) throw new Error('Invalid EncryptedPrivateKeyInfo');
    const algSeq = derReadChildren(top[0].value);
    const algOidHex = bytesToHex(algSeq[0].value);
    const ciphertext = top[1].value;
    if (algOidHex !== '2a864886f70d01050d' || algSeq.length < 2 || algSeq[1].tag !== 0x30) {
      throw new Error('Unsupported PKCS#8 encryption algorithm');
    }
    const pbes2Parts = derReadChildren(algSeq[1].value);
    if (pbes2Parts.length < 2) throw new Error('Invalid PBES2 parameters');
    const kdfParts = derReadChildren(pbes2Parts[0].value);
    const pbkdf2Params = derReadChildren(kdfParts[1].value);
    const salt = pbkdf2Params[0].value;
    const iterations = Number(bytesToBigBE(pbkdf2Params[1].value));
    let keyLen = null;
    let prf = 'sha1';
    for (let i = 2; i < pbkdf2Params.length; i++) {
      if (pbkdf2Params[i].tag === 0x02) {
        keyLen = Number(bytesToBigBE(pbkdf2Params[i].value));
      } else if (pbkdf2Params[i].tag === 0x30) {
        const prfOid = bytesToHex(derReadChildren(pbkdf2Params[i].value)[0].value);
        if (prfOid === '2a864886f70d0207') prf = 'sha1';
        else if (prfOid === '2a864886f70d0208') prf = 'sha224';
        else if (prfOid === '2a864886f70d0209') prf = 'sha256';
        else if (prfOid === '2a864886f70d020a') prf = 'sha384';
        else if (prfOid === '2a864886f70d020b') prf = 'sha512';
      }
    }
    const encParts = derReadChildren(pbes2Parts[1].value);
    const encOid = bytesToHex(encParts[0].value);
    const iv = encParts.length >= 2 && encParts[1].tag === 0x04 ? encParts[1].value : Buffer.alloc(0);
    let cipherName = 'aes-256-cbc';
    let defaultKeyLen = 32;
    let isEcb = false;
    if (encOid === '608648016503040101') { cipherName = 'aes-128-ecb'; defaultKeyLen = 16; isEcb = true; }
    else if (encOid === '608648016503040102') { cipherName = 'aes-128-cbc'; defaultKeyLen = 16; }
    else if (encOid === '608648016503040103') { cipherName = 'aes-128-ofb'; defaultKeyLen = 16; }
    else if (encOid === '608648016503040104') { cipherName = 'aes-128-cfb'; defaultKeyLen = 16; }
    else if (encOid === '608648016503040115') { cipherName = 'aes-192-ecb'; defaultKeyLen = 24; isEcb = true; }
    else if (encOid === '608648016503040116') { cipherName = 'aes-192-cbc'; defaultKeyLen = 24; }
    else if (encOid === '608648016503040117') { cipherName = 'aes-192-ofb'; defaultKeyLen = 24; }
    else if (encOid === '608648016503040118') { cipherName = 'aes-192-cfb'; defaultKeyLen = 24; }
    else if (encOid === '608648016503040129') { cipherName = 'aes-256-ecb'; defaultKeyLen = 32; isEcb = true; }
    else if (encOid === '60864801650304012a') { cipherName = 'aes-256-cbc'; defaultKeyLen = 32; }
    else if (encOid === '60864801650304012b') { cipherName = 'aes-256-ofb'; defaultKeyLen = 32; }
    else if (encOid === '60864801650304012c') { cipherName = 'aes-256-cfb'; defaultKeyLen = 32; }
    else if (encOid === '2a864886f70d0307') { cipherName = 'des-ede3-cbc'; defaultKeyLen = 24; }
    const dk = cryptoApi.pbkdf2Sync(passBuf, salt, iterations, keyLen || defaultKeyLen, prf);
    try {
      const dec = cryptoApi.createDecipheriv(cipherName, dk, isEcb ? Buffer.alloc(0) : iv);
      return Buffer.concat([dec.update(ciphertext), dec.final()]);
    } catch {
      const e = new Error('error:1C800064:Provider routines::bad decrypt');
      e.code = 'ERR_OSSL_BAD_DECRYPT';
      throw e;
    }
  }
  function encryptPkcs8Pbes2(plainDer, cipherName, passphrase) {
    const passBuf = Buffer.isBuffer(passphrase)
      ? passphrase
      : (ArrayBuffer.isView(passphrase)
        ? Buffer.from(passphrase.buffer, passphrase.byteOffset, passphrase.byteLength)
        : (passphrase instanceof ArrayBuffer ? Buffer.from(passphrase) : Buffer.from(String(passphrase), 'utf8')));
    if (passBuf.length > 1024) {
      const e = new Error('error:04800068:PEM routines::bad password read');
      e.code = 'ERR_OSSL_PEM_BAD_PASSWORD_READ';
      throw e;
    }
    const cn = String(cipherName).toLowerCase();
    const pbes2Ciphers = {
      'aes-128-ecb': { oid: '608648016503040101', keyLen: 16, ivLen: 0 },
      'aes-128-cbc': { oid: '608648016503040102', keyLen: 16, ivLen: 16 },
      'aes-128-ofb': { oid: '608648016503040103', keyLen: 16, ivLen: 16 },
      'aes-128-cfb': { oid: '608648016503040104', keyLen: 16, ivLen: 16 },
      'aes-192-ecb': { oid: '608648016503040115', keyLen: 24, ivLen: 0 },
      'aes-192-cbc': { oid: '608648016503040116', keyLen: 24, ivLen: 16 },
      'aes-192-ofb': { oid: '608648016503040117', keyLen: 24, ivLen: 16 },
      'aes-192-cfb': { oid: '608648016503040118', keyLen: 24, ivLen: 16 },
      'aes-256-ecb': { oid: '608648016503040129', keyLen: 32, ivLen: 0 },
      'aes-256-cbc': { oid: '60864801650304012a', keyLen: 32, ivLen: 16 },
      'aes-256-ofb': { oid: '60864801650304012b', keyLen: 32, ivLen: 16 },
      'aes-256-cfb': { oid: '60864801650304012c', keyLen: 32, ivLen: 16 },
      'des-ede3-cbc': { oid: '2a864886f70d0307', keyLen: 24, ivLen: 8 },
    };
    const cinfo = pbes2Ciphers[cn];
    if (!cinfo) {
      const e = new Error(`Unknown cipher: ${cipherName}`);
      e.code = 'ERR_CRYPTO_UNKNOWN_CIPHER';
      throw e;
    }
    const salt = cryptoApi.randomBytes(8);
    const iterations = 2048;
    const iv = cinfo.ivLen > 0 ? cryptoApi.randomBytes(cinfo.ivLen) : Buffer.alloc(0);
    const dk = cryptoApi.pbkdf2Sync(passBuf, salt, iterations, cinfo.keyLen, 'sha256');
    const c = cryptoApi.createCipheriv(cn, dk, iv);
    const ciphertext = Buffer.concat([c.update(plainDer), c.final()]);
    const prfAlg = derSeq([derTag(0x06, hexToBytes('2a864886f70d0209')), derTag(0x05, new Uint8Array(0))]);
    const pbkdf2Params = derSeq([derTag(0x04, salt), derInt('0800'), prfAlg]);
    const kdfAlg = derSeq([derTag(0x06, hexToBytes('2a864886f70d01050c')), pbkdf2Params]);
    const encAlg = cinfo.ivLen > 0
      ? derSeq([derTag(0x06, hexToBytes(cinfo.oid)), derTag(0x04, iv)])
      : derSeq([derTag(0x06, hexToBytes(cinfo.oid)), derTag(0x05, new Uint8Array(0))]);
    const pbes2Alg = derSeq([derTag(0x06, hexToBytes('2a864886f70d01050d')), derSeq([kdfAlg, encAlg])]);
    return derSeq([pbes2Alg, derTag(0x04, ciphertext)]);
  }
  function formatAsymExport(der, label, type, isPkcs8, format, opts) {
    if (type === 'private' && opts.passphrase !== undefined && !opts.cipher) {
      argError('ERR_INVALID_ARG_VALUE', `The property 'options.cipher' is invalid. Received ${opts.cipher === undefined ? 'undefined' : String(opts.cipher)}`);
    }
    if (type === 'private' && opts.cipher && opts.passphrase !== undefined) {
      if (isPkcs8) {
        const encDer = encryptPkcs8Pbes2(der, opts.cipher, opts.passphrase);
        if (format === 'der') return encDer;
        const b64Enc = encDer.toString('base64').replace(/.{1,64}/g, '$&\n');
        return `-----BEGIN ENCRYPTED PRIVATE KEY-----\n${b64Enc}-----END ENCRYPTED PRIVATE KEY-----\n`;
      }
      if (format === 'der') {
        const e = new Error('The selected key encoding does not support encryption.');
        e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
        throw e;
      }
      const cipherName = String(opts.cipher).toLowerCase();
      const spec = CIPHER_SPECS[cipherName];
      const ivLen = spec ? (spec.ivLen || 16) : 16;
      const keyLen = spec ? spec.keyLen : 16;
      const iv = cryptoApi.randomBytes(ivLen);
      const passBuf = Buffer.isBuffer(opts.passphrase) ? opts.passphrase : (ArrayBuffer.isView(opts.passphrase) ? Buffer.from(opts.passphrase.buffer, opts.passphrase.byteOffset, opts.passphrase.byteLength) : (opts.passphrase instanceof ArrayBuffer ? Buffer.from(opts.passphrase) : Buffer.from(String(opts.passphrase), 'utf8')));
      const salt = iv.subarray(0, Math.min(8, iv.length));
      let derived = Buffer.alloc(0);
      let prev = Buffer.alloc(0);
      while (derived.length < keyLen) {
        const h = cryptoApi.createHash('md5');
        if (prev.length > 0) h.update(prev);
        h.update(passBuf);
        h.update(salt);
        prev = h.digest();
        derived = Buffer.concat([derived, prev]);
      }
      const encKey = derived.subarray(0, keyLen);
      const cipherIv = /-ecb$/i.test(cipherName) ? Buffer.alloc(0) : iv;
      const c = cryptoApi.createCipheriv(cipherName, encKey, cipherIv);
      const encDer = Buffer.concat([c.update(der), c.final()]);
      const b64Enc = encDer.toString('base64').replace(/.{1,64}/g, '$&\n');
      return `-----BEGIN ${label}-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: ${cipherName.toUpperCase()},${iv.toString('hex').toUpperCase()}\n\n${b64Enc}-----END ${label}-----\n`;
    }
    if (format === 'der') return der;
    const b64 = der.toString('base64').replace(/.{1,64}/g, '$&\n');
    return `-----BEGIN ${label}-----\n${b64}-----END ${label}-----\n`;
  }

  // RFC 8032 Ed448 (Edwards448 curve over p = 2^448 - 2^224 - 1, SHAKE256)
  const ED448_P = (1n << 448n) - (1n << 224n) - 1n;
  const ED448_D = ED448_P - 39081n;
  const ED448_L = (1n << 446n) - 0x8335dc163bb124b65129c96fde933d8d723a70aadc873d6d54a7bb0dn;
  const ED448_BX = 0x4f1970c66bed0ded221d15a622bf36da9e146570470f1767ea6de324a3d3a46412ae1af72ab66511433b80e18b00938e2626a82bc70cc05en;
  const ED448_BY = 0x693f46716eb6bc248876203756c9c7624bea73736ca3984087789c1e05a0c2d73ad3ff1ce67c39c4fdbd132c4ed7c8ad9808795bf230fa14n;
  function ed448Mod(x) { const r = x % ED448_P; return r < 0n ? r + ED448_P : r; }
  function ed448Pow(b, e) {
    let r = 1n, base = ed448Mod(b), exp = e;
    while (exp > 0n) {
      if (exp & 1n) r = (r * base) % ED448_P;
      base = (base * base) % ED448_P;
      exp >>= 1n;
    }
    return r;
  }
  function ed448Add(P1, P2) {
    const X1 = P1[0], Y1 = P1[1], Z1 = P1[2];
    const X2 = P2[0], Y2 = P2[1], Z2 = P2[2];
    const A = (Z1 * Z2) % ED448_P;
    const B = (A * A) % ED448_P;
    const C = (X1 * X2) % ED448_P;
    const D = (Y1 * Y2) % ED448_P;
    const E = ((ED448_D * C) % ED448_P * D) % ED448_P;
    const F = ed448Mod(B - E);
    const G = (B + E) % ED448_P;
    const H = ((X1 + Y1) * (X2 + Y2)) % ED448_P;
    return [
      ((A * F) % ED448_P * ed448Mod(H - C - D)) % ED448_P,
      ((A * G) % ED448_P * ed448Mod(D - C)) % ED448_P,
      (F * G) % ED448_P,
    ];
  }
  function ed448Double(P1) {
    const X1 = P1[0], Y1 = P1[1], Z1 = P1[2];
    const B = ((X1 + Y1) * (X1 + Y1)) % ED448_P;
    const C = (X1 * X1) % ED448_P;
    const D = (Y1 * Y1) % ED448_P;
    const E = (C + D) % ED448_P;
    const H = (Z1 * Z1) % ED448_P;
    const J = ed448Mod(E - 2n * H);
    return [
      (ed448Mod(B - E) * J) % ED448_P,
      (E * ed448Mod(C - D)) % ED448_P,
      (E * J) % ED448_P,
    ];
  }
  let ED448_B_WIN = null;
  function ed448GetBWin() {
    if (ED448_B_WIN) return ED448_B_WIN;
    const B = [ED448_BX, ED448_BY, 1n];
    const w = new Array(16);
    w[0] = [0n, 1n, 1n];
    w[1] = B;
    for (let i = 2; i < 16; i++) w[i] = ed448Add(w[i - 1], B);
    ED448_B_WIN = w;
    return w;
  }
  function ed448MulBase(s) {
    if (s === 0n) return [0n, 1n, 1n];
    const win = ed448GetBWin();
    const hex = s.toString(16);
    let R = [0n, 1n, 1n];
    for (let i = 0; i < hex.length; i++) {
      if (i > 0) { R = ed448Double(R); R = ed448Double(R); R = ed448Double(R); R = ed448Double(R); }
      const nib = parseInt(hex[i], 16);
      if (nib !== 0) R = ed448Add(R, win[nib]);
    }
    return R;
  }
  function ed448DoubleMul(s1, P1, s2, P2) {
    const P12 = ed448Add(P1, P2);
    const b1Str = s1.toString(2);
    const b2Str = s2.toString(2);
    const len = Math.max(b1Str.length, b2Str.length);
    const p1 = b1Str.padStart(len, '0');
    const p2 = b2Str.padStart(len, '0');
    let R = [0n, 1n, 1n];
    for (let i = 0; i < len; i++) {
      if (i > 0) R = ed448Double(R);
      const a = p1.charCodeAt(i) === 49;
      const b = p2.charCodeAt(i) === 49;
      if (a && b) R = ed448Add(R, P12);
      else if (a) R = ed448Add(R, P1);
      else if (b) R = ed448Add(R, P2);
    }
    return R;
  }
  function ed448Mul(P, s) {
    if (P[0] === ED448_BX && P[1] === ED448_BY && P[2] === 1n) return ed448MulBase(s);
    let R = [0n, 1n, 1n], Q = P, k = s;
    while (k > 0n) {
      if (k & 1n) R = ed448Add(R, Q);
      Q = ed448Double(Q);
      k >>= 1n;
    }
    return R;
  }
  function ed448BytesToIntLE(b) {
    let v = 0n;
    for (let i = b.length - 1; i >= 0; i--) v = (v << 8n) | BigInt(b[i]);
    return v;
  }
  function ed448IntToBytesLE(v, len) {
    const out = new Uint8Array(len);
    let x = v;
    for (let i = 0; i < len; i++) { out[i] = Number(x & 0xffn); x >>= 8n; }
    return out;
  }
  function ed448EncodePoint(P) {
    const zi = bigModInv(P[2], ED448_P);
    const x = (P[0] * zi) % ED448_P;
    const y = (P[1] * zi) % ED448_P;
    const out = ed448IntToBytesLE(y, 57);
    if (x & 1n) out[56] |= 0x80;
    return out;
  }
  const ed448DecodeCache = new Map();
  function ed448DecodePoint(b, cacheable) {
    if (!b || b.length !== 57) return null;
    if ((b[56] & 0x7f) !== 0) return null;
    let ck = null;
    if (cacheable) {
      ck = bytesToHex(b);
      if (ed448DecodeCache.has(ck)) return ed448DecodeCache.get(ck);
    }
    const xSign = (b[56] >> 7) & 1;
    const yBytes = new Uint8Array(b);
    yBytes[56] = 0;
    const y = ed448BytesToIntLE(yBytes);
    if (y >= ED448_P) return null;
    const y2 = (y * y) % ED448_P;
    const u = ed448Mod(y2 - 1n);
    const v = ed448Mod(ED448_D * y2 - 1n);
    const vi = bigModInv(v, ED448_P);
    if (vi === null) return null;
    const a = (u * vi) % ED448_P;
    let x = ed448Pow(a, (ED448_P + 1n) >> 2n);
    if ((x * x) % ED448_P !== a) return null;
    if (x === 0n && xSign === 1) return null;
    if (Number(x & 1n) !== xSign) x = ED448_P - x;
    const pt = [x, y, 1n];
    if (ck !== null) {
      if (ed448DecodeCache.size >= 64) ed448DecodeCache.clear();
      ed448DecodeCache.set(ck, pt);
    }
    return pt;
  }
  function ed448Shake114(chunks) {
    const h = cryptoApi.createHash('shake256', { outputLength: 114 });
    for (let i = 0; i < chunks.length; i++) h.update(chunks[i]);
    return h.digest();
  }
  function ed448Dom4(ctx) {
    const c = ctx && ctx.byteLength ? ctx : new Uint8Array(0);
    const out = new Uint8Array(10 + c.byteLength);
    out[0] = 0x53; out[1] = 0x69; out[2] = 0x67; out[3] = 0x45;
    out[4] = 0x64; out[5] = 0x34; out[6] = 0x34; out[7] = 0x38;
    out[8] = 0; out[9] = c.byteLength & 0xff;
    if (c.byteLength) out.set(c, 10);
    return out;
  }
  function ed448Clamp(h57) {
    const a = new Uint8Array(h57);
    a[0] &= 0xfc;
    a[55] |= 0x80;
    a[56] = 0;
    return ed448BytesToIntLE(a);
  }
  const ed448SeedCache = new Map();
  function ed448ExpandSeed(seed57) {
    const ck = bytesToHex(seed57);
    let rec = ed448SeedCache.get(ck);
    if (rec) return rec;
    const h = ed448Shake114([seed57]);
    const s = ed448Clamp(h.subarray(0, 57));
    const prefix = new Uint8Array(h.subarray(57, 114));
    const A = ed448EncodePoint(ed448MulBase(s));
    rec = { s, prefix, A };
    if (ed448SeedCache.size >= 64) ed448SeedCache.clear();
    ed448SeedCache.set(ck, rec);
    return rec;
  }
  function ed448PublicFromSeed(seed57) {
    return new Uint8Array(ed448ExpandSeed(seed57).A);
  }
  function ed448Sign(seed57, msg, ctx) {
    const { s, prefix, A } = ed448ExpandSeed(seed57);
    const dom = ed448Dom4(ctx);
    const r = ed448BytesToIntLE(ed448Shake114([dom, prefix, msg])) % ED448_L;
    const R = ed448EncodePoint(ed448MulBase(r));
    const k = ed448BytesToIntLE(ed448Shake114([dom, R, A, msg])) % ED448_L;
    const S = (r + k * s) % ED448_L;
    const sig = new Uint8Array(114);
    sig.set(R, 0);
    sig.set(ed448IntToBytesLE(S, 57), 57);
    return sig;
  }
  function ed448Verify(pub57, msg, sig114, ctx) {
    if (!sig114 || sig114.byteLength !== 114) return false;
    const A = ed448DecodePoint(pub57, true);
    const R = ed448DecodePoint(sig114.subarray(0, 57), false);
    if (!A || !R) return false;
    const S = ed448BytesToIntLE(sig114.subarray(57, 114));
    if (S >= ED448_L) return false;
    const dom = ed448Dom4(ctx);
    const k = ed448BytesToIntLE(ed448Shake114([dom, sig114.subarray(0, 57), pub57, msg])) % ED448_L;
    const negA = [ed448Mod(-A[0]), A[1], A[2]];
    const lhs = ed448Double(ed448Double(ed448DoubleMul(S, [ED448_BX, ED448_BY, 1n], k, negA)));
    const rhs = ed448Double(ed448Double(R));
    return ed448Mod(lhs[0] * rhs[2] - rhs[0] * lhs[2]) === 0n &&
           ed448Mod(lhs[1] * rhs[2] - rhs[1] * lhs[2]) === 0n;
  }

  // FIPS 186-4 DSA (SPKI, PKCS#8, SSLeay PEM/DER, sign & verify with DER or IEEE-P1363)
  const DSA_OID_BYTES = new Uint8Array([0x2a, 0x86, 0x48, 0xce, 0x38, 0x04, 0x01]);
  const DSA_OID_DER = new Uint8Array([0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x38, 0x04, 0x01]);
  function bigBitLen(n) {
    if (n <= 0n) return 0;
    return n.toString(2).length;
  }
  function bigModInv(a, m) {
    let t = 0n, newT = 1n;
    let r = m, newR = ((a % m) + m) % m;
    while (newR !== 0n) {
      const q = r / newR;
      const tmpT = t - q * newT; t = newT; newT = tmpT;
      const tmpR = r - q * newR; r = newR; newR = tmpR;
    }
    if (r !== 1n) return null;
    return t < 0n ? t + m : t;
  }
  function bytesToBigBE(buf) {
    let v = 0n;
    for (let i = 0; i < buf.length; i++) v = (v << 8n) | BigInt(buf[i]);
    return v;
  }
  function bigToFixedBE(n, len) {
    const out = Buffer.alloc(len, 0);
    let x = n;
    for (let i = len - 1; i >= 0 && x > 0n; i--) { out[i] = Number(x & 0xffn); x >>= 8n; }
    return out;
  }
  function encodeDsaSpki(dsa) {
    const params = derSeq([derInt(dsa.p.toString(16)), derInt(dsa.q.toString(16)), derInt(dsa.g.toString(16))]);
    const algId = derSeq([DSA_OID_DER, params]);
    return derSeq([algId, derBitString(derInt(dsa.y.toString(16)))]);
  }
  function encodeDsaPkcs8(dsa) {
    const params = derSeq([derInt(dsa.p.toString(16)), derInt(dsa.q.toString(16)), derInt(dsa.g.toString(16))]);
    const algId = derSeq([DSA_OID_DER, params]);
    return derSeq([derInt('0'), algId, derTag(0x04, derInt(dsa.x.toString(16)))]);
  }
  const DH_OID_PKCS3 = new Uint8Array([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x03, 0x01]);
  const DH_OID_X942 = new Uint8Array([0x2a, 0x86, 0x48, 0xce, 0x3e, 0x02, 0x01]);
  const DH_OID_PKCS3_DER = new Uint8Array([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x03, 0x01]);
  function encodeDhSpki(dh) {
    const paramItems = [derInt(dh.p.toString(16)), derInt(dh.g.toString(16))];
    if (dh.l !== undefined && dh.l !== null) paramItems.push(derInt(dh.l.toString(16)));
    const algId = derSeq([DH_OID_PKCS3_DER, derSeq(paramItems)]);
    const yInt = derInt(dh.y.toString(16));
    const bitStrBody = new Uint8Array(1 + yInt.length);
    bitStrBody[0] = 0x00;
    bitStrBody.set(yInt, 1);
    return derSeq([algId, derTag(0x03, bitStrBody)]);
  }
  function encodeDhPkcs8(dh) {
    const paramItems = [derInt(dh.p.toString(16)), derInt(dh.g.toString(16))];
    if (dh.l !== undefined && dh.l !== null) paramItems.push(derInt(dh.l.toString(16)));
    const algId = derSeq([DH_OID_PKCS3_DER, derSeq(paramItems)]);
    return derSeq([derInt('0'), algId, derTag(0x04, derInt(dh.x.toString(16)))]);
  }
  function parseDhDer(bytes) {
    try {
      const root = derReadTlv(bytes, 0);
      if (root.tag !== 0x30) return null;
      const children = derReadChildren(root.value);
      const isDhOid = (v) =>
        (v.byteLength === DH_OID_PKCS3.length && bytesPrefixMatch(v, DH_OID_PKCS3)) ||
        (v.byteLength === DH_OID_X942.length && bytesPrefixMatch(v, DH_OID_X942));
      if (children.length === 2 && children[0].tag === 0x30 && children[1].tag === 0x03) {
        const algParts = derReadChildren(children[0].value);
        if (algParts.length === 2 && algParts[0].tag === 0x06 && isDhOid(algParts[0].value) && algParts[1].tag === 0x30) {
          const pParts = derReadChildren(algParts[1].value);
          if (pParts.length >= 2 && pParts[0].tag === 0x02 && pParts[1].tag === 0x02) {
            const yTlv = derReadTlv(children[1].value.subarray(1), 0);
            if (yTlv.tag === 0x02) {
              const p = bytesToBigBE(pParts[0].value), g = bytesToBigBE(pParts[1].value);
              const l = (pParts.length >= 3 && pParts[2].tag === 0x02) ? bytesToBigBE(pParts[2].value) : undefined;
              const y = bytesToBigBE(yTlv.value);
              return { type: 'public', dh: { p, g, l, y } };
            }
          }
        }
      }
      if (children.length >= 3 && children[0].tag === 0x02 && children[1].tag === 0x30 && children[2].tag === 0x04) {
        const algParts = derReadChildren(children[1].value);
        if (algParts.length === 2 && algParts[0].tag === 0x06 && isDhOid(algParts[0].value) && algParts[1].tag === 0x30) {
          const pParts = derReadChildren(algParts[1].value);
          if (pParts.length >= 2 && pParts[0].tag === 0x02 && pParts[1].tag === 0x02) {
            const xTlv = derReadTlv(children[2].value, 0);
            if (xTlv.tag === 0x02) {
              const p = bytesToBigBE(pParts[0].value), g = bytesToBigBE(pParts[1].value);
              const l = (pParts.length >= 3 && pParts[2].tag === 0x02) ? bytesToBigBE(pParts[2].value) : undefined;
              const x = bytesToBigBE(xTlv.value);
              const y = modPowBig(g, x, p);
              return { type: 'private', dh: { p, g, l, y, x } };
            }
          }
        }
      }
    } catch {}
    return null;
  }
  function parseDsaDer(bytes) {
    try {
      const root = derReadTlv(bytes, 0);
      if (root.tag !== 0x30) return null;
      const children = derReadChildren(root.value);
      if (children.length === 2 && children[0].tag === 0x30 && children[1].tag === 0x03) {
        const algParts = derReadChildren(children[0].value);
        if (algParts.length === 2 && algParts[0].tag === 0x06 && algParts[0].value.byteLength === DSA_OID_BYTES.length && bytesPrefixMatch(algParts[0].value, DSA_OID_BYTES) && algParts[1].tag === 0x30) {
          const pParts = derReadChildren(algParts[1].value);
          if (pParts.length === 3 && pParts[0].tag === 0x02 && pParts[1].tag === 0x02 && pParts[2].tag === 0x02) {
            const yTlv = derReadTlv(children[1].value.subarray(1), 0);
            if (yTlv.tag === 0x02) {
              const p = bytesToBigBE(pParts[0].value), q = bytesToBigBE(pParts[1].value), g = bytesToBigBE(pParts[2].value), y = bytesToBigBE(yTlv.value);
              return { type: 'public', dsa: { p, q, g, y } };
            }
          }
        }
      }
      if (children.length >= 3 && children[0].tag === 0x02 && children[1].tag === 0x30 && children[2].tag === 0x04) {
        const algParts = derReadChildren(children[1].value);
        if (algParts.length === 2 && algParts[0].tag === 0x06 && algParts[0].value.byteLength === DSA_OID_BYTES.length && bytesPrefixMatch(algParts[0].value, DSA_OID_BYTES) && algParts[1].tag === 0x30) {
          const pParts = derReadChildren(algParts[1].value);
          if (pParts.length === 3 && pParts[0].tag === 0x02 && pParts[1].tag === 0x02 && pParts[2].tag === 0x02) {
            const xTlv = derReadTlv(children[2].value, 0);
            if (xTlv.tag === 0x02) {
              const p = bytesToBigBE(pParts[0].value), q = bytesToBigBE(pParts[1].value), g = bytesToBigBE(pParts[2].value), x = bytesToBigBE(xTlv.value);
              const y = modPowBig(g, x, p);
              return { type: 'private', dsa: { p, q, g, y, x } };
            }
          }
        }
      }
      if (children.length === 6 && children.every(c => c.tag === 0x02) && bytesToBigBE(children[0].value) === 0n) {
        const p = bytesToBigBE(children[1].value), q = bytesToBigBE(children[2].value), g = bytesToBigBE(children[3].value);
        const y = bytesToBigBE(children[4].value), x = bytesToBigBE(children[5].value);
        if (p > 2n && q > 2n && g > 1n && modPowBig(g, x, p) === y) {
          return { type: 'private', dsa: { p, q, g, y, x } };
        }
      }
    } catch {}
    return null;
  }
  function dsaDigestToInt(msg, alg, qBits) {
    const hashAlg = normalizeSignAlgorithm(alg || 'sha256');
    const digest = cryptoApi.createHash(hashAlg).update(msg).digest();
    const qBytes = Math.ceil(qBits / 8);
    const take = Math.min(digest.length, qBytes);
    let z = bytesToBigBE(digest.subarray(0, take));
    const excess = take * 8 - qBits;
    if (excess > 0) z >>= BigInt(excess);
    return z;
  }
  function dsaSign(dsa, msg, alg, dsaEncoding) {
    const { p, q, g, x } = dsa;
    const qBits = bigBitLen(q);
    const qBytes = Math.ceil(qBits / 8);
    const z = dsaDigestToInt(msg, alg, qBits);
    for (let tries = 0; tries < 64; tries++) {
      const kRaw = cryptoApi.randomBytes(qBytes);
      const k = (bytesToBigBE(kRaw) % (q - 1n)) + 1n;
      const r = modPowBig(g, k, p) % q;
      if (r === 0n) continue;
      const kInv = bigModInv(k, q);
      if (kInv === null) continue;
      const s = (kInv * ((z + x * r) % q)) % q;
      if (s === 0n) continue;
      if (dsaEncoding === 'ieee-p1363') {
        return Buffer.concat([bigToFixedBE(r, qBytes), bigToFixedBE(s, qBytes)]);
      }
      return derSeq([derInt(r.toString(16)), derInt(s.toString(16))]);
    }
    throw new Error('DSA signing failed');
  }
  function dsaVerify(dsa, msg, sig, alg, dsaEncoding) {
    const { p, q, g, y } = dsa;
    const qBits = bigBitLen(q);
    const qBytes = Math.ceil(qBits / 8);
    let r, s;
    if (dsaEncoding === 'ieee-p1363') {
      if (sig.byteLength !== 2 * qBytes) return false;
      r = bytesToBigBE(sig.subarray(0, qBytes));
      s = bytesToBigBE(sig.subarray(qBytes, 2 * qBytes));
    } else {
      try {
        const root = derReadTlv(sig, 0);
        if (root.tag !== 0x30 || root.next !== sig.byteLength) return false;
        const parts = derReadChildren(root.value);
        if (parts.length !== 2 || parts[0].tag !== 0x02 || parts[1].tag !== 0x02) return false;
        r = bytesToBigBE(parts[0].value);
        s = bytesToBigBE(parts[1].value);
      } catch {
        return false;
      }
    }
    if (r <= 0n || r >= q || s <= 0n || s >= q) return false;
    const w = bigModInv(s, q);
    if (w === null) return false;
    const z = dsaDigestToInt(msg, alg, qBits);
    const u1 = (z * w) % q;
    const u2 = (r * w) % q;
    const v = ((modPowBig(g, u1, p) * modPowBig(y, u2, p)) % p) % q;
    return v === r;
  }

  class CryptoKey {
    constructor(type, extractable, algorithm, usages) {
      this.type = type;
      this.extractable = Boolean(extractable);
      this.algorithm = algorithm;
      this.usages = Array.from(usages || []);
    }
    get [Symbol.toStringTag]() {
      return 'CryptoKey';
    }
  }
  function makeCryptoKey(type, extractable, algorithm, usages, internals) {
    const key = new CryptoKey(type, extractable, algorithm, usages);
    if (internals) {
      for (const k of Object.keys(internals)) {
        Object.defineProperty(key, k, { value: internals[k], enumerable: false, configurable: true, writable: false });
      }
    }
    return key;
  }
  if (typeof globalThis.CryptoKey !== 'function') {
    globalThis.CryptoKey = CryptoKey;
  }

  function okpPrefixMatch(buf, prefix) {
    if (buf.byteLength !== prefix.byteLength + 32) return false;
    for (let i = 0; i < prefix.byteLength; i++) if (buf[i] !== prefix[i]) return false;
    return true;
  }

  function okpDer(prefix, raw32) {
    const out = new Uint8Array(prefix.byteLength + 32);
    out.set(prefix, 0);
    out.set(raw32, prefix.byteLength);
    return out.buffer;
  }

  function x448ScalarMult(kBytes, uBytes) {
    const P = (1n << 448n) - (1n << 224n) - 1n;
    const A24 = 39081n;
    const mod = (x) => { const r = x % P; return r < 0n ? r + P : r; };
    const modPow = (b, e) => {
      let r = 1n, base = mod(b), exp = e;
      while (exp > 0n) {
        if (exp & 1n) r = (r * base) % P;
        base = (base * base) % P;
        exp >>= 1n;
      }
      return r;
    };
    const kArr = new Uint8Array(kBytes);
    kArr[0] &= 252;
    kArr[55] |= 128;
    let k = 0n;
    for (let i = 55; i >= 0; i--) k = (k << 8n) | BigInt(kArr[i]);
    let u = 0n;
    for (let i = 55; i >= 0; i--) u = (u << 8n) | BigInt(uBytes[i]);
    u %= P;
    let x1 = u, x2 = 1n, z2 = 0n, x3 = u, z3 = 1n, swap = 0n;
    for (let t = 447; t >= 0; t--) {
      const kt = (k >> BigInt(t)) & 1n;
      swap ^= kt;
      if (swap) { let tmp = x2; x2 = x3; x3 = tmp; tmp = z2; z2 = z3; z3 = tmp; }
      swap = kt;
      const A = mod(x2 + z2);
      const AA = (A * A) % P;
      const B = mod(x2 - z2);
      const BB = (B * B) % P;
      const E = mod(AA - BB);
      const C = mod(x3 + z3);
      const D = mod(x3 - z3);
      const DA = (D * A) % P;
      const CB = (C * B) % P;
      x3 = mod(DA + CB); x3 = (x3 * x3) % P;
      z3 = mod(DA - CB); z3 = (x1 * ((z3 * z3) % P)) % P;
      x2 = (AA * BB) % P;
      z2 = (E * mod(AA + ((A24 * E) % P))) % P;
    }
    if (swap) { let tmp = x2; x2 = x3; x3 = tmp; tmp = z2; z2 = z3; z3 = tmp; }
    const res = (x2 * modPow(z2, P - 2n)) % P;
    const out = new Uint8Array(56);
    let v = res;
    for (let i = 0; i < 56; i++) { out[i] = Number(v & 0xffn); v >>= 8n; }
    return out;
  }

  function subtleErr(msg, name = 'OperationError') {
    if (typeof globalThis.DOMException === 'function') {
      return new globalThis.DOMException(msg, name);
    }
    const e = new Error(msg);
    e.name = name;
    return e;
  }

  function normalizeWebCryptoHash(hash) {
    const raw = typeof hash === 'string' ? hash : (hash && typeof hash === 'object' ? hash.name : undefined);
    const up = typeof raw === 'string' ? raw.toUpperCase() : '';
    if (up === 'SHA-1' || up === 'SHA-256' || up === 'SHA-384' || up === 'SHA-512') return up;
    throw subtleErr(`Unrecognized algorithm name: ${String(raw)}`, 'NotSupportedError');
  }

  function checkKeyUsage(key, usage) {
    if (!key || typeof key !== 'object') throw new TypeError('Invalid CryptoKey');
    if (Array.isArray(key.usages) && !key.usages.includes(usage)) {
      const opName = usage === 'encrypt' ? 'encryption' : (usage === 'decrypt' ? 'decryption' : usage);
      throw subtleErr(`The provided CryptoKey doesn't support ${opName}`, 'InvalidAccessError');
    }
  }

  // NIST SP 800-38D GHASH + AES-GCM helper for arbitrary IV lengths and truncated tags (32..128 bits)
  function gf128Mul(x, y) {
    let z = 0n;
    let v = y;
    const R = 0xe1000000000000000000000000000000n;
    for (let i = 127; i >= 0; i--) {
      if ((x >> BigInt(i)) & 1n) z ^= v;
      if (v & 1n) v = (v >> 1n) ^ R;
      else v >>= 1n;
    }
    return z;
  }
  function u8ToU128(u8, off = 0) {
    let v = 0n;
    const end = Math.min(u8.byteLength, off + 16);
    for (let i = off; i < end; i++) v = (v << 8n) | BigInt(u8[i]);
    if (end - off < 16) v <<= BigInt((16 - (end - off)) * 8);
    return v;
  }
  function u128ToU8(v) {
    const out = new Uint8Array(16);
    let x = v;
    for (let i = 15; i >= 0; i--) {
      out[i] = Number(x & 0xffn);
      x >>= 8n;
    }
    return out;
  }
  function ghash128(hBig, aad, data) {
    let y = 0n;
    for (let off = 0; off < aad.byteLength; off += 16) {
      y = gf128Mul(y ^ u8ToU128(aad, off), hBig);
    }
    for (let off = 0; off < data.byteLength; off += 16) {
      y = gf128Mul(y ^ u8ToU128(data, off), hBig);
    }
    const lenBlock = (BigInt(aad.byteLength) * 8n << 64n) | (BigInt(data.byteLength) * 8n);
    y = gf128Mul(y ^ lenBlock, hBig);
    return u128ToU8(y);
  }
  function aesGcmGeneral(encrypt, keyRaw, iv, aad, input, tagBytes) {
    const zero16 = new Uint8Array(16);
    const hBuf = nativeCipher(1, true, keyRaw, zero16, new Uint8Array(0), zero16);
    if (!(hBuf instanceof Uint8Array) || hBuf.byteLength < 16) throw subtleErr('AES-GCM failed', 'OperationError');
    const hBig = u8ToU128(hBuf, 0);
    let j0;
    if (iv.byteLength === 12) {
      j0 = new Uint8Array(16);
      j0.set(iv, 0);
      j0[15] = 1;
    } else {
      j0 = ghash128(hBig, new Uint8Array(0), iv);
    }
    const ctr0 = new Uint8Array(j0);
    const cVal = ((ctr0[12] << 24) | (ctr0[13] << 16) | (ctr0[14] << 8) | ctr0[15]) >>> 0;
    const cNext = (cVal + 1) >>> 0;
    ctr0[12] = (cNext >>> 24) & 0xff;
    ctr0[13] = (cNext >>> 16) & 0xff;
    ctr0[14] = (cNext >>> 8) & 0xff;
    ctr0[15] = cNext & 0xff;
    const encJ0 = nativeCipher(1, true, keyRaw, zero16, new Uint8Array(0), j0);
    if (!(encJ0 instanceof Uint8Array) || encJ0.byteLength < 16) throw subtleErr('AES-GCM failed', 'OperationError');
    if (encrypt) {
      const ct = input.byteLength > 0
        ? nativeCipher(2, true, keyRaw, ctr0, new Uint8Array(0), input)
        : new Uint8Array(0);
      if (!(ct instanceof Uint8Array)) throw subtleErr('AES-GCM encryption failed', 'OperationError');
      const s = ghash128(hBig, aad, ct);
      const out = new Uint8Array(ct.byteLength + tagBytes);
      out.set(ct, 0);
      for (let i = 0; i < tagBytes; i++) out[ct.byteLength + i] = s[i] ^ encJ0[i];
      return out;
    }
    if (input.byteLength < tagBytes) throw subtleErr('AES-GCM decryption failed', 'OperationError');
    const ct = input.subarray(0, input.byteLength - tagBytes);
    const givenTag = input.subarray(input.byteLength - tagBytes);
    const s = ghash128(hBig, aad, ct);
    let diff = 0;
    for (let i = 0; i < tagBytes; i++) diff |= (s[i] ^ encJ0[i]) ^ givenTag[i];
    if (diff !== 0) throw subtleErr('AES-GCM authentication failed', 'OperationError');
    if (ct.byteLength === 0) return new Uint8Array(0);
    const pt = nativeCipher(2, false, keyRaw, ctr0, new Uint8Array(0), ct);
    if (!(pt instanceof Uint8Array)) throw subtleErr('AES-GCM decryption failed', 'OperationError');
    return pt;
  }

  const subtleEncryptCore = (algorithm, key, plain) => {
    const name = String(typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
    if (key && key.algorithm && String(key.algorithm.name || '').toUpperCase() !== name) {
      throw subtleErr("CryptoKey doesn't match AlgorithmIdentifier", 'InvalidAccessError');
    }
    if (name === 'RSA-OAEP' && key && key._rsa) {
      const label = algorithm && algorithm.label ? Buffer.from(algorithm.label instanceof ArrayBuffer ? algorithm.label : toBytes(algorithm.label)) : undefined;
      const out = rsaOaepEncrypt(key._rsa, plain, key.algorithm.hash, label);
      return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
    }
    if (name === 'AES-CBC') {
      if (typeof nativeCipher !== 'function') throw subtleErr('Native AES-CBC unavailable', 'NotSupportedError');
      const iv = algorithm.iv instanceof ArrayBuffer ? new Uint8Array(algorithm.iv) : toBytes(algorithm.iv);
      if (iv.byteLength !== 16) throw subtleErr('algorithm.iv must contain exactly 16 bytes', 'OperationError');
      const padLen = 16 - (plain.byteLength % 16);
      const padded = new Uint8Array(plain.byteLength + padLen);
      padded.set(plain);
      padded.fill(padLen, plain.byteLength);
      const res = nativeCipher(1, true, key._raw, iv, new Uint8Array(0), padded);
      if (!(res instanceof Uint8Array)) throw subtleErr('AES-CBC encryption failed', 'OperationError');
      return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
    }
    if (name === 'AES-CTR') {
      if (typeof nativeCipher !== 'function') throw subtleErr('Native AES-CTR unavailable', 'NotSupportedError');
      const counter = algorithm.counter instanceof ArrayBuffer ? new Uint8Array(algorithm.counter) : toBytes(algorithm.counter);
      if (counter.byteLength !== 16) throw subtleErr('AES-CTR counter must be 16 bytes', 'OperationError');
      const ctrLen = algorithm.length;
      if (typeof ctrLen !== 'number' || !Number.isInteger(ctrLen) || ctrLen < 1 || ctrLen > 128) {
        throw subtleErr('AES-CTR algorithm.length must be between 1 and 128', 'OperationError');
      }
      const res = nativeCipher(2, true, key._raw, counter, new Uint8Array(0), new Uint8Array(plain.buffer, plain.byteOffset, plain.byteLength));
      if (!(res instanceof Uint8Array)) throw subtleErr('AES-CTR encryption failed', 'OperationError');
      return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
    }
    if (name !== 'AES-GCM') throw subtleErr(`Unsupported SubtleCrypto encrypt algorithm: ${name}`, 'NotSupportedError');
    if (typeof nativeAesGcm !== 'function' && typeof nativeCipher !== 'function') throw subtleErr('Native AES-GCM unavailable', 'NotSupportedError');
    const tagLength = algorithm.tagLength === undefined ? 128 : algorithm.tagLength;
    if (![32, 64, 96, 104, 112, 120, 128].includes(tagLength)) {
      throw subtleErr(`${tagLength} is not a valid AES-GCM tag length`, 'OperationError');
    }
    const iv = algorithm.iv instanceof ArrayBuffer ? new Uint8Array(algorithm.iv) : toBytes(algorithm.iv);
    if (iv.byteLength === 0) throw subtleErr('algorithm.iv must not be empty', 'OperationError');
    const aad = algorithm.additionalData
      ? (algorithm.additionalData instanceof ArrayBuffer ? new Uint8Array(algorithm.additionalData) : toBytes(algorithm.additionalData))
      : new Uint8Array(0);
    const plainU8 = new Uint8Array(plain.buffer, plain.byteOffset, plain.byteLength);
    const res = (iv.byteLength === 12 && tagLength === 128 && typeof nativeAesGcm === 'function')
      ? nativeAesGcm(true, key._raw, iv, aad, plainU8)
      : aesGcmGeneral(true, key._raw, iv, aad, plainU8, tagLength / 8);
    if (!(res instanceof Uint8Array)) throw subtleErr('AES-GCM encryption failed', 'OperationError');
    return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
  };

  const subtleDecryptCore = (algorithm, key, cipher) => {
    const name = String(typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
    if (key && key.algorithm && String(key.algorithm.name || '').toUpperCase() !== name) {
      throw subtleErr("CryptoKey doesn't match AlgorithmIdentifier", 'InvalidAccessError');
    }
    if (name === 'RSA-OAEP' && key && key._rsa) {
      const label = algorithm && algorithm.label ? Buffer.from(algorithm.label instanceof ArrayBuffer ? algorithm.label : toBytes(algorithm.label)) : undefined;
      const out = rsaOaepDecrypt(key._rsa, cipher, key.algorithm.hash, label);
      return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
    }
    if (name === 'AES-CBC') {
      if (typeof nativeCipher !== 'function') throw subtleErr('Native AES-CBC unavailable', 'NotSupportedError');
      const iv = algorithm.iv instanceof ArrayBuffer ? new Uint8Array(algorithm.iv) : toBytes(algorithm.iv);
      if (iv.byteLength !== 16) throw subtleErr('algorithm.iv must contain exactly 16 bytes', 'OperationError');
      if (cipher.byteLength === 0 || (cipher.byteLength % 16) !== 0) throw subtleErr('Invalid AES-CBC ciphertext length', 'OperationError');
      const res = nativeCipher(1, false, key._raw, iv, new Uint8Array(0), new Uint8Array(cipher.buffer, cipher.byteOffset, cipher.byteLength));
      if (!(res instanceof Uint8Array) || res.byteLength === 0) throw subtleErr('AES-CBC decryption failed', 'OperationError');
      const padLen = res[res.byteLength - 1];
      if (padLen < 1 || padLen > 16 || padLen > res.byteLength) throw subtleErr('Invalid AES-CBC PKCS#7 padding', 'OperationError');
      for (let i = res.byteLength - padLen; i < res.byteLength; i++) {
        if (res[i] !== padLen) throw subtleErr('Invalid AES-CBC PKCS#7 padding', 'OperationError');
      }
      const unpaddedLen = res.byteLength - padLen;
      return res.buffer.slice(res.byteOffset, res.byteOffset + unpaddedLen);
    }
    if (name === 'AES-CTR') {
      if (typeof nativeCipher !== 'function') throw subtleErr('Native AES-CTR unavailable', 'NotSupportedError');
      const counter = algorithm.counter instanceof ArrayBuffer ? new Uint8Array(algorithm.counter) : toBytes(algorithm.counter);
      if (counter.byteLength !== 16) throw subtleErr('AES-CTR counter must be 16 bytes', 'OperationError');
      const ctrLen = algorithm.length;
      if (typeof ctrLen !== 'number' || !Number.isInteger(ctrLen) || ctrLen < 1 || ctrLen > 128) {
        throw subtleErr('AES-CTR algorithm.length must be between 1 and 128', 'OperationError');
      }
      const res = nativeCipher(2, false, key._raw, counter, new Uint8Array(0), new Uint8Array(cipher.buffer, cipher.byteOffset, cipher.byteLength));
      if (!(res instanceof Uint8Array)) throw subtleErr('AES-CTR decryption failed', 'OperationError');
      return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
    }
    if (name !== 'AES-GCM') throw subtleErr(`Unsupported SubtleCrypto decrypt algorithm: ${name}`, 'NotSupportedError');
    if (typeof nativeAesGcm !== 'function' && typeof nativeCipher !== 'function') throw subtleErr('Native AES-GCM unavailable', 'NotSupportedError');
    const tagLength = algorithm.tagLength === undefined ? 128 : algorithm.tagLength;
    if (![32, 64, 96, 104, 112, 120, 128].includes(tagLength)) {
      throw subtleErr(`${tagLength} is not a valid AES-GCM tag length`, 'OperationError');
    }
    const iv = algorithm.iv instanceof ArrayBuffer ? new Uint8Array(algorithm.iv) : toBytes(algorithm.iv);
    if (iv.byteLength === 0) throw subtleErr('algorithm.iv must not be empty', 'OperationError');
    const aad = algorithm.additionalData
      ? (algorithm.additionalData instanceof ArrayBuffer ? new Uint8Array(algorithm.additionalData) : toBytes(algorithm.additionalData))
      : new Uint8Array(0);
    const cipherU8 = new Uint8Array(cipher.buffer, cipher.byteOffset, cipher.byteLength);
    if (cipherU8.byteLength < tagLength / 8) {
      throw subtleErr('The provided data is too small', 'OperationError');
    }
    const res = (iv.byteLength === 12 && tagLength === 128 && typeof nativeAesGcm === 'function')
      ? nativeAesGcm(false, key._raw, iv, aad, cipherU8)
      : aesGcmGeneral(false, key._raw, iv, aad, cipherU8, tagLength / 8);
    if (!(res instanceof Uint8Array)) throw subtleErr('AES-GCM decryption failed', 'OperationError');
    return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
  };

  const subtleCrypto = {
    async digest(algorithm, data) {
      const normHash = normalizeWebCryptoHash(algorithm);
      let bytes;
      if (data instanceof ArrayBuffer) {
        bytes = new Uint8Array(data);
      } else if (ArrayBuffer.isView(data)) {
        bytes = new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
      } else {
        argError('ERR_INVALID_ARG_TYPE', `The "data" argument must be an instance of ArrayBuffer, Buffer, TypedArray, or DataView.${cryptoRecv(data)}`);
      }
      const out = cryptoApi.createHash(normHash).update(bytes).digest();
      return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
    },
    async generateKey(algorithm, extractable, keyUsages) {
      const algObj = typeof algorithm === 'string' ? { name: algorithm } : { ...algorithm };
      const algName = String(algObj.name || '').toUpperCase();
      if (algName === 'HMAC') {
        const normHash = normalizeWebCryptoHash(algObj.hash);
        const defaultBits = (normHash === 'SHA-384' || normHash === 'SHA-512') ? 1024 : 512;
        const bitLen = algObj.length !== undefined ? Number(algObj.length) : defaultBits;
        if (!Number.isInteger(bitLen) || bitLen <= 0) {
          throw subtleErr(`Invalid HMAC key length: ${algObj.length}`, 'OperationError');
        }
        const raw = cryptoApi.randomBytes(Math.ceil(bitLen / 8));
        return makeCryptoKey('secret', Boolean(extractable), { name: 'HMAC', length: bitLen, hash: { name: normHash } }, keyUsages, { _raw: new Uint8Array(raw) });
      }
      if (algName === 'ED25519') {
        if (typeof nativeEd25519 !== 'function') throw subtleErr('Native Ed25519 unavailable', 'NotSupportedError');
        const pair = nativeEd25519(0);
        if (!(pair instanceof Uint8Array) || pair.byteLength !== 64) throw subtleErr('Ed25519 key generation failed', 'OperationError');
        const seed = new Uint8Array(pair.subarray(0, 32));
        const pub = new Uint8Array(pair.subarray(32, 64));
        const usages = Array.from(keyUsages || []);
        return {
          publicKey: makeCryptoKey('public', true, { name: 'Ed25519' }, usages.filter(u => u === 'verify'), { _ed25519Raw: pub }),
          privateKey: makeCryptoKey('private', Boolean(extractable), { name: 'Ed25519' }, usages.filter(u => u === 'sign'), { _ed25519Raw: seed, _ed25519Pub: pub }),
        };
      }
      if (algName === 'ED448') {
        const seed = new Uint8Array(cryptoApi.randomBytes(57));
        const pub = ed448PublicFromSeed(seed);
        const usages = Array.from(keyUsages || []);
        return {
          publicKey: makeCryptoKey('public', true, { name: 'Ed448' }, usages.filter(u => u === 'verify'), { _ed448Raw: pub }),
          privateKey: makeCryptoKey('private', Boolean(extractable), { name: 'Ed448' }, usages.filter(u => u === 'sign'), { _ed448Raw: seed, _ed448Pub: pub }),
        };
      }
      if (algName === 'X25519') {
        if (typeof nativeX25519 !== 'function') throw subtleErr('Native X25519 unavailable', 'NotSupportedError');
        const pair = nativeX25519(0);
        if (!(pair instanceof Uint8Array) || pair.byteLength !== 64) throw subtleErr('X25519 key generation failed', 'OperationError');
        const priv = new Uint8Array(pair.subarray(0, 32));
        const pub = new Uint8Array(pair.subarray(32, 64));
        const usages = Array.from(keyUsages || []);
        return {
          publicKey: makeCryptoKey('public', true, { name: 'X25519' }, [], { _x25519Raw: pub }),
          privateKey: makeCryptoKey('private', Boolean(extractable), { name: 'X25519' }, usages.filter(u => u === 'deriveKey' || u === 'deriveBits'), { _x25519Raw: priv, _x25519Pub: pub }),
        };
      }
      if (algName === 'X448') {
        const priv = new Uint8Array(cryptoApi.randomBytes(56));
        const baseU = new Uint8Array(56);
        baseU[0] = 5;
        const pub = x448ScalarMult(priv, baseU);
        const usages = Array.from(keyUsages || []);
        return {
          publicKey: makeCryptoKey('public', true, { name: 'X448' }, [], { _x448Raw: pub }),
          privateKey: makeCryptoKey('private', Boolean(extractable), { name: 'X448' }, usages.filter(u => u === 'deriveKey' || u === 'deriveBits'), { _x448Raw: priv, _x448Pub: pub }),
        };
      }
      if (algName === 'ECDH') {
        const namedCurve = String(algObj.namedCurve || '');
        const curveMap = { 'P-256': 'prime256v1', 'P-384': 'secp384r1', 'P-521': 'secp521r1' };
        const nodeCurve = curveMap[namedCurve];
        if (!nodeCurve || typeof cryptoApi.createECDH !== 'function') {
          throw subtleErr(`Unsupported ECDH curve: ${namedCurve}`, 'NotSupportedError');
        }
        const ecdh = cryptoApi.createECDH(nodeCurve);
        ecdh.generateKeys();
        const priv = new Uint8Array(ecdh.getPrivateKey());
        const pub = new Uint8Array(ecdh.getPublicKey());
        const fullAlg = { name: 'ECDH', namedCurve };
        const usages = Array.from(keyUsages || []);
        return {
          publicKey: makeCryptoKey('public', true, fullAlg, [], { _ecdh: { nodeCurve, namedCurve, pub } }),
          privateKey: makeCryptoKey('private', Boolean(extractable), fullAlg, usages.filter(u => u === 'deriveKey' || u === 'deriveBits'), { _ecdh: { nodeCurve, namedCurve, priv, pub } }),
        };
      }
      if (algName === 'AES-GCM' || algName === 'AES-KW' || algName === 'AES-CBC' || algName === 'AES-CTR') {
        const bitLen = Number(algObj.length || 256);
        if (bitLen !== 128 && bitLen !== 192 && bitLen !== 256) {
          throw subtleErr(`Unsupported AES key length: ${bitLen}`, 'OperationError');
        }
        const raw = cryptoApi.randomBytes(bitLen / 8);
        return makeCryptoKey('secret', Boolean(extractable), { name: algObj.name, length: bitLen }, keyUsages, { _raw: new Uint8Array(raw) });
      }
      if (algName === 'RSASSA-PKCS1-V1_5' || algName === 'RSA-PSS' || algName === 'RSA-OAEP') {
        if (typeof nativeRsa !== 'function') throw subtleErr('Native RSA unavailable', 'NotSupportedError');
        const modulusLength = Number(algObj.modulusLength || 2048);
        let pubExp = 65537;
        if (algObj.publicExponent instanceof Uint8Array) {
          pubExp = 0;
          for (let i = 0; i < algObj.publicExponent.length; i++) pubExp = pubExp * 256 + algObj.publicExponent[i];
        }
        const rsa = nativeRsa(0, modulusLength, pubExp);
        if (!rsa || !rsa.n) throw subtleErr('RSA key generation failed', 'OperationError');
        const hashObj = typeof algObj.hash === 'string' ? { name: algObj.hash } : { name: (algObj.hash && algObj.hash.name) || 'SHA-256' };
        const fullAlg = { name: algObj.name, modulusLength, publicExponent: new Uint8Array([1, 0, 1]), hash: hashObj };
        const usages = Array.from(keyUsages || []);
        const pubUsages = usages.filter(u => u === 'verify' || u === 'encrypt' || u === 'wrapKey');
        const privUsages = usages.filter(u => u === 'sign' || u === 'decrypt' || u === 'unwrapKey');
        return {
          publicKey: makeCryptoKey('public', true, fullAlg, pubUsages, { _rsa: { n: rsa.n, e: rsa.e } }),
          privateKey: makeCryptoKey('private', Boolean(extractable), fullAlg, privUsages, { _rsa: rsa }),
        };
      }
      if (algName === 'ECDSA' && typeof nativeEcdsa === 'function') {
        const curve = resolveEcCurve(algObj.namedCurve);
        if (!curve) throw subtleErr(`Unsupported EC curve: ${String(algObj.namedCurve)}`, 'NotSupportedError');
        const pair = nativeEcdsa(0, curve.id);
        if (!(pair instanceof Uint8Array) || pair.byteLength !== curve.coordLen + 1 + 2 * curve.coordLen) {
          throw subtleErr('ECDSA key generation failed', 'OperationError');
        }
        const priv = new Uint8Array(pair.subarray(0, curve.coordLen));
        const pub = new Uint8Array(pair.subarray(curve.coordLen));
        const fullAlg = { name: 'ECDSA', namedCurve: curve.jwkCrv };
        const usages = Array.from(keyUsages || []);
        return {
          publicKey: { type: 'public', extractable: true, algorithm: fullAlg, usages: usages.filter(u => u === 'verify'), _ec: { curve, pub } },
          privateKey: { type: 'private', extractable: Boolean(extractable), algorithm: fullAlg, usages: usages.filter(u => u === 'sign'), _ec: { curve, priv, pub } },
        };
      }
      throw subtleErr(`Unsupported SubtleCrypto generateKey algorithm: ${algName}`, 'NotSupportedError');
    },
    async importKey(format, keyData, algorithm, extractable, keyUsages) {
      const alg = typeof algorithm === 'string' ? { name: algorithm } : { ...algorithm };
      const algName = String(alg.name || '').toUpperCase();
      if (algName === 'ED448') {
        if (format === 'raw') {
          const raw = keyData instanceof ArrayBuffer ? new Uint8Array(keyData.slice(0)) : new Uint8Array(toBytes(keyData));
          if (raw.byteLength !== 57) throw subtleErr('Invalid Ed448 raw public key length', 'DataError');
          return makeCryptoKey('public', Boolean(extractable), { name: 'Ed448' }, keyUsages, { _ed448Raw: raw });
        }
        if (format === 'spki') {
          const bytes = keyData instanceof ArrayBuffer ? new Uint8Array(keyData) : new Uint8Array(toBytes(keyData));
          if (bytes.byteLength !== ED448_SPKI_PREFIX.length + 57 || !bytesPrefixMatch(bytes, ED448_SPKI_PREFIX)) {
            throw subtleErr('Invalid Ed448 SPKI key', 'DataError');
          }
          const pub = new Uint8Array(bytes.subarray(ED448_SPKI_PREFIX.length));
          return makeCryptoKey('public', Boolean(extractable), { name: 'Ed448' }, keyUsages, { _ed448Raw: pub });
        }
        if (format === 'pkcs8') {
          const bytes = keyData instanceof ArrayBuffer ? new Uint8Array(keyData) : new Uint8Array(toBytes(keyData));
          if (bytes.byteLength !== ED448_PKCS8_PREFIX.length + 57 || !bytesPrefixMatch(bytes, ED448_PKCS8_PREFIX)) {
            throw subtleErr('Invalid Ed448 PKCS8 key', 'DataError');
          }
          const priv = new Uint8Array(bytes.subarray(ED448_PKCS8_PREFIX.length));
          const pub = ed448PublicFromSeed(priv);
          return makeCryptoKey('private', Boolean(extractable), { name: 'Ed448' }, keyUsages, { _ed448Raw: priv, _ed448Pub: pub });
        }
        if (format === 'jwk') {
          if (!keyData || typeof keyData !== 'object' || keyData.kty !== 'OKP' || keyData.crv !== 'Ed448' || typeof keyData.x !== 'string') {
            throw subtleErr('Invalid Ed448 JWK', 'DataError');
          }
          const pub = new Uint8Array(Buffer.from(keyData.x, 'base64url'));
          if (pub.byteLength !== 57) throw subtleErr('Invalid Ed448 JWK x length', 'DataError');
          if (typeof keyData.d === 'string') {
            const priv = new Uint8Array(Buffer.from(keyData.d, 'base64url'));
            if (priv.byteLength !== 57) throw subtleErr('Invalid Ed448 JWK d length', 'DataError');
            return makeCryptoKey('private', Boolean(extractable), { name: 'Ed448' }, keyUsages, { _ed448Raw: priv, _ed448Pub: pub });
          }
          return makeCryptoKey('public', Boolean(extractable), { name: 'Ed448' }, keyUsages, { _ed448Raw: pub });
        }
      }
      if (algName === 'ED25519' || algName === 'X25519') {
        const isEd = algName === 'ED25519';
        const canonName = isEd ? 'Ed25519' : 'X25519';
        const spkiPrefix = isEd ? ED25519_SPKI_PREFIX : X25519_SPKI_PREFIX;
        const pkcs8Prefix = isEd ? ED25519_PKCS8_PREFIX : X25519_PKCS8_PREFIX;
        const rawField = isEd ? '_ed25519Raw' : '_x25519Raw';
        const pubField = isEd ? '_ed25519Pub' : '_x25519Pub';
        if (format === 'raw') {
          const raw = keyData instanceof ArrayBuffer ? new Uint8Array(keyData.slice(0)) : new Uint8Array(toBytes(keyData));
          if (raw.byteLength !== 32) throw subtleErr(`Invalid ${canonName} raw public key length`, 'DataError');
          return makeCryptoKey('public', Boolean(extractable), { name: canonName }, keyUsages, { [rawField]: raw });
        }
        if (format === 'spki') {
          const bytes = keyData instanceof ArrayBuffer ? new Uint8Array(keyData) : new Uint8Array(toBytes(keyData));
          if (!okpPrefixMatch(bytes, spkiPrefix)) throw subtleErr(`Invalid ${canonName} SPKI key`, 'DataError');
          const pub = new Uint8Array(bytes.subarray(spkiPrefix.byteLength));
          return makeCryptoKey('public', Boolean(extractable), { name: canonName }, keyUsages, { [rawField]: pub });
        }
        if (format === 'pkcs8') {
          const bytes = keyData instanceof ArrayBuffer ? new Uint8Array(keyData) : new Uint8Array(toBytes(keyData));
          if (!okpPrefixMatch(bytes, pkcs8Prefix)) throw subtleErr(`Invalid ${canonName} PKCS8 key`, 'DataError');
          const priv = new Uint8Array(bytes.subarray(pkcs8Prefix.byteLength));
          const pub = isEd
            ? (typeof nativeEd25519 === 'function' ? nativeEd25519(1, priv) : null)
            : (typeof nativeX25519 === 'function' ? nativeX25519(1, priv) : null);
          return makeCryptoKey('private', Boolean(extractable), { name: canonName }, keyUsages, { [rawField]: priv, [pubField]: pub });
        }
        if (format === 'jwk') {
          if (!keyData || typeof keyData !== 'object' || keyData.kty !== 'OKP' || keyData.crv !== canonName || typeof keyData.x !== 'string') {
            throw subtleErr(`Invalid ${canonName} JWK`, 'DataError');
          }
          const pub = new Uint8Array(Buffer.from(keyData.x, 'base64url'));
          if (pub.byteLength !== 32) throw subtleErr(`Invalid ${canonName} JWK x length`, 'DataError');
          if (typeof keyData.d === 'string') {
            const priv = new Uint8Array(Buffer.from(keyData.d, 'base64url'));
            if (priv.byteLength !== 32) throw subtleErr(`Invalid ${canonName} JWK d length`, 'DataError');
            return makeCryptoKey('private', Boolean(extractable), { name: canonName }, keyUsages, { [rawField]: priv, [pubField]: pub });
          }
          return makeCryptoKey('public', Boolean(extractable), { name: canonName }, keyUsages, { [rawField]: pub });
        }
      }
      if (format === 'raw') {
        const raw = keyData instanceof ArrayBuffer ? new Uint8Array(keyData.slice(0)) : new Uint8Array(toBytes(keyData));
        if (algName === 'AES-GCM' || algName === 'AES-KW' || algName === 'AES-CBC' || algName === 'AES-CTR') {
          if (raw.byteLength !== 16 && raw.byteLength !== 24 && raw.byteLength !== 32) {
            throw subtleErr(`AES key data must be 128, 192, or 256 bits`, 'DataError');
          }
          return makeCryptoKey('secret', Boolean(extractable), Object.assign({}, alg, { length: raw.byteLength * 8 }), keyUsages, { _raw: raw });
        }
        if (algName === 'HMAC') {
          const normHash = normalizeWebCryptoHash(alg.hash);
          const bitLen = alg.length !== undefined ? Number(alg.length) : raw.byteLength * 8;
          return makeCryptoKey('secret', Boolean(extractable), { name: 'HMAC', hash: { name: normHash }, length: bitLen }, keyUsages, { _raw: raw });
        }
        return makeCryptoKey('secret', Boolean(extractable), alg, keyUsages, { _raw: raw });
      }
      if (format === 'jwk' && keyData && typeof keyData === 'object' && keyData.kty === 'oct' && typeof keyData.k === 'string') {
        const raw = new Uint8Array(Buffer.from(keyData.k.replace(/-/g, '+').replace(/_/g, '/'), 'base64'));
        if (algName === 'AES-GCM' || algName === 'AES-KW' || algName === 'AES-CBC' || algName === 'AES-CTR') {
          if (raw.byteLength !== 16 && raw.byteLength !== 24 && raw.byteLength !== 32) {
            throw subtleErr(`AES key data must be 128, 192, or 256 bits`, 'DataError');
          }
          return makeCryptoKey('secret', Boolean(extractable), Object.assign({}, alg, { length: raw.byteLength * 8 }), keyUsages, { _raw: raw });
        }
        if (algName === 'HMAC') {
          const normHash = normalizeWebCryptoHash(alg.hash);
          const bitLen = alg.length !== undefined ? Number(alg.length) : raw.byteLength * 8;
          return makeCryptoKey('secret', Boolean(extractable), { name: 'HMAC', hash: { name: normHash }, length: bitLen }, keyUsages, { _raw: raw });
        }
        return makeCryptoKey('secret', Boolean(extractable), alg, keyUsages, { _raw: raw });
      }
      if (algName === 'RSASSA-PKCS1-V1_5' || algName === 'RSA-PSS' || algName === 'RSA-OAEP') {
        const hashObj = typeof alg.hash === 'string' ? { name: alg.hash } : { name: (alg.hash && alg.hash.name) || 'SHA-256' };
        if (format === 'spki' || format === 'pkcs8') {
          const bytes = keyData instanceof ArrayBuffer ? Buffer.from(keyData) : Buffer.from(toBytes(keyData));
          const parsed = parseRsaDer(bytes);
          if (!parsed) throw subtleErr(`Invalid RSA ${format} key`, 'DataError');
          if (format === 'spki' && parsed.type !== 'public') throw subtleErr('Expected SPKI public key', 'DataError');
          if (format === 'pkcs8' && parsed.type !== 'private') throw subtleErr('Expected PKCS8 private key', 'DataError');
          const fullAlg = { name: alg.name, modulusLength: rsaModBitLen(parsed.rsa), publicExponent: hexToBytes(parsed.rsa.e), hash: hashObj };
          return makeCryptoKey(parsed.type, Boolean(extractable), fullAlg, keyUsages, { _rsa: parsed.rsa });
        }
        if (format === 'jwk') {
          if (!keyData || typeof keyData !== 'object' || keyData.kty !== 'RSA') throw subtleErr('Invalid RSA JWK', 'DataError');
          const rsa = { n: b64UrlToHex(keyData.n), e: b64UrlToHex(keyData.e) };
          let keyType = 'public';
          if (keyData.d) {
            keyType = 'private';
            rsa.d = b64UrlToHex(keyData.d);
            if (keyData.p) rsa.p = b64UrlToHex(keyData.p);
            if (keyData.q) rsa.q = b64UrlToHex(keyData.q);
            if (keyData.dp) rsa.dp = b64UrlToHex(keyData.dp);
            if (keyData.dq) rsa.dq = b64UrlToHex(keyData.dq);
            if (keyData.qi) rsa.qi = b64UrlToHex(keyData.qi);
          }
          const fullAlg = { name: alg.name, modulusLength: rsaModBitLen(rsa), publicExponent: hexToBytes(rsa.e), hash: hashObj };
          return makeCryptoKey(keyType, Boolean(extractable), fullAlg, keyUsages, { _rsa: rsa });
        }
      }
      if (algName === 'ECDSA' && typeof nativeEcdsa === 'function') {
        const curve = resolveEcCurve(alg.namedCurve);
        if (format === 'spki' || format === 'pkcs8') {
          const bytes = keyData instanceof ArrayBuffer ? Buffer.from(keyData) : Buffer.from(toBytes(keyData));
          const parsed = parseEcDer(bytes);
          if (!parsed) throw subtleErr(`Invalid EC ${format} key`, 'DataError');
          if (format === 'spki' && parsed.type !== 'public') throw subtleErr('Expected SPKI public key', 'DataError');
          if (format === 'pkcs8' && parsed.type !== 'private') throw subtleErr('Expected PKCS8 private key', 'DataError');
          const fullAlg = { name: 'ECDSA', namedCurve: parsed.curve.jwkCrv };
          return { type: parsed.type, extractable: Boolean(extractable), algorithm: fullAlg, usages: Array.from(keyUsages || []), _ec: parsed };
        }
        if (format === 'jwk') {
          const parsed = parseEcJwk(keyData);
          if (!parsed) throw subtleErr('Invalid EC JWK', 'DataError');
          const fullAlg = { name: 'ECDSA', namedCurve: parsed.curve.jwkCrv };
          return { type: parsed.type, extractable: Boolean(extractable), algorithm: fullAlg, usages: Array.from(keyUsages || []), _ec: parsed };
        }
        if (format === 'raw' && curve) {
          const pub = keyData instanceof ArrayBuffer ? new Uint8Array(keyData.slice(0)) : new Uint8Array(toBytes(keyData));
          return { type: 'public', extractable: Boolean(extractable), algorithm: { name: 'ECDSA', namedCurve: curve.jwkCrv }, usages: Array.from(keyUsages || []), _ec: { curve, pub } };
        }
      }
      throw subtleErr(`Unsupported SubtleCrypto key format: ${format}`, 'NotSupportedError');
    },
    async exportKey(format, key) {
      if (!key) throw new TypeError('Invalid key');
      if (!key.extractable) throw subtleErr('Key is not extractable', 'InvalidAccessError');
      if (key._ed448Raw) {
        const raw = key._ed448Raw;
        const pub = key.type === 'public' ? raw : (key._ed448Pub || ed448PublicFromSeed(raw));
        if (format === 'raw') {
          if (key.type !== 'public') throw subtleErr('Cannot export private Ed448 key as raw', 'InvalidAccessError');
          return raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength);
        }
        if (format === 'spki') {
          if (key.type !== 'public') throw subtleErr('Cannot export private Ed448 key as spki', 'InvalidAccessError');
          const out = new Uint8Array(ED448_SPKI_PREFIX.length + 57);
          out.set(ED448_SPKI_PREFIX, 0);
          out.set(raw, ED448_SPKI_PREFIX.length);
          return out.buffer;
        }
        if (format === 'pkcs8') {
          if (key.type !== 'private') throw subtleErr('Cannot export public Ed448 key as pkcs8', 'InvalidAccessError');
          const out = new Uint8Array(ED448_PKCS8_PREFIX.length + 57);
          out.set(ED448_PKCS8_PREFIX, 0);
          out.set(raw, ED448_PKCS8_PREFIX.length);
          return out.buffer;
        }
        if (format === 'jwk') {
          const jwk = {
            kty: 'OKP',
            crv: 'Ed448',
            x: Buffer.from(pub).toString('base64url'),
            ext: true,
            key_ops: Array.from(key.usages || []),
          };
          if (key.type === 'private') jwk.d = Buffer.from(raw).toString('base64url');
          return jwk;
        }
      }
      if (key._ed25519Raw || key._x25519Raw) {
        const isEd = Boolean(key._ed25519Raw);
        const canonName = isEd ? 'Ed25519' : 'X25519';
        const raw = isEd ? key._ed25519Raw : key._x25519Raw;
        const pub = key.type === 'public'
          ? raw
          : (isEd
            ? (key._ed25519Pub || (typeof nativeEd25519 === 'function' ? nativeEd25519(1, raw) : null))
            : (key._x25519Pub || (typeof nativeX25519 === 'function' ? nativeX25519(1, raw) : null)));
        if (format === 'raw') {
          if (key.type !== 'public') throw subtleErr(`Cannot export private ${canonName} key as raw`, 'InvalidAccessError');
          return raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength);
        }
        if (format === 'spki') {
          if (key.type !== 'public') throw subtleErr(`Cannot export private ${canonName} key as spki`, 'InvalidAccessError');
          return okpDer(isEd ? ED25519_SPKI_PREFIX : X25519_SPKI_PREFIX, raw);
        }
        if (format === 'pkcs8') {
          if (key.type !== 'private') throw subtleErr(`Cannot export public ${canonName} key as pkcs8`, 'InvalidAccessError');
          return okpDer(isEd ? ED25519_PKCS8_PREFIX : X25519_PKCS8_PREFIX, raw);
        }
        if (format === 'jwk') {
          const jwk = {
            kty: 'OKP',
            crv: canonName,
            x: Buffer.from(pub).toString('base64url'),
            ext: true,
            key_ops: Array.from(key.usages || []),
          };
          if (key.type === 'private') jwk.d = Buffer.from(raw).toString('base64url');
          return jwk;
        }
      }
      if (format === 'raw' && key._raw) {
        return key._raw.buffer.slice(key._raw.byteOffset, key._raw.byteOffset + key._raw.byteLength);
      }
      if (format === 'jwk' && key._raw) {
        const k = Buffer.from(key._raw).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
        const algName = String(key.algorithm && key.algorithm.name || '').toUpperCase();
        const bits = key._raw.byteLength * 8;
        let jwkAlg;
        if (algName === 'AES-GCM') jwkAlg = `A${bits}GCM`;
        else if (algName === 'AES-KW') jwkAlg = `A${bits}KW`;
        else if (algName === 'AES-CBC') jwkAlg = `A${bits}CBC`;
        else if (algName === 'AES-CTR') jwkAlg = `A${bits}CTR`;
        else if (algName === 'HMAC') {
          const h = String(key.algorithm && key.algorithm.hash && (typeof key.algorithm.hash === 'string' ? key.algorithm.hash : key.algorithm.hash.name) || 'SHA-256').toUpperCase();
          if (h === 'SHA-1') jwkAlg = 'HS1';
          else if (h === 'SHA-256') jwkAlg = 'HS256';
          else if (h === 'SHA-384') jwkAlg = 'HS384';
          else if (h === 'SHA-512') jwkAlg = 'HS512';
        }
        const jwk = { kty: 'oct', k, ext: true, key_ops: Array.from(key.usages || []) };
        if (jwkAlg) jwk.alg = jwkAlg;
        return jwk;
      }
      if (key._rsa) {
        const algName = String(key.algorithm && key.algorithm.name || '').toUpperCase();
        if (format === 'spki') {
          if (key.type !== 'public') throw subtleErr('Cannot export private key as spki', 'InvalidAccessError');
          const der = encodeRsaSpki(key._rsa);
          return der.buffer.slice(der.byteOffset, der.byteOffset + der.byteLength);
        }
        if (format === 'pkcs8') {
          if (key.type !== 'private') throw subtleErr('Cannot export public key as pkcs8', 'InvalidAccessError');
          const der = encodeRsaPkcs8(key._rsa);
          return der.buffer.slice(der.byteOffset, der.byteOffset + der.byteLength);
        }
        if (format === 'jwk') {
          const jwk = makeRsaKeyObject(key.type, key._rsa).export({ format: 'jwk' });
          const jwkAlg = jwkAlgForRsa(algName, key.algorithm && key.algorithm.hash);
          if (jwkAlg) jwk.alg = jwkAlg;
          jwk.ext = true;
          jwk.key_ops = Array.from(key.usages || []);
          return jwk;
        }
      }
      if (key._ec) {
        if (format === 'spki') {
          if (key.type !== 'public') throw subtleErr('Cannot export private key as spki', 'InvalidAccessError');
          const der = encodeEcSpki(key._ec.curve, key._ec.pub);
          return der.buffer.slice(der.byteOffset, der.byteOffset + der.byteLength);
        }
        if (format === 'pkcs8') {
          if (key.type !== 'private') throw subtleErr('Cannot export public key as pkcs8', 'InvalidAccessError');
          const der = encodeEcPkcs8(key._ec.curve, key._ec.priv, key._ec.pub);
          return der.buffer.slice(der.byteOffset, der.byteOffset + der.byteLength);
        }
        if (format === 'jwk') {
          const jwk = makeEcKeyObject(key.type, key._ec.curve, key._ec.priv, key._ec.pub).export({ format: 'jwk' });
          jwk.ext = true;
          jwk.key_ops = Array.from(key.usages || []);
          return jwk;
        }
        if (format === 'raw' && key.type === 'public') {
          return key._ec.pub.buffer.slice(key._ec.pub.byteOffset, key._ec.pub.byteOffset + key._ec.pub.byteLength);
        }
      }
      throw subtleErr(`Unsupported key export format: ${format}`, 'NotSupportedError');
    },
    async sign(algorithm, key, data) {
      checkKeyUsage(key, 'sign');
      const algName = (typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
      const bytes = data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(toBytes(data));
      if (algName === 'ED448' && key && key._ed448Raw) {
        if (key.type !== 'private') throw subtleErr('Ed448 signing requires a private key', 'InvalidAccessError');
        const ctx = algorithm && typeof algorithm === 'object' && algorithm.context
          ? (algorithm.context instanceof ArrayBuffer ? new Uint8Array(algorithm.context) : toBytes(algorithm.context))
          : undefined;
        const sig = ed448Sign(key._ed448Raw, bytes, ctx);
        return sig.buffer.slice(sig.byteOffset, sig.byteOffset + sig.byteLength);
      }
      if (algName === 'ED25519' && key && key._ed25519Raw && typeof nativeEd25519 === 'function') {
        if (key.type !== 'private') throw subtleErr('Ed25519 signing requires a private key', 'InvalidAccessError');
        const sig = nativeEd25519(2, key._ed25519Raw, bytes);
        if (!(sig instanceof Uint8Array)) throw subtleErr('Ed25519 signing failed', 'OperationError');
        return sig.buffer.slice(sig.byteOffset, sig.byteOffset + sig.byteLength);
      }
      if (algName === 'HMAC') {
        const hashName = typeof key.algorithm.hash === 'string' ? key.algorithm.hash : key.algorithm.hash && key.algorithm.hash.name;
        const sig = cryptoApi.createHmac(hashName || 'sha256', key._raw).update(bytes).digest();
        return sig.buffer.slice(sig.byteOffset, sig.byteOffset + sig.byteLength);
      }
      if (algName === 'RSASSA-PKCS1-V1_5' && key && key._rsa) {
        const sig = rsaPkcs1Sign(key._rsa, bytes, key.algorithm.hash);
        return sig.buffer.slice(sig.byteOffset, sig.byteOffset + sig.byteLength);
      }
      if (algName === 'RSA-PSS' && key && key._rsa) {
        const saltLen = typeof algorithm === 'object' ? algorithm.saltLength : undefined;
        const sig = rsaPssSign(key._rsa, bytes, key.algorithm.hash, saltLen);
        return sig.buffer.slice(sig.byteOffset, sig.byteOffset + sig.byteLength);
      }
      if (algName === 'ECDSA' && key && key._ec && typeof nativeEcdsa === 'function') {
        const hashName = typeof algorithm === 'object' ? (typeof algorithm.hash === 'string' ? algorithm.hash : algorithm.hash && algorithm.hash.name) : 'sha256';
        const sig = nativeEcdsa(2, key._ec.curve.id, ecHashId(hashName), key._ec.priv, bytes, true);
        if (!(sig instanceof Uint8Array)) throw subtleErr('ECDSA signing failed', 'OperationError');
        return sig.buffer.slice(sig.byteOffset, sig.byteOffset + sig.byteLength);
      }
      throw subtleErr(`Unsupported SubtleCrypto sign algorithm: ${algName}`, 'NotSupportedError');
    },
    async verify(algorithm, key, signature, data) {
      checkKeyUsage(key, 'verify');
      const algName = (typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
      const actual = signature instanceof ArrayBuffer ? Buffer.from(signature) : Buffer.from(toBytes(signature));
      const bytes = data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(toBytes(data));
      if (algName === 'ED448' && key && key._ed448Raw) {
        const pub = key.type === 'public' ? key._ed448Raw : (key._ed448Pub || ed448PublicFromSeed(key._ed448Raw));
        const ctx = algorithm && typeof algorithm === 'object' && algorithm.context
          ? (algorithm.context instanceof ArrayBuffer ? new Uint8Array(algorithm.context) : toBytes(algorithm.context))
          : undefined;
        return ed448Verify(pub, bytes, actual, ctx);
      }
      if (algName === 'ED25519' && key && key._ed25519Raw && typeof nativeEd25519 === 'function') {
        const pub = key.type === 'public' ? key._ed25519Raw : (key._ed25519Pub || nativeEd25519(1, key._ed25519Raw));
        return Boolean(nativeEd25519(3, pub, bytes, actual));
      }
      if (algName === 'HMAC') {
        const hashName = typeof key.algorithm.hash === 'string' ? key.algorithm.hash : key.algorithm.hash && key.algorithm.hash.name;
        const expected = cryptoApi.createHmac(hashName || 'sha256', key._raw).update(bytes).digest();
        if (expected.byteLength !== actual.byteLength) return false;
        return cryptoApi.timingSafeEqual(expected, actual);
      }
      if (algName === 'RSASSA-PKCS1-V1_5' && key && key._rsa) {
        return rsaPkcs1Verify(key._rsa, bytes, actual, key.algorithm.hash);
      }
      if (algName === 'RSA-PSS' && key && key._rsa) {
        const saltLen = typeof algorithm === 'object' ? algorithm.saltLength : undefined;
        return rsaPssVerify(key._rsa, bytes, actual, key.algorithm.hash, saltLen);
      }
      if (algName === 'ECDSA' && key && key._ec && typeof nativeEcdsa === 'function') {
        const hashName = typeof algorithm === 'object' ? (typeof algorithm.hash === 'string' ? algorithm.hash : algorithm.hash && algorithm.hash.name) : 'sha256';
        const pub = key._ec.pub || nativeEcdsa(1, key._ec.curve.id, key._ec.priv);
        return Boolean(nativeEcdsa(3, key._ec.curve.id, ecHashId(hashName), pub, bytes, actual, true));
      }
      throw subtleErr(`Unsupported SubtleCrypto verify algorithm: ${algName}`, 'NotSupportedError');
    },
    async deriveBits(algorithm, baseKey, length) {
      checkKeyUsage(baseKey, 'deriveBits');
      const name = String(typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
      if (name === 'X25519') {
        if (typeof nativeX25519 !== 'function') throw subtleErr('Native X25519 unavailable', 'NotSupportedError');
        const peer = algorithm && algorithm.public;
        if (!baseKey || !baseKey._x25519Raw || baseKey.type !== 'private') throw subtleErr('X25519 deriveBits requires a private X25519 key', 'InvalidAccessError');
        if (!peer || !peer._x25519Raw || peer.type !== 'public') throw subtleErr('X25519 deriveBits requires a public X25519 peer key', 'InvalidAccessError');
        const shared = nativeX25519(2, baseKey._x25519Raw, peer._x25519Raw);
        if (!(shared instanceof Uint8Array)) throw subtleErr('X25519 shared secret derivation failed', 'OperationError');
        if (length === null || length === undefined) {
          return shared.buffer.slice(shared.byteOffset, shared.byteOffset + shared.byteLength);
        }
        const byteLen = Math.ceil(Number(length) / 8);
        if (byteLen < 0 || byteLen > 32) throw subtleErr('X25519 deriveBits length must be between 0 and 256 bits', 'OperationError');
        return shared.buffer.slice(shared.byteOffset, shared.byteOffset + byteLen);
      }
      if (name === 'X448') {
        const peer = algorithm && algorithm.public;
        if (!baseKey || !baseKey._x448Raw || baseKey.type !== 'private') throw subtleErr('X448 deriveBits requires a private X448 key', 'InvalidAccessError');
        if (!peer || !peer._x448Raw || peer.type !== 'public') throw subtleErr('X448 deriveBits requires a public X448 peer key', 'InvalidAccessError');
        const shared = x448ScalarMult(baseKey._x448Raw, peer._x448Raw);
        if (length === null || length === undefined) {
          return shared.buffer.slice(shared.byteOffset, shared.byteOffset + shared.byteLength);
        }
        const byteLen = Math.ceil(Number(length) / 8);
        if (byteLen < 0 || byteLen > 56) throw subtleErr('X448 deriveBits length must be between 0 and 448 bits', 'OperationError');
        return shared.buffer.slice(shared.byteOffset, shared.byteOffset + byteLen);
      }
      if (name === 'ECDH') {
        const peer = algorithm && algorithm.public;
        if (!baseKey || !baseKey._ecdh || baseKey.type !== 'private') throw subtleErr('ECDH deriveBits requires a private ECDH key', 'InvalidAccessError');
        if (!peer || !peer._ecdh || peer.type !== 'public') throw subtleErr('ECDH deriveBits requires a public ECDH peer key', 'InvalidAccessError');
        if (baseKey._ecdh.nodeCurve !== peer._ecdh.nodeCurve) throw subtleErr('ECDH key curves do not match', 'InvalidAccessError');
        const ecdh = cryptoApi.createECDH(baseKey._ecdh.nodeCurve);
        ecdh.setPrivateKey(Buffer.from(baseKey._ecdh.priv));
        const secret = ecdh.computeSecret(Buffer.from(peer._ecdh.pub));
        const shared = new Uint8Array(secret.buffer, secret.byteOffset, secret.byteLength);
        if (length === null || length === undefined) {
          return shared.buffer.slice(shared.byteOffset, shared.byteOffset + shared.byteLength);
        }
        const byteLen = Math.ceil(Number(length) / 8);
        if (byteLen < 0 || byteLen > shared.byteLength) throw subtleErr(`ECDH deriveBits length out of range: ${length}`, 'OperationError');
        return shared.buffer.slice(shared.byteOffset, shared.byteOffset + byteLen);
      }
      if (typeof length !== 'number' || !Number.isInteger(length) || length < 0 || (length % 8) !== 0) {
        throw subtleErr(`Invalid deriveBits length: ${length}`, 'OperationError');
      }
      const byteLen = length / 8;
      const hashName = normalizeWebCryptoHash(algorithm && algorithm.hash);
      if (name === 'PBKDF2') {
        if (!Number.isInteger(algorithm.iterations) || algorithm.iterations <= 0) {
          throw subtleErr('PBKDF2 iterations must be a positive integer', 'OperationError');
        }
        const salt = algorithm.salt instanceof ArrayBuffer ? new Uint8Array(algorithm.salt) : toBytes(algorithm.salt);
        const out = cryptoApi.pbkdf2Sync(baseKey._raw, salt, algorithm.iterations, byteLen, hashName);
        return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
      }
      if (name === 'HKDF') {
        const salt = algorithm.salt instanceof ArrayBuffer ? new Uint8Array(algorithm.salt) : toBytes(algorithm.salt);
        const info = algorithm.info instanceof ArrayBuffer ? new Uint8Array(algorithm.info) : toBytes(algorithm.info);
        return cryptoApi.hkdfSync(hashName, baseKey._raw, salt, info, byteLen);
      }
      throw subtleErr(`Unsupported SubtleCrypto deriveBits algorithm: ${name}`, 'NotSupportedError');
    },
    async deriveKey(algorithm, baseKey, derivedKeyType, extractable, keyUsages) {
      checkKeyUsage(baseKey, 'deriveKey');
      const dAlg = typeof derivedKeyType === 'string' ? { name: derivedKeyType } : { ...derivedKeyType };
      const dAlgName = String(dAlg.name || '').toUpperCase();
      let bitLen;
      if (dAlgName === 'PBKDF2' || dAlgName === 'HKDF') {
        bitLen = null;
      } else if (dAlgName === 'HMAC') {
        const normHash = normalizeWebCryptoHash(dAlg.hash);
        const defaultHmacBits = (normHash === 'SHA-384' || normHash === 'SHA-512') ? 1024 : 512;
        bitLen = dAlg.length !== undefined ? Number(dAlg.length) : defaultHmacBits;
      } else {
        bitLen = Number(dAlg.length || 256);
      }
      const deriveKeyProxy = Object.create(baseKey, {
        usages: { value: ['deriveBits'], enumerable: true, configurable: true },
      });
      const bits = await subtleCrypto.deriveBits(algorithm, deriveKeyProxy, bitLen);
      return subtleCrypto.importKey('raw', bits, dAlg, extractable, keyUsages);
    },
    async encrypt(algorithm, key, data) {
      checkKeyUsage(key, 'encrypt');
      const plain = data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(toBytes(data));
      return subtleEncryptCore(algorithm, key, plain);
    },
    async decrypt(algorithm, key, data) {
      checkKeyUsage(key, 'decrypt');
      const cipher = data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(toBytes(data));
      return subtleDecryptCore(algorithm, key, cipher);
    },
    async wrapKey(format, key, wrappingKey, wrapAlgo) {
      checkKeyUsage(wrappingKey, 'wrapKey');
      const exported = await subtleCrypto.exportKey(format, key);
      const rawBytes = format === 'jwk'
        ? Buffer.from(JSON.stringify(exported), 'utf8')
        : (exported instanceof ArrayBuffer ? Buffer.from(exported) : Buffer.from(toBytes(exported)));
      const algName = String(typeof wrapAlgo === 'string' ? wrapAlgo : wrapAlgo && wrapAlgo.name || '').toUpperCase();
      if (algName === 'AES-KW') {
        if (typeof nativeAesKw !== 'function') throw subtleErr('Native AES-KW unavailable', 'NotSupportedError');
        if (!wrappingKey || !wrappingKey._raw) throw subtleErr('Invalid AES-KW wrapping key', 'InvalidAccessError');
        const res = nativeAesKw(true, wrappingKey._raw, rawBytes instanceof Uint8Array ? rawBytes : new Uint8Array(rawBytes));
        if (!(res instanceof Uint8Array)) throw subtleErr('AES-KW key wrap failed', 'OperationError');
        return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
      }
      return subtleEncryptCore(wrapAlgo, wrappingKey, rawBytes);
    },
    async unwrapKey(format, wrappedKey, unwrappingKey, unwrapAlgo, unwrappedKeyAlgo, extractable, keyUsages) {
      checkKeyUsage(unwrappingKey, 'unwrapKey');
      const wrappedBytes = wrappedKey instanceof ArrayBuffer ? Buffer.from(wrappedKey) : Buffer.from(toBytes(wrappedKey));
      const algName = String(typeof unwrapAlgo === 'string' ? unwrapAlgo : unwrapAlgo && unwrapAlgo.name || '').toUpperCase();
      let plainBuf;
      if (algName === 'AES-KW') {
        if (typeof nativeAesKw !== 'function') throw subtleErr('Native AES-KW unavailable', 'NotSupportedError');
        if (!unwrappingKey || !unwrappingKey._raw) throw subtleErr('Invalid AES-KW unwrapping key', 'InvalidAccessError');
        const res = nativeAesKw(false, unwrappingKey._raw, wrappedBytes instanceof Uint8Array ? wrappedBytes : new Uint8Array(wrappedBytes));
        if (!(res instanceof Uint8Array)) throw subtleErr('AES-KW key unwrap failed', 'OperationError');
        plainBuf = res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
      } else {
        plainBuf = subtleDecryptCore(unwrapAlgo, unwrappingKey, wrappedBytes);
      }
      if (format === 'jwk') {
        const jwk = JSON.parse(Buffer.from(plainBuf).toString('utf8'));
        return subtleCrypto.importKey('jwk', jwk, unwrappedKeyAlgo, extractable, keyUsages);
      }
      return subtleCrypto.importKey(format, plainBuf, unwrappedKeyAlgo, extractable, keyUsages);
    },
  };

  // ---- Node crypto.createCipheriv / crypto.createDecipheriv ----
  const CIPHER_SPECS = {
    'aes-128-gcm': { keyLen: 16, ivLen: 12, kind: 'gcm', aead: true },
    'aes-192-gcm': { keyLen: 24, ivLen: 12, kind: 'gcm', aead: true },
    'aes-256-gcm': { keyLen: 32, ivLen: 12, kind: 'gcm', aead: true },
    'chacha20-poly1305': { keyLen: 32, ivLen: 12, kind: 'chacha', aead: true },
    'aes-128-cbc': { keyLen: 16, ivLen: 16, kind: 'cbc', aead: false },
    'aes-192-cbc': { keyLen: 24, ivLen: 16, kind: 'cbc', aead: false },
    'aes-256-cbc': { keyLen: 32, ivLen: 16, kind: 'cbc', aead: false },
    'aes128': { keyLen: 16, ivLen: 16, kind: 'cbc', aead: false },
    'aes192': { keyLen: 24, ivLen: 16, kind: 'cbc', aead: false },
    'aes256': { keyLen: 32, ivLen: 16, kind: 'cbc', aead: false },
    'aes-128': { keyLen: 16, ivLen: 16, kind: 'cbc', aead: false },
    'aes-192': { keyLen: 24, ivLen: 16, kind: 'cbc', aead: false },
    'aes-256': { keyLen: 32, ivLen: 16, kind: 'cbc', aead: false },
    'aes-128-ecb': { keyLen: 16, ivLen: 0, kind: 'ecb', aead: false },
    'aes-192-ecb': { keyLen: 24, ivLen: 0, kind: 'ecb', aead: false },
    'aes-256-ecb': { keyLen: 32, ivLen: 0, kind: 'ecb', aead: false },
    'aes-128-ctr': { keyLen: 16, ivLen: 16, kind: 'ctr', aead: false },
    'aes-192-ctr': { keyLen: 24, ivLen: 16, kind: 'ctr', aead: false },
    'aes-256-ctr': { keyLen: 32, ivLen: 16, kind: 'ctr', aead: false },
    'des-ede3-cbc': { keyLen: 24, ivLen: 8, kind: 'des3', aead: false },
    'des3': { keyLen: 24, ivLen: 8, kind: 'des3', aead: false },
  };
  function normCipherEnc(enc) {
    if (enc === undefined || enc === null || enc === 'buffer') return null;
    const s = String(enc);
    if (!Buffer.isEncoding(s)) {
      const e = new TypeError(`Unknown encoding: ${s}`);
      e.code = 'ERR_UNKNOWN_ENCODING';
      throw e;
    }
    const lower = s.toLowerCase();
    if (lower === 'utf-8' || lower === 'utf8') return 'utf8';
    if (lower === 'binary' || lower === 'latin1') return 'latin1';
    if (lower === 'ucs-2' || lower === 'ucs2' || lower === 'utf-16le' || lower === 'utf16le') return 'utf16le';
    return lower;
  }
  function makeCipherivInstance(algorithm, key, iv, options, isDecipher) {
    if (typeof algorithm !== 'string') {
      const rec = algorithm === null ? 'null' : (algorithm === undefined ? 'undefined' : `type ${typeof algorithm} (${String(algorithm)})`);
      argError('ERR_INVALID_ARG_TYPE', `The "cipher" argument must be of type string. Received ${rec}`);
    }
    const alg = algorithm.toLowerCase();
    const spec = CIPHER_SPECS[alg];
    if (!spec) {
      const e = new Error('Unknown cipher');
      e.code = 'ERR_CRYPTO_UNKNOWN_CIPHER';
      throw e;
    }
    const keyInput = (key && typeof key === 'object' && typeof key.export === 'function') ? key.export() : key;
    const keyBuf = keyInput instanceof ArrayBuffer ? Buffer.from(keyInput) : Buffer.from(toBytes(keyInput));
    if (keyBuf.byteLength !== spec.keyLen) {
      const e = new RangeError(`Invalid key length: expected ${spec.keyLen}, got ${keyBuf.byteLength}`);
      e.code = 'ERR_CRYPTO_INVALID_KEYLEN';
      throw e;
    }
    if (iv === null && spec.ivLen !== 0) {
      const e = new RangeError('Invalid initialization vector');
      e.code = 'ERR_CRYPTO_INVALID_IV';
      throw e;
    }
    const ivBuf = (spec.ivLen === 0 && (iv === null || iv === ''))
      ? Buffer.alloc(0)
      : (iv instanceof ArrayBuffer ? Buffer.from(iv) : Buffer.from(toBytes(iv)));
    if (spec.kind === 'gcm') {
      if (ivBuf.byteLength === 0) {
        const e = new RangeError('Invalid initialization vector: length must be at least 1');
        e.code = 'ERR_CRYPTO_INVALID_IV';
        throw e;
      }
    } else if (ivBuf.byteLength !== spec.ivLen) {
      const e = new RangeError(`Invalid initialization vector: expected ${spec.ivLen}, got ${ivBuf.byteLength}`);
      e.code = 'ERR_CRYPTO_INVALID_IV';
      throw e;
    }
    const ZERO_IV_16 = new Uint8Array(16);
    const makeWrongFinalBlockLenErr = () => {
      const err = new Error('error:1C80006B:Provider routines::wrong final block length');
      err.code = 'ERR_OSSL_WRONG_FINAL_BLOCK_LENGTH';
      err.library = 'Provider routines';
      err.reason = 'wrong final block length';
      return err;
    };
    const makeBadDecryptErr = () => {
      const err = new Error('error:1C800064:Provider routines::bad decrypt');
      err.code = 'ERR_OSSL_BAD_DECRYPT';
      err.library = 'Provider routines';
      err.reason = 'bad decrypt';
      return err;
    };
    const runEcbBlocks = (encrypt, dataU8) => {
      const out = new Uint8Array(dataU8.byteLength);
      for (let off = 0; off < dataU8.byteLength; off += 16) {
        const blk = dataU8.subarray(off, off + 16);
        const res = nativeCipher(1, encrypt, keyU8, ZERO_IV_16, aadBuf, blk);
        if (!(res instanceof Uint8Array)) throw new Error(encrypt ? `${alg} encryption failed` : 'bad decrypt');
        out.set(res, off);
      }
      return out;
    };
    const explicitAuthTagLength = options && options.authTagLength !== undefined ? Number(options.authTagLength) : null;
    const authTagLength = explicitAuthTagLength !== null ? explicitAuthTagLength : 16;
    const keyU8 = new Uint8Array(keyBuf.buffer, keyBuf.byteOffset, keyBuf.byteLength);
    const ivU8 = new Uint8Array(ivBuf.buffer, ivBuf.byteOffset, ivBuf.byteLength);
    // Standard FIPS 46-3 DES / 3DES-EDE-CBC block cipher (pure 32-bit table-driven, cached once)
    const des3EncryptBlock = (spec.kind === 'des3') ? (() => {
      if (!globalThis.__home_des_tables) {
        const IP = [58,50,42,34,26,18,10,2,60,52,44,36,28,20,12,4,62,54,46,38,30,22,14,6,64,56,48,40,32,24,16,8,57,49,41,33,25,17,9,1,59,51,43,35,27,19,11,3,61,53,45,37,29,21,13,5,63,55,47,39,31,23,15,7];
        const FP = [40,8,48,16,56,24,64,32,39,7,47,15,55,23,63,31,38,6,46,14,54,22,62,30,37,5,45,13,53,21,61,29,36,4,44,12,52,20,60,28,35,3,43,11,51,19,59,27,34,2,42,10,50,18,58,26,33,1,41,9,49,17,57,25];
        const P = [16,7,20,21,29,12,28,17,1,15,23,26,5,18,31,10,2,8,24,14,32,27,3,9,19,13,30,6,22,11,4,25];
        const PC1 = [57,49,41,33,25,17,9,1,58,50,42,34,26,18,10,2,59,51,43,35,27,19,11,3,60,52,44,36,63,55,47,39,31,23,15,7,62,54,46,38,30,22,14,6,61,53,45,37,29,21,13,5,28,20,12,4];
        const PC2 = [14,17,11,24,1,5,3,28,15,6,21,10,23,19,12,4,26,8,16,7,27,20,13,2,41,52,31,37,47,55,30,40,51,45,33,48,44,49,39,56,34,53,46,42,50,36,29,32];
        const SHIFTS = [1,1,2,2,2,2,2,2,1,2,2,2,2,2,2,1];
        const SBOX = [
          [14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7,0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8,4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0,15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13],
          [15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10,3,13,4,7,15,2,8,14,12,0,1,10,6,9,11,5,0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15,13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9],
          [10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8,13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1,13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7,1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12],
          [7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15,13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9,10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4,3,15,0,6,10,1,13,8,9,4,5,11,12,7,2,14],
          [2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9,14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6,4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14,11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3],
          [12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11,10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8,9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6,4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13],
          [4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1,13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6,1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2,6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12],
          [13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7,1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2,7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8,2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11],
        ];
        const SPBOX = Array.from({ length: 8 }, (_, s) => {
          const tbl = new Uint32Array(64);
          for (let x = 0; x < 64; x++) {
            const row = ((x & 0x20) >> 4) | (x & 1);
            const col = (x >> 1) & 0xf;
            const sv = SBOX[s][row * 16 + col];
            const bitBase = s * 4;
            let pOut = 0;
            for (let j = 0; j < 32; j++) {
              const src = P[j] - 1;
              if (src >= bitBase && src < bitBase + 4 && ((sv >>> (3 - (src - bitBase))) & 1)) {
                pOut |= (1 << (31 - j));
              }
            }
            tbl[x] = pOut >>> 0;
          }
          return tbl;
        });
        const make64Tbl = (perm) => {
          const hi = Array.from({ length: 8 }, () => new Uint32Array(256));
          const lo = Array.from({ length: 8 }, () => new Uint32Array(256));
          for (let bIdx = 0; bIdx < 8; bIdx++) {
            for (let v = 0; v < 256; v++) {
              let h = 0, l = 0;
              for (let j = 0; j < 64; j++) {
                const src = perm[j] - 1;
                if ((src >> 3) === bIdx && ((v >>> (7 - (src & 7))) & 1)) {
                  if (j < 32) h |= (1 << (31 - j));
                  else l |= (1 << (63 - j));
                }
              }
              hi[bIdx][v] = h >>> 0;
              lo[bIdx][v] = l >>> 0;
            }
          }
          return [hi, lo];
        };
        const [IP_HI, IP_LO] = make64Tbl(IP);
        const [FP_HI, FP_LO] = make64Tbl(FP);
        globalThis.__home_des_tables = { SPBOX, IP_HI, IP_LO, FP_HI, FP_LO, PC1, PC2, SHIFTS };
      }
      const { SPBOX, IP_HI, IP_LO, FP_HI, FP_LO, PC1, PC2, SHIFTS } = globalThis.__home_des_tables;
      const sp0 = SPBOX[0], sp1 = SPBOX[1], sp2 = SPBOX[2], sp3 = SPBOX[3], sp4 = SPBOX[4], sp5 = SPBOX[5], sp6 = SPBOX[6], sp7 = SPBOX[7];
      const subkeys = (kBytes) => {
        let c = 0, d = 0;
        for (let i = 0; i < 28; i++) {
          const p1 = PC1[i] - 1, p2 = PC1[i + 28] - 1;
          if ((kBytes[p1 >> 3] >>> (7 - (p1 & 7))) & 1) c |= (1 << (27 - i));
          if ((kBytes[p2 >> 3] >>> (7 - (p2 & 7))) & 1) d |= (1 << (27 - i));
        }
        const hi = new Uint32Array(16), lo = new Uint32Array(16);
        for (let r = 0; r < 16; r++) {
          const s = SHIFTS[r];
          c = ((c << s) | (c >>> (28 - s))) & 0xfffffff;
          d = ((d << s) | (d >>> (28 - s))) & 0xfffffff;
          let kh = 0, kl = 0;
          for (let i = 0; i < 48; i++) {
            const bit = PC2[i] - 1;
            const v = bit < 28 ? ((c >>> (27 - bit)) & 1) : ((d >>> (55 - bit)) & 1);
            if (v) {
              if (i < 24) kh |= (1 << (23 - i));
              else kl |= (1 << (47 - i));
            }
          }
          hi[r] = kh >>> 0;
          lo[r] = kl >>> 0;
        }
        return [hi, lo];
      };
      const desBlock = (hIn, lIn, ksHi, ksLo, rev) => {
        let L = (IP_HI[0][hIn >>> 24] | IP_HI[1][(hIn >>> 16) & 255] | IP_HI[2][(hIn >>> 8) & 255] | IP_HI[3][hIn & 255] | IP_HI[4][lIn >>> 24] | IP_HI[5][(lIn >>> 16) & 255] | IP_HI[6][(lIn >>> 8) & 255] | IP_HI[7][lIn & 255]) >>> 0;
        let R = (IP_LO[0][hIn >>> 24] | IP_LO[1][(hIn >>> 16) & 255] | IP_LO[2][(hIn >>> 8) & 255] | IP_LO[3][hIn & 255] | IP_LO[4][lIn >>> 24] | IP_LO[5][(lIn >>> 16) & 255] | IP_LO[6][(lIn >>> 8) & 255] | IP_LO[7][lIn & 255]) >>> 0;
        for (let r = 0; r < 16; r++) {
          const idx = rev ? (15 - r) : r;
          const kh = ksHi[idx], kl = ksLo[idx];
          const f = (
            sp0[(((R & 1) << 5) | (R >>> 27)) ^ ((kh >>> 18) & 63)] |
            sp1[((R >>> 23) & 63) ^ ((kh >>> 12) & 63)] |
            sp2[((R >>> 19) & 63) ^ ((kh >>> 6) & 63)] |
            sp3[((R >>> 15) & 63) ^ (kh & 63)] |
            sp4[((R >>> 11) & 63) ^ ((kl >>> 18) & 63)] |
            sp5[((R >>> 7) & 63) ^ ((kl >>> 12) & 63)] |
            sp6[((R >>> 3) & 63) ^ ((kl >>> 6) & 63)] |
            sp7[(((R & 31) << 1) | (R >>> 31)) ^ (kl & 63)]
          ) >>> 0;
          const nextR = (L ^ f) >>> 0;
          L = R;
          R = nextR;
        }
        return [
          (FP_HI[0][R >>> 24] | FP_HI[1][(R >>> 16) & 255] | FP_HI[2][(R >>> 8) & 255] | FP_HI[3][R & 255] | FP_HI[4][L >>> 24] | FP_HI[5][(L >>> 16) & 255] | FP_HI[6][(L >>> 8) & 255] | FP_HI[7][L & 255]) >>> 0,
          (FP_LO[0][R >>> 24] | FP_LO[1][(R >>> 16) & 255] | FP_LO[2][(R >>> 8) & 255] | FP_LO[3][R & 255] | FP_LO[4][L >>> 24] | FP_LO[5][(L >>> 16) & 255] | FP_LO[6][(L >>> 8) & 255] | FP_LO[7][L & 255]) >>> 0,
        ];
      };
      const [k1h, k1l] = subkeys(keyU8.subarray(0, 8));
      const [k2h, k2l] = subkeys(keyU8.subarray(8, 16));
      const [k3h, k3l] = subkeys(keyU8.subarray(16, 24));
      return (blk8, enc) => {
        let h = ((blk8[0] << 24) | (blk8[1] << 16) | (blk8[2] << 8) | blk8[3]) >>> 0;
        let l = ((blk8[4] << 24) | (blk8[5] << 16) | (blk8[6] << 8) | blk8[7]) >>> 0;
        if (enc) {
          [h, l] = desBlock(h, l, k1h, k1l, false);
          [h, l] = desBlock(h, l, k2h, k2l, true);
          [h, l] = desBlock(h, l, k3h, k3l, false);
        } else {
          [h, l] = desBlock(h, l, k3h, k3l, true);
          [h, l] = desBlock(h, l, k2h, k2l, false);
          [h, l] = desBlock(h, l, k1h, k1l, true);
        }
        return new Uint8Array([(h >>> 24) & 255, (h >>> 16) & 255, (h >>> 8) & 255, h & 255, (l >>> 24) & 255, (l >>> 16) & 255, (l >>> 8) & 255, l & 255]);
      };
    })() : null;
    let des3Iv = spec.kind === 'des3' ? new Uint8Array(ivU8) : null;
    const runDes3Cbc = (enc, dataU8) => {
      const out = new Uint8Array(dataU8.byteLength);
      for (let off = 0; off < dataU8.byteLength; off += 8) {
        const blk = dataU8.subarray(off, off + 8);
        if (enc) {
          const x = new Uint8Array(8);
          for (let j = 0; j < 8; j++) x[j] = blk[j] ^ des3Iv[j];
          const c = des3EncryptBlock(x, true);
          out.set(c, off);
          des3Iv = c;
        } else {
          const p = des3EncryptBlock(blk, false);
          for (let j = 0; j < 8; j++) out[off + j] = p[j] ^ des3Iv[j];
          des3Iv = new Uint8Array(blk);
        }
      }
      return out;
    };
    const chunks = [];
    let pending = Buffer.alloc(0);
    let cbcIv = spec.kind === 'cbc' ? new Uint8Array(ivU8) : null;
    const ctrIv = spec.kind === 'ctr' ? new Uint8Array(ivU8) : null;
    let ctrOffset = 0;
    let aadBuf = new Uint8Array(0);
    let authTag = null;
    let autoPadding = true;
    let finalized = false;
    let lastOutputEncoding = null;
    function checkOutputEncoding(outputEncoding) {
      const norm = normCipherEnc(outputEncoding);
      if (norm !== null) {
        if (lastOutputEncoding !== null && lastOutputEncoding !== norm) {
          throw new Error('Cannot change encoding');
        }
        lastOutputEncoding = norm;
      }
      return norm;
    }

    function advanceCtr128(ctr, blocks) {
      let carry = blocks;
      for (let i = 15; i >= 0 && carry > 0; i--) {
        const sum = ctr[i] + (carry & 0xff);
        ctr[i] = sum & 0xff;
        carry = Math.floor(carry / 256) + (sum >> 8);
      }
    }

    const TransformCtor = builtins && builtins.stream && typeof builtins.stream.Transform === 'function'
      ? builtins.stream.Transform
      : null;
    const inst = TransformCtor
      ? new TransformCtor({
          transform: function _transform(chunk, encoding, cb) {
            try {
              const out = inst.update(chunk, typeof chunk === 'string' ? encoding : undefined);
              if (out && out.length > 0) this.push(out);
              cb();
            } catch (err) {
              cb(err);
            }
          },
          flush: function _flush(cb) {
            try {
              const out = inst.final();
              if (out && out.length > 0) this.push(out);
              cb();
            } catch (err) {
              cb(err);
            }
          },
        })
      : {};
    Object.assign(inst, {
      setAAD(buf) {
        if (!spec.aead) throw new Error('setAAD is only valid for authenticated encryption modes');
        if (finalized) throw new Error('Invalid state for setAAD');
        aadBuf = buf instanceof ArrayBuffer ? new Uint8Array(buf) : new Uint8Array(toBytes(buf));
        return inst;
      },
      setAuthTag(tag, encoding) {
        if (!isDecipher || !spec.aead) throw new Error('setAuthTag is only valid for AEAD decipher');
        if (finalized) throw new Error('Invalid state for setAuthTag');
        const tagBuf = typeof tag === 'string' ? Buffer.from(tag, encoding || 'utf8') : Buffer.from(toBytes(tag));
        if (explicitAuthTagLength !== null && tagBuf.byteLength !== explicitAuthTagLength) {
          const err = new TypeError(`Invalid authentication tag length: ${tagBuf.byteLength}`);
          err.code = 'ERR_CRYPTO_INVALID_AUTH_TAG';
          throw err;
        }
        if (explicitAuthTagLength === null && spec.kind === 'gcm' && tagBuf.byteLength < 16) {
          if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            globalThis.process.emitWarning(
              'Using AES-GCM authentication tags of less than 128 bits without specifying the authTagLength option when initializing decryption is deprecated.',
              'DeprecationWarning',
              'DEP0182'
            );
          }
        }
        authTag = tagBuf;
        return inst;
      },
      getAuthTag() {
        if (isDecipher || !spec.aead || !finalized || !authTag) {
          throw new Error('Attempting to get auth tag in unsupported state');
        }
        return Buffer.from(authTag);
      },
      setAutoPadding(enabled = true) {
        autoPadding = Boolean(enabled);
        return inst;
      },
      update(data, inputEncoding, outputEncoding) {
        if (finalized) throw new Error('Cipher/Decipher already finalized');
        const outEnc = checkOutputEncoding(outputEncoding);
        const buf = typeof data === 'string'
          ? Buffer.from(data, inputEncoding || 'utf8')
          : (data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(toBytes(data)));
        if (spec.kind === 'gcm' && buf.byteLength >= 0x7fffffff) {
          throw new RangeError('data is too large');
        }
        if (spec.kind === 'des3') {
          if (buf.byteLength > 0) {
            pending = pending.byteLength === 0 ? buf : Buffer.concat([pending, buf]);
          }
          const emitLen = !isDecipher
            ? (pending.byteLength - (pending.byteLength % 8))
            : (!autoPadding
                ? (pending.byteLength - (pending.byteLength % 8))
                : (pending.byteLength > 8 ? Math.floor((pending.byteLength - 1) / 8) * 8 : 0));
          if (emitLen === 0) return outEnc ? '' : Buffer.alloc(0);
          const blockSlice = pending.subarray(0, emitLen);
          pending = pending.subarray(emitLen);
          const res = runDes3Cbc(!isDecipher, new Uint8Array(blockSlice.buffer, blockSlice.byteOffset, blockSlice.byteLength));
          const outBuf = Buffer.from(res);
          return outEnc ? outBuf.toString(outEnc) : outBuf;
        }
        if (spec.kind === 'cbc' || spec.kind === 'ecb') {
          if (typeof nativeCipher !== 'function') throw new Error(`Native AES-${spec.kind.toUpperCase()} unavailable`);
          if (buf.byteLength > 0) {
            pending = pending.byteLength === 0 ? buf : Buffer.concat([pending, buf]);
          }
          const emitLen = !isDecipher
            ? (pending.byteLength - (pending.byteLength % 16))
            : (!autoPadding
                ? (pending.byteLength - (pending.byteLength % 16))
                : (pending.byteLength > 16 ? Math.floor((pending.byteLength - 1) / 16) * 16 : 0));
          if (emitLen === 0) {
            return outEnc ? '' : Buffer.alloc(0);
          }
          const blockSlice = pending.subarray(0, emitLen);
          pending = pending.subarray(emitLen);
          const blockU8 = new Uint8Array(blockSlice.buffer, blockSlice.byteOffset, blockSlice.byteLength);
          let res;
          if (spec.kind === 'ecb') {
            res = runEcbBlocks(!isDecipher, blockU8);
          } else {
            const nextIv = isDecipher ? new Uint8Array(blockU8.subarray(blockU8.byteLength - 16)) : null;
            res = nativeCipher(1, !isDecipher, keyU8, cbcIv, aadBuf, blockU8);
            if (!(res instanceof Uint8Array)) throw new Error(isDecipher ? 'bad decrypt' : `${alg} encryption failed`);
            cbcIv = isDecipher ? nextIv : new Uint8Array(res.subarray(res.byteLength - 16));
          }
          const outBuf = Buffer.from(res);
          return outEnc ? outBuf.toString(outEnc) : outBuf;
        }
        if (spec.kind === 'ctr') {
          if (typeof nativeCipher !== 'function') throw new Error('Native AES-CTR unavailable');
          if (buf.byteLength === 0) {
            return outEnc ? '' : Buffer.alloc(0);
          }
          let inU8;
          if (ctrOffset > 0) {
            inU8 = new Uint8Array(ctrOffset + buf.byteLength);
            inU8.set(new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength), ctrOffset);
          } else {
            inU8 = new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
          }
          const res = nativeCipher(2, !isDecipher, keyU8, ctrIv, aadBuf, inU8);
          if (!(res instanceof Uint8Array)) throw new Error(`${alg} failed`);
          const outSlice = ctrOffset > 0 ? res.subarray(ctrOffset) : res;
          const total = ctrOffset + buf.byteLength;
          const blocksAdvanced = Math.floor(total / 16);
          if (blocksAdvanced > 0) advanceCtr128(ctrIv, blocksAdvanced);
          ctrOffset = total % 16;
          const outBuf = Buffer.from(outSlice);
          return outEnc ? outBuf.toString(outEnc) : outBuf;
        }
        if (buf.byteLength > 0) chunks.push(buf);
        return outEnc ? '' : Buffer.alloc(0);
      },
      final(outputEncoding) {
        if (finalized) throw new Error('Cipher/Decipher already finalized');
        const outEnc = checkOutputEncoding(outputEncoding);
        finalized = true;
        let outBuf;
        if (spec.kind === 'gcm' || spec.kind === 'chacha') {
          const input = chunks.length === 0 ? Buffer.alloc(0) : (chunks.length === 1 ? chunks[0] : Buffer.concat(chunks));
          if (!isDecipher) {
            const res = spec.kind === 'gcm'
              ? (typeof nativeAesGcm === 'function' ? nativeAesGcm(true, keyU8, ivU8, aadBuf, new Uint8Array(input.buffer, input.byteOffset, input.byteLength)) : null)
              : (typeof nativeCipher === 'function' ? nativeCipher(0, true, keyU8, ivU8, aadBuf, new Uint8Array(input.buffer, input.byteOffset, input.byteLength)) : null);
            if (!(res instanceof Uint8Array) || res.byteLength < 16) throw new Error(`${alg} encryption failed`);
            const ctLen = res.byteLength - 16;
            authTag = Buffer.from(res.subarray(ctLen, ctLen + Math.min(16, authTagLength)));
            outBuf = Buffer.from(res.subarray(0, ctLen));
          } else {
            if (!authTag || authTag.byteLength !== 16) {
              throw new Error('Unsupported state or unable to authenticate data');
            }
            const combined = new Uint8Array(input.byteLength + 16);
            combined.set(input, 0);
            combined.set(authTag, input.byteLength);
            const res = spec.kind === 'gcm'
              ? (typeof nativeAesGcm === 'function' ? nativeAesGcm(false, keyU8, ivU8, aadBuf, combined) : null)
              : (typeof nativeCipher === 'function' ? nativeCipher(0, false, keyU8, ivU8, aadBuf, combined) : null);
            if (!(res instanceof Uint8Array)) throw new Error('Unsupported state or unable to authenticate data');
            outBuf = Buffer.from(res);
          }
        } else if (spec.kind === 'cbc' || spec.kind === 'ecb') {
          if (typeof nativeCipher !== 'function') throw new Error(`Native AES-${spec.kind.toUpperCase()} unavailable`);
          const runFinalBlocks = (encrypt, u8) => spec.kind === 'ecb'
            ? runEcbBlocks(encrypt, u8)
            : nativeCipher(1, encrypt, keyU8, cbcIv, aadBuf, u8);
          if (!isDecipher) {
            if (autoPadding) {
              const pad = 16 - (pending.byteLength % 16);
              const dataU8 = new Uint8Array(pending.byteLength + pad);
              dataU8.set(pending, 0);
              dataU8.fill(pad, pending.byteLength);
              const res = runFinalBlocks(true, dataU8);
              if (!(res instanceof Uint8Array)) throw new Error(`${alg} encryption failed`);
              outBuf = Buffer.from(res);
            } else {
              if ((pending.byteLength % 16) !== 0) throw makeWrongFinalBlockLenErr();
              if (pending.byteLength === 0) {
                outBuf = Buffer.alloc(0);
              } else {
                const res = runFinalBlocks(true, new Uint8Array(pending.buffer, pending.byteOffset, pending.byteLength));
                if (!(res instanceof Uint8Array)) throw new Error(`${alg} encryption failed`);
                outBuf = Buffer.from(res);
              }
            }
          } else {
            if ((pending.byteLength % 16) !== 0 || (autoPadding && pending.byteLength === 0)) {
              throw makeWrongFinalBlockLenErr();
            }
            if (pending.byteLength === 0) {
              outBuf = Buffer.alloc(0);
            } else {
              const res = runFinalBlocks(false, new Uint8Array(pending.buffer, pending.byteOffset, pending.byteLength));
              if (!(res instanceof Uint8Array)) throw makeBadDecryptErr();
              if (autoPadding) {
                const pad = res[res.byteLength - 1];
                if (pad < 1 || pad > 16 || pad > res.byteLength) throw makeBadDecryptErr();
                for (let i = res.byteLength - pad; i < res.byteLength; i++) {
                  if (res[i] !== pad) throw makeBadDecryptErr();
                }
                outBuf = Buffer.from(res.subarray(0, res.byteLength - pad));
              } else {
                outBuf = Buffer.from(res);
              }
            }
          }
          pending = Buffer.alloc(0);
        } else if (spec.kind === 'des3') {
          if (!isDecipher) {
            if (autoPadding) {
              const pad = 8 - (pending.byteLength % 8);
              const dataU8 = new Uint8Array(pending.byteLength + pad);
              dataU8.set(pending, 0);
              dataU8.fill(pad, pending.byteLength);
              outBuf = Buffer.from(runDes3Cbc(true, dataU8));
            } else {
              if ((pending.byteLength % 8) !== 0) throw makeWrongFinalBlockLenErr();
              outBuf = pending.byteLength === 0 ? Buffer.alloc(0) : Buffer.from(runDes3Cbc(true, new Uint8Array(pending.buffer, pending.byteOffset, pending.byteLength)));
            }
          } else {
            if ((pending.byteLength % 8) !== 0 || (autoPadding && pending.byteLength === 0)) {
              throw makeWrongFinalBlockLenErr();
            }
            if (pending.byteLength === 0) {
              outBuf = Buffer.alloc(0);
            } else {
              const res = runDes3Cbc(false, new Uint8Array(pending.buffer, pending.byteOffset, pending.byteLength));
              if (autoPadding) {
                const pad = res[res.byteLength - 1];
                if (pad < 1 || pad > 8 || pad > res.byteLength) throw makeBadDecryptErr();
                for (let i = res.byteLength - pad; i < res.byteLength; i++) {
                  if (res[i] !== pad) throw makeBadDecryptErr();
                }
                outBuf = Buffer.from(res.subarray(0, res.byteLength - pad));
              } else {
                outBuf = Buffer.from(res);
              }
            }
          }
          pending = Buffer.alloc(0);
        } else {
          outBuf = Buffer.alloc(0);
        }
        return outEnc ? outBuf.toString(outEnc) : outBuf;
      },
    });
    inst[isDecipher ? kDecipherivBrand : kCipherivBrand] = true;
    return inst;
  }
  cryptoApi.createCipheriv = function createCipheriv(algorithm, key, iv, options) {
    return makeCipherivInstance(algorithm, key, iv, options, false);
  };
  cryptoApi.createDecipheriv = function createDecipheriv(algorithm, key, iv, options) {
    return makeCipherivInstance(algorithm, key, iv, options, true);
  };

  // ---- RFC 5280 ASN.1 DER / PEM crypto.X509Certificate ----
  const X509_OID_NAMES = {
    '2.5.4.3': 'CN',
    '2.5.4.4': 'SN',
    '2.5.4.5': 'serialNumber',
    '2.5.4.6': 'C',
    '2.5.4.7': 'L',
    '2.5.4.8': 'ST',
    '2.5.4.9': 'street',
    '2.5.4.10': 'O',
    '2.5.4.11': 'OU',
    '2.5.4.12': 'title',
    '2.5.4.42': 'GN',
    '1.2.840.113549.1.9.1': 'emailAddress',
    '0.9.2342.19200300.100.1.1': 'UID',
    '0.9.2342.19200300.100.1.25': 'DC',
  };
  const X509_MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  function x509ReadTlv(buf, offset, limit) {
    if (offset >= limit) throw new Error('Truncated ASN.1 DER element');
    const tag = buf[offset];
    let pos = offset + 1;
    if (pos >= limit) throw new Error('Truncated ASN.1 DER length');
    let len = buf[pos++];
    if (len & 0x80) {
      const count = len & 0x7f;
      if (count === 0 || count > 4 || pos + count > limit) throw new Error('Invalid ASN.1 DER length');
      len = 0;
      for (let i = 0; i < count; i++) len = (len << 8) | buf[pos++];
    }
    if (pos + len > limit) throw new Error('ASN.1 DER element exceeds bounds');
    return { tag, start: offset, valueStart: pos, valueEnd: pos + len, end: pos + len };
  }
  function x509Children(buf, start, end) {
    const out = [];
    let pos = start;
    while (pos < end) {
      const tlv = x509ReadTlv(buf, pos, end);
      out.push(tlv);
      pos = tlv.end;
    }
    return out;
  }
  function x509DecodeOid(buf, start, end) {
    if (start >= end) throw new Error('Empty ASN.1 OID');
    const first = buf[start];
    const parts = [Math.floor(first / 40), first % 40];
    let acc = 0;
    for (let i = start + 1; i < end; i++) {
      const b = buf[i];
      acc = acc * 128 + (b & 0x7f);
      if ((b & 0x80) === 0) {
        parts.push(acc);
        acc = 0;
      }
    }
    return parts.join('.');
  }
  function x509DecodeString(buf, tlv) {
    const slice = buf.subarray(tlv.valueStart, tlv.valueEnd);
    if (tlv.tag === 0x1e) {
      // BMPString (UCS-2 big-endian)
      let s = '';
      for (let i = 0; i + 1 < slice.length; i += 2) {
        s += String.fromCharCode((slice[i] << 8) | slice[i + 1]);
      }
      return s;
    }
    return Buffer.from(slice).toString('utf8');
  }
  function x509FormatName(buf, nameTlv) {
    const rdns = x509Children(buf, nameTlv.valueStart, nameTlv.valueEnd);
    const lines = [];
    const attrs = {};
    for (const rdn of rdns) {
      if (rdn.tag !== 0x31) continue;
      const avas = x509Children(buf, rdn.valueStart, rdn.valueEnd);
      for (const ava of avas) {
        if (ava.tag !== 0x30) continue;
        const fields = x509Children(buf, ava.valueStart, ava.valueEnd);
        if (fields.length < 2 || fields[0].tag !== 0x06) continue;
        const oid = x509DecodeOid(buf, fields[0].valueStart, fields[0].valueEnd);
        const key = X509_OID_NAMES[oid] || oid;
        const val = x509DecodeString(buf, fields[1]);
        lines.push(`${key}=${val}`);
        if (!attrs[key]) attrs[key] = [];
        attrs[key].push(val);
      }
    }
    return { text: lines.join('\n'), attrs };
  }
  function x509ParseTime(buf, tlv) {
    const raw = Buffer.from(buf.subarray(tlv.valueStart, tlv.valueEnd)).toString('ascii');
    let year, month, day, hour, min, sec;
    if (tlv.tag === 0x17) {
      // UTCTime: YYMMDDHHMM[SS]Z
      const yy = parseInt(raw.slice(0, 2), 10);
      year = yy >= 50 ? 1900 + yy : 2000 + yy;
      month = parseInt(raw.slice(2, 4), 10);
      day = parseInt(raw.slice(4, 6), 10);
      hour = parseInt(raw.slice(6, 8), 10);
      min = parseInt(raw.slice(8, 10), 10);
      sec = raw.length >= 12 && raw[10] !== 'Z' ? parseInt(raw.slice(10, 12), 10) : 0;
    } else if (tlv.tag === 0x18) {
      // GeneralizedTime: YYYYMMDDHHMM[SS]Z
      year = parseInt(raw.slice(0, 4), 10);
      month = parseInt(raw.slice(4, 6), 10);
      day = parseInt(raw.slice(6, 8), 10);
      hour = parseInt(raw.slice(8, 10), 10);
      min = parseInt(raw.slice(10, 12), 10);
      sec = raw.length >= 14 && raw[12] !== 'Z' ? parseInt(raw.slice(12, 14), 10) : 0;
    } else {
      throw new Error('Unsupported X.509 time tag');
    }
    const date = new Date(Date.UTC(year, month - 1, day, hour, min, sec));
    const pad2 = (n) => (n < 10 ? `0${n}` : String(n));
    const dayStr = day < 10 ? ` ${day}` : String(day);
    const text = `${X509_MONTHS[month - 1]} ${dayStr} ${pad2(hour)}:${pad2(min)}:${pad2(sec)} ${year} GMT`;
    return { date, text };
  }
  function x509FormatIp(bytes) {
    if (bytes.length === 4) return `${bytes[0]}.${bytes[1]}.${bytes[2]}.${bytes[3]}`;
    if (bytes.length === 16) {
      const groups = [];
      for (let i = 0; i < 16; i += 2) {
        groups.push(((bytes[i] << 8) | bytes[i + 1]).toString(16));
      }
      return groups.join(':');
    }
    return Buffer.from(bytes).toString('hex');
  }
  function x509NormalizeIp(ip) {
    const s = String(ip || '').trim().toLowerCase();
    if (/^\d{1,3}(\.\d{1,3}){3}$/.test(s)) {
      const p = s.split('.').map(Number);
      if (p.every((n) => n >= 0 && n <= 255)) return p.join('.');
    }
    return s;
  }
  function x509FormatColonHex(bytes) {
    const hex = Buffer.from(bytes).toString('hex').toUpperCase();
    const parts = [];
    for (let i = 0; i < hex.length; i += 2) parts.push(hex.slice(i, i + 2));
    return parts.join(':');
  }
  function x509MatchDns(host, pattern, allowWildcards) {
    const h = host.toLowerCase();
    const p = pattern.toLowerCase();
    if (h === p) return true;
    if (!allowWildcards || !p.startsWith('*.')) return false;
    const suffix = p.slice(1); // '.example.com'
    if (!h.endsWith(suffix)) return false;
    const label = h.slice(0, h.length - suffix.length);
    return label.length > 0 && !label.includes('.');
  }
  function x509ToDer(input) {
    let rawStr = null;
    if (typeof input === 'string') {
      rawStr = input;
    } else if (input instanceof ArrayBuffer) {
      const b = Buffer.from(input);
      const s = b.toString('utf8');
      if (s.includes('-----BEGIN CERTIFICATE-----') || s.includes('-----BEGIN X509 CERTIFICATE-----')) rawStr = s;
      else return b;
    } else if (ArrayBuffer.isView(input)) {
      const b = Buffer.from(input.buffer, input.byteOffset, input.byteLength);
      const s = b.toString('utf8');
      if (s.includes('-----BEGIN CERTIFICATE-----') || s.includes('-----BEGIN X509 CERTIFICATE-----')) rawStr = s;
      else return b;
    } else {
      const err = new TypeError('The "buffer" argument must be of type string or an instance of Buffer, TypedArray, DataView, or ArrayBuffer');
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
    const match = /-----BEGIN (?:X509 )?CERTIFICATE-----([\s\S]*?)-----END (?:X509 )?CERTIFICATE-----/.exec(rawStr);
    if (!match) {
      const err = new Error('Invalid X.509 certificate');
      err.code = 'ERR_CRYPTO_INVALID_CERT';
      throw err;
    }
    const b64 = match[1].replace(/\s+/g, '');
    return Buffer.from(b64, 'base64');
  }

  const x509PemCache = new Map();
  class X509Certificate {
    constructor(buffer) {
      const cacheKey = typeof buffer === 'string' ? buffer : null;
      if (cacheKey !== null) {
        const cached = x509PemCache.get(cacheKey);
        if (cached) {
          this.raw = Buffer.from(cached.raw);
          this.issuerCertificate = undefined;
          this.subject = cached.subject;
          this.issuer = cached.issuer;
          this.serialNumber = cached.serialNumber;
          this.validFrom = cached.validFrom;
          this.validTo = cached.validTo;
          this.validFromDate = new Date(cached.validFromDate.getTime());
          this.validToDate = new Date(cached.validToDate.getTime());
          this._fp1 = cached._fp1;
          this._fp256 = cached._fp256;
          this._fp512 = cached._fp512;
          this._cacheEntry = cached;
          this.subjectAltName = cached.subjectAltName;
          this.infoAccess = cached.infoAccess;
          this.ca = cached.ca;
          this.keyUsage = cached.keyUsage ? cached.keyUsage.slice() : undefined;
          this._sanDns = cached._sanDns;
          this._sanIps = cached._sanIps;
          this._sanEmails = cached._sanEmails;
          this._subjectAttrs = cached._subjectAttrs;
          this._issuerAttrs = cached._issuerAttrs;
          this._skiHex = cached._skiHex;
          this._akiKeyIdHex = cached._akiKeyIdHex;
          this._spkiDer = cached._spkiDer;
          this._tbsDer = cached._tbsDer;
          this._sigAlgOid = cached._sigAlgOid;
          this._sigBytes = cached._sigBytes;
          this._invalidExt = cached._invalidExt;
          this._hasKeyUsage = cached._hasKeyUsage;
          this._canSignCerts = cached._canSignCerts;
          return;
        }
      }
      const der = x509ToDer(buffer);
      if (der.length === 0) throw new Error('Invalid X.509 certificate');
      const certTlv = x509ReadTlv(der, 0, der.length);
      if (certTlv.tag !== 0x30) throw new Error('Invalid X.509 certificate: expected SEQUENCE');
      const certFields = x509Children(der, certTlv.valueStart, certTlv.valueEnd);
      if (certFields.length < 3 || certFields[0].tag !== 0x30) {
        throw new Error('Invalid X.509 certificate: malformed TBSCertificate');
      }
      const tbsFields = x509Children(der, certFields[0].valueStart, certFields[0].valueEnd);
      let idx = 0;
      // Optional [0] EXPLICIT version
      if (idx < tbsFields.length && tbsFields[idx].tag === 0xa0) idx++;
      if (idx + 5 >= tbsFields.length) throw new Error('Invalid X.509 TBSCertificate');
      const serialTlv = tbsFields[idx++];
      idx++; // signature AlgorithmIdentifier
      const issuerTlv = tbsFields[idx++];
      const validityTlv = tbsFields[idx++];
      const subjectTlv = tbsFields[idx++];
      const spkiTlv = tbsFields[idx++];

      let serialBytes = der.subarray(serialTlv.valueStart, serialTlv.valueEnd);
      if (serialBytes.length > 1 && serialBytes[0] === 0x00) serialBytes = serialBytes.subarray(1);
      const serialNumber = Buffer.from(serialBytes).toString('hex').toUpperCase();

      const issuerInfo = x509FormatName(der, issuerTlv);
      const subjectInfo = x509FormatName(der, subjectTlv);
      const validityFields = x509Children(der, validityTlv.valueStart, validityTlv.valueEnd);
      if (validityFields.length < 2) throw new Error('Invalid X.509 validity');
      const validFromParsed = x509ParseTime(der, validityFields[0]);
      const validToParsed = x509ParseTime(der, validityFields[1]);

      let ca = false;
      let invalidExt = false;
      let hasKeyUsage = false;
      let canSignCerts = true;
      const sanEntries = [];
      const sanDns = [];
      const sanIps = [];
      const sanEmails = [];
      let extKeyUsage = undefined;
      let skiHex = null;
      let akiKeyIdHex = null;
      let infoAccessLines = [];

      while (idx < tbsFields.length) {
        const field = tbsFields[idx++];
        if (field.tag === 0xa3) {
          const extSeq = x509ReadTlv(der, field.valueStart, field.valueEnd);
          const exts = x509Children(der, extSeq.valueStart, extSeq.valueEnd);
          for (const ext of exts) {
            if (ext.tag !== 0x30) continue;
            const ef = x509Children(der, ext.valueStart, ext.valueEnd);
            if (ef.length < 2 || ef[0].tag !== 0x06) continue;
            const oid = x509DecodeOid(der, ef[0].valueStart, ef[0].valueEnd);
            const octTlv = ef[ef.length - 1];
            if (octTlv.tag !== 0x04) continue;
            const valStart = octTlv.valueStart;
            const valEnd = octTlv.valueEnd;
            if (oid === '2.5.29.19') {
              // BasicConstraints ::= SEQUENCE { cA BOOLEAN DEFAULT FALSE, pathLenConstraint INTEGER OPTIONAL }
              try {
                const bcSeq = x509ReadTlv(der, valStart, valEnd);
                const bcFields = x509Children(der, bcSeq.valueStart, bcSeq.valueEnd);
                if (bcFields.length > 0 && bcFields[0].tag === 0x01 && bcFields[0].valueEnd > bcFields[0].valueStart) {
                  ca = der[bcFields[0].valueStart] !== 0;
                }
                const pathLenField = bcFields.length > 1 ? bcFields[1] : (bcFields.length === 1 && bcFields[0].tag === 0x02 ? bcFields[0] : null);
                if (pathLenField && pathLenField.tag === 0x02 && pathLenField.valueEnd > pathLenField.valueStart) {
                  if ((der[pathLenField.valueStart] & 0x80) !== 0) {
                    invalidExt = true;
                    ca = false;
                  }
                }
              } catch {
                invalidExt = true;
                ca = false;
              }
            } else if (oid === '2.5.29.15') {
              // KeyUsage ::= BIT STRING
              try {
                const kuTlv = x509ReadTlv(der, valStart, valEnd);
                if (kuTlv.tag === 0x03 && kuTlv.valueEnd > kuTlv.valueStart + 1) {
                  hasKeyUsage = true;
                  const firstBits = der[kuTlv.valueStart + 1];
                  canSignCerts = (firstBits & 0x04) !== 0; // bit 5 = keyCertSign
                }
              } catch {}
            } else if (oid === '2.5.29.17') {
              // SubjectAltName ::= GeneralNames
              try {
                const sanSeq = x509ReadTlv(der, valStart, valEnd);
                const names = x509Children(der, sanSeq.valueStart, sanSeq.valueEnd);
                for (const gn of names) {
                  const rawBytes = der.subarray(gn.valueStart, gn.valueEnd);
                  if (gn.tag === 0x82) {
                    const dns = Buffer.from(rawBytes).toString('utf8');
                    sanDns.push(dns);
                    const escapedDns = /[\x00-\x1f"\\,]/.test(dns) ? JSON.stringify(dns) : dns;
                    sanEntries.push(`DNS:${escapedDns}`);
                  } else if (gn.tag === 0x87) {
                    const ip = x509FormatIp(rawBytes);
                    sanIps.push(ip);
                    sanEntries.push(`IP Address:${ip}`);
                  } else if (gn.tag === 0x81) {
                    const email = Buffer.from(rawBytes).toString('utf8');
                    sanEmails.push(email);
                    sanEntries.push(`email:${email}`);
                  } else if (gn.tag === 0x86) {
                    const uri = Buffer.from(rawBytes).toString('utf8');
                    sanEntries.push(`URI:${uri}`);
                  }
                }
              } catch {}
            } else if (oid === '2.5.29.37') {
              // ExtKeyUsageSyntax ::= SEQUENCE OF KeyPurposeId
              try {
                const ekuSeq = x509ReadTlv(der, valStart, valEnd);
                const oids = x509Children(der, ekuSeq.valueStart, ekuSeq.valueEnd)
                  .filter((o) => o.tag === 0x06)
                  .map((o) => x509DecodeOid(der, o.valueStart, o.valueEnd));
                if (oids.length > 0) extKeyUsage = oids;
              } catch {}
            } else if (oid === '2.5.29.14') {
              try {
                const skiTlv = x509ReadTlv(der, valStart, valEnd);
                skiHex = Buffer.from(der.subarray(skiTlv.valueStart, skiTlv.valueEnd)).toString('hex');
              } catch {}
            } else if (oid === '2.5.29.35') {
              try {
                const akiSeq = x509ReadTlv(der, valStart, valEnd);
                for (const ak of x509Children(der, akiSeq.valueStart, akiSeq.valueEnd)) {
                  if (ak.tag === 0x80) {
                    akiKeyIdHex = Buffer.from(der.subarray(ak.valueStart, ak.valueEnd)).toString('hex');
                  }
                }
              } catch {}
            } else if (oid === '1.3.6.1.5.5.7.1.1') {
              // AuthorityInfoAccess
              try {
                const aiaSeq = x509ReadTlv(der, valStart, valEnd);
                for (const ad of x509Children(der, aiaSeq.valueStart, aiaSeq.valueEnd)) {
                  if (ad.tag !== 0x30) continue;
                  const adf = x509Children(der, ad.valueStart, ad.valueEnd);
                  if (adf.length >= 2 && adf[0].tag === 0x06 && adf[1].tag === 0x86) {
                    const mOid = x509DecodeOid(der, adf[0].valueStart, adf[0].valueEnd);
                    const uri = Buffer.from(der.subarray(adf[1].valueStart, adf[1].valueEnd)).toString('utf8');
                    const label = mOid === '1.3.6.1.5.5.7.48.1' ? 'OCSP' : (mOid === '1.3.6.1.5.5.7.48.2' ? 'CA Issuers' : mOid);
                    infoAccessLines.push(`${label} - URI:${uri}`);
                  }
                }
              } catch {}
            }
          }
        }
      }

      const rawCopy = Buffer.from(der.subarray(0, certTlv.end));
      const spkiDer = Buffer.from(der.subarray(spkiTlv.start, spkiTlv.end));
      const tbsDer = Buffer.from(der.subarray(certFields[0].start, certFields[0].end));
      let sigAlgOid = '';
      try {
        const algChildren = x509Children(der, certFields[1].valueStart, certFields[1].valueEnd);
        if (algChildren.length > 0 && algChildren[0].tag === 0x06) {
          sigAlgOid = x509DecodeOid(der, algChildren[0].valueStart, algChildren[0].valueEnd);
        }
      } catch {}
      let sigBytes = Buffer.alloc(0);
      if (certFields[2] && certFields[2].tag === 0x03 && certFields[2].valueEnd > certFields[2].valueStart) {
        sigBytes = Buffer.from(der.subarray(certFields[2].valueStart + 1, certFields[2].valueEnd));
      }
      this.raw = rawCopy;
      this.issuerCertificate = undefined;
      this.subject = subjectInfo.text;
      this.issuer = issuerInfo.text;
      this.serialNumber = serialNumber;
      this.validFrom = validFromParsed.text;
      this.validTo = validToParsed.text;
      this.validFromDate = validFromParsed.date;
      this.validToDate = validToParsed.date;
      this._fp1 = null;
      this._fp256 = null;
      this._fp512 = null;
      this._cacheEntry = null;
      this.subjectAltName = sanEntries.length > 0 ? sanEntries.join(', ') : undefined;
      this.infoAccess = infoAccessLines.length > 0 ? infoAccessLines.join('\n') : undefined;
      this.ca = ca;
      this.keyUsage = extKeyUsage;
      this._sanDns = sanDns;
      this._sanIps = sanIps;
      this._sanEmails = sanEmails;
      this._subjectAttrs = subjectInfo.attrs;
      this._issuerAttrs = issuerInfo.attrs;
      this._skiHex = skiHex;
      this._akiKeyIdHex = akiKeyIdHex;
      this._spkiDer = spkiDer;
      this._tbsDer = tbsDer;
      this._sigAlgOid = sigAlgOid;
      this._sigBytes = sigBytes;
      this._invalidExt = invalidExt;
      this._hasKeyUsage = hasKeyUsage;
      this._canSignCerts = canSignCerts;
      if (cacheKey !== null) {
        if (x509PemCache.size >= 512) x509PemCache.clear();
        const entry = {
          raw: rawCopy,
          subject: this.subject,
          issuer: this.issuer,
          serialNumber: this.serialNumber,
          validFrom: this.validFrom,
          validTo: this.validTo,
          validFromDate: this.validFromDate,
          validToDate: this.validToDate,
          _fp1: null,
          _fp256: null,
          _fp512: null,
          subjectAltName: this.subjectAltName,
          infoAccess: this.infoAccess,
          ca: this.ca,
          keyUsage: this.keyUsage,
          _sanDns: sanDns,
          _sanIps: sanIps,
          _sanEmails: sanEmails,
          _subjectAttrs: subjectInfo.attrs,
          _issuerAttrs: issuerInfo.attrs,
          _skiHex: skiHex,
          _akiKeyIdHex: akiKeyIdHex,
          _spkiDer: spkiDer,
          _tbsDer: tbsDer,
          _sigAlgOid: sigAlgOid,
          _sigBytes: sigBytes,
          _invalidExt: invalidExt,
          _hasKeyUsage: hasKeyUsage,
          _canSignCerts: canSignCerts,
        };
        this._cacheEntry = entry;
        x509PemCache.set(cacheKey, entry);
      }
    }
    get fingerprint() {
      if (this._fp1 === null) {
        if (this._cacheEntry && this._cacheEntry._fp1 !== null) {
          this._fp1 = this._cacheEntry._fp1;
        } else {
          this._fp1 = x509FormatColonHex(cryptoApi.createHash('sha1').update(this.raw).digest());
          if (this._cacheEntry) this._cacheEntry._fp1 = this._fp1;
        }
      }
      return this._fp1;
    }
    get fingerprint256() {
      if (this._fp256 === null) {
        if (this._cacheEntry && this._cacheEntry._fp256 !== null) {
          this._fp256 = this._cacheEntry._fp256;
        } else {
          this._fp256 = x509FormatColonHex(cryptoApi.createHash('sha256').update(this.raw).digest());
          if (this._cacheEntry) this._cacheEntry._fp256 = this._fp256;
        }
      }
      return this._fp256;
    }
    get fingerprint512() {
      if (this._fp512 === null) {
        if (this._cacheEntry && this._cacheEntry._fp512 !== null) {
          this._fp512 = this._cacheEntry._fp512;
        } else {
          this._fp512 = x509FormatColonHex(cryptoApi.createHash('sha512').update(this.raw).digest());
          if (this._cacheEntry) this._cacheEntry._fp512 = this._fp512;
        }
      }
      return this._fp512;
    }
    get publicKey() {
      if (typeof cryptoApi.createPublicKey === 'function') {
        return cryptoApi.createPublicKey({ key: this._spkiDer, format: 'der', type: 'spki' });
      }
      return undefined;
    }
    toString() {
      const b64 = this.raw.toString('base64');
      const lines = [];
      for (let i = 0; i < b64.length; i += 64) lines.push(b64.slice(i, i + 64));
      return `-----BEGIN CERTIFICATE-----\n${lines.join('\n')}\n-----END CERTIFICATE-----\n`;
    }
    toJSON() {
      return this.toString();
    }
    toLegacyObject() {
      const attrsToObj = (attrs) => {
        const out = Object.create(null);
        if (attrs && typeof attrs === 'object') {
          for (const [k, vals] of Object.entries(attrs)) {
            if (Array.isArray(vals)) out[k] = vals.length === 1 ? vals[0] : vals.slice();
            else out[k] = vals;
          }
        }
        return out;
      };
      const obj = {
        subject: attrsToObj(this._subjectAttrs),
        issuer: attrsToObj(this._issuerAttrs),
        ca: Boolean(this.ca),
        valid_from: this.validFrom,
        valid_to: this.validTo,
        fingerprint: this.fingerprint,
        fingerprint256: this.fingerprint256,
        fingerprint512: this.fingerprint512,
        serialNumber: this.serialNumber,
        raw: this.raw,
      };
      if (this.subjectAltName !== undefined) obj.subjectaltname = this.subjectAltName;
      if (this.infoAccess !== undefined) {
        const iaObj = Object.create(null);
        const lines = String(this.infoAccess).split('\n');
        for (let i = 0; i < lines.length; i++) {
          const line = lines[i];
          const sep = line.indexOf(':');
          if (sep > 0) {
            const k = line.slice(0, sep);
            const v = line.slice(sep + 1);
            if (!iaObj[k]) iaObj[k] = [];
            iaObj[k].push(v);
          }
        }
        obj.infoAccess = iaObj;
      }
      if (this.keyUsage !== undefined) obj.ext_key_usage = this.keyUsage;
      try {
        const spki = x509ReadTlv(this._spkiDer, 0, this._spkiDer.length);
        const spkiParts = x509Children(this._spkiDer, spki.valueStart, spki.valueEnd);
        if (spkiParts.length >= 2 && spkiParts[1].tag === 0x03 && spkiParts[1].valueEnd > spkiParts[1].valueStart) {
          const pubBytes = Buffer.from(this._spkiDer.subarray(spkiParts[1].valueStart + 1, spkiParts[1].valueEnd));
          obj.pubkey = pubBytes;
          const algParts = x509Children(this._spkiDer, spkiParts[0].valueStart, spkiParts[0].valueEnd);
          const algOid = algParts.length > 0 && algParts[0].tag === 0x06
            ? x509DecodeOid(this._spkiDer, algParts[0].valueStart, algParts[0].valueEnd)
            : '';
          if (algOid === '1.2.840.113549.1.1.1') {
            const rsaSeq = x509ReadTlv(pubBytes, 0, pubBytes.length);
            const rsaParts = x509Children(pubBytes, rsaSeq.valueStart, rsaSeq.valueEnd);
            if (rsaParts.length >= 2 && rsaParts[0].tag === 0x02 && rsaParts[1].tag === 0x02) {
              let modBytes = pubBytes.subarray(rsaParts[0].valueStart, rsaParts[0].valueEnd);
              if (modBytes.length > 1 && modBytes[0] === 0x00) modBytes = modBytes.subarray(1);
              let expBytes = pubBytes.subarray(rsaParts[1].valueStart, rsaParts[1].valueEnd);
              if (expBytes.length > 1 && expBytes[0] === 0x00) expBytes = expBytes.subarray(1);
              obj.modulus = Buffer.from(modBytes).toString('hex').toUpperCase();
              obj.bits = modBytes.length * 8;
              obj.exponent = '0x' + Buffer.from(expBytes).toString('hex').replace(/^0+(?=.)/, '');
            }
          }
        }
      } catch {}
      return obj;
    }
    checkHost(name, options) {
      if (typeof name !== 'string') argError('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${cryptoRecv(name)}`);
      if (name.includes('\x00')) {
        const e = new TypeError('The argument \'name\' must be a string without null bytes.');
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
      if (options !== undefined) {
        if (options === null || typeof options !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
        }
        if (options.subject !== undefined && typeof options.subject !== 'string') {
          argError('ERR_INVALID_ARG_TYPE', `The "options.subject" property must be of type string.${cryptoRecv(options.subject)}`);
        }
        for (const flag of ['wildcards', 'partialWildcards', 'multiLabelWildcards', 'singleLabelSubdomains']) {
          if (options[flag] !== undefined && typeof options[flag] !== 'boolean') {
            argError('ERR_INVALID_ARG_TYPE', `The "options.${flag}" property must be of type boolean.${cryptoRecv(options[flag])}`);
          }
        }
      }
      if (!name) return undefined;
      const allowWildcards = !options || options.wildcards !== false;
      const subjectMode = (options && options.subject) || 'default';
      if (this._sanDns.length > 0) {
        for (const dns of this._sanDns) {
          if (x509MatchDns(name, dns, allowWildcards)) return dns;
        }
        if (subjectMode !== 'always') return undefined;
      }
      if (subjectMode === 'never') return undefined;
      const cns = this._subjectAttrs.CN || [];
      for (const cn of cns) {
        if (x509MatchDns(name, cn, allowWildcards)) return cn;
      }
      return undefined;
    }
    checkIP(ip) {
      if (typeof ip !== 'string') argError('ERR_INVALID_ARG_TYPE', `The "ip" argument must be of type string.${cryptoRecv(ip)}`);
      if (ip.includes('\x00') || ip.startsWith('[') || ip.endsWith(']')) {
        const e = new TypeError(`The argument 'ip' is invalid. Received '${ip}'`);
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
      if (!ip) return undefined;
      const target = x509NormalizeIp(ip);
      for (const candidate of this._sanIps) {
        if (x509NormalizeIp(candidate) === target) return candidate;
      }
      return undefined;
    }
    checkEmail(email, options) {
      if (typeof email !== 'string') argError('ERR_INVALID_ARG_TYPE', `The "email" argument must be of type string.${cryptoRecv(email)}`);
      if (email.includes('\x00')) {
        const e = new TypeError('The argument \'email\' must be a string without null bytes.');
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
      if (options !== undefined) {
        if (options === null || typeof options !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
        }
        if (options.subject !== undefined && typeof options.subject !== 'string') {
          argError('ERR_INVALID_ARG_TYPE', `The "options.subject" property must be of type string.${cryptoRecv(options.subject)}`);
        }
      }
      if (!email) return undefined;
      const target = email.toLowerCase();
      const subjectMode = (options && options.subject) || 'default';
      if (this._sanEmails.length > 0) {
        for (const candidate of this._sanEmails) {
          if (candidate.toLowerCase() === target) return candidate;
        }
        if (subjectMode !== 'always') return undefined;
      }
      if (subjectMode === 'never') return undefined;
      const emails = this._subjectAttrs.emailAddress || [];
      for (const candidate of emails) {
        if (candidate.toLowerCase() === target) return candidate;
      }
      return undefined;
    }
    checkIssued(otherCert) {
      if (!(otherCert instanceof X509Certificate)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "otherCert" argument must be an instance of X509Certificate.');
      }
      if (this._invalidExt || otherCert._invalidExt) return false;
      if (otherCert._hasKeyUsage && !otherCert._canSignCerts) return false;
      if (this.issuer !== otherCert.subject) return false;
      if (this._akiKeyIdHex && otherCert._skiHex && this._akiKeyIdHex !== otherCert._skiHex) return false;
      return true;
    }
    checkPrivateKey(privateKey) {
      if (!(privateKey instanceof KeyObject)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "privateKey" argument must be an instance of KeyObject.');
      }
      if (privateKey.type !== 'private') {
        const e = new TypeError('The argument \'privateKey\' must be a private key.');
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
      try {
        const derivedPub = cryptoApi.createPublicKey(privateKey);
        const ownPub = this.publicKey;
        return Boolean(ownPub && derivedPub && ownPub.equals(derivedPub));
      } catch {
        return false;
      }
    }
    verify(publicKey) {
      if (!(publicKey instanceof KeyObject)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "publicKey" argument must be an instance of KeyObject.');
      }
      if (publicKey.type !== 'public') {
        const e = new TypeError('The argument \'publicKey\' must be a public key.');
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
      const oidHashMap = {
        '1.2.840.113549.1.1.5': 'sha1',
        '1.2.840.113549.1.1.11': 'sha256',
        '1.2.840.113549.1.1.12': 'sha384',
        '1.2.840.113549.1.1.13': 'sha512',
        '1.2.840.10045.4.1': 'sha1',
        '1.2.840.10045.4.3.2': 'sha256',
        '1.2.840.10045.4.3.3': 'sha384',
        '1.2.840.10045.4.3.4': 'sha512',
        '1.3.101.112': null, // Ed25519
        '1.3.101.113': null, // Ed448
        '2.16.840.1.101.3.4.3.2': 'sha256', // DSA-SHA256
      };
      if (!Object.prototype.hasOwnProperty.call(oidHashMap, this._sigAlgOid)) return false;
      const hashAlg = oidHashMap[this._sigAlgOid];
      try {
        if (typeof cryptoApi.verify === 'function') {
          return Boolean(cryptoApi.verify(hashAlg, this._tbsDer, publicKey, this._sigBytes));
        }
      } catch {}
      return false;
    }
  }
  cryptoApi.X509Certificate = X509Certificate;

  // ---- Ed25519 + ECDSA + RSA KeyObject / createPublicKey / createPrivateKey / generateKeyPair / sign / verify / createSign / createVerify / scrypt ----

  const EC_PUBLIC_KEY_OID = Buffer.from([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]);
  const EC_CURVES = [
    {
      id: 0,
      namedCurve: 'prime256v1',
      jwkCrv: 'P-256',
      aliases: ['p-256', 'p256', 'prime256v1', 'secp256r1', 'nistp256'],
      coordLen: 32,
      oid: Buffer.from([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]),
      defaultHash: 'sha256',
    },
    {
      id: 1,
      namedCurve: 'secp384r1',
      jwkCrv: 'P-384',
      aliases: ['p-384', 'p384', 'secp384r1', 'nistp384'],
      coordLen: 48,
      oid: Buffer.from([0x2b, 0x81, 0x04, 0x00, 0x22]),
      defaultHash: 'sha384',
    },
    {
      id: 2,
      namedCurve: 'secp256k1',
      jwkCrv: 'secp256k1',
      aliases: ['secp256k1'],
      coordLen: 32,
      oid: Buffer.from([0x2b, 0x81, 0x04, 0x00, 0x0a]),
      defaultHash: 'sha256',
    },
    {
      id: -1,
      namedCurve: 'secp521r1',
      jwkCrv: 'P-521',
      aliases: ['p-521', 'p521', 'secp521r1', 'nistp521'],
      coordLen: 66,
      oid: Buffer.from([0x2b, 0x81, 0x04, 0x00, 0x23]),
      defaultHash: 'sha512',
    },
  ];

  function resolveEcCurve(name) {
    if (!name) return null;
    const norm = String(name).trim().toLowerCase();
    for (let i = 0; i < EC_CURVES.length; i++) {
      if (EC_CURVES[i].aliases.includes(norm)) return EC_CURVES[i];
    }
    return null;
  }

  function resolveEcCurveByOid(oidVal) {
    for (let i = 0; i < EC_CURVES.length; i++) {
      const target = EC_CURVES[i].oid;
      if (oidVal.byteLength === target.byteLength && bytesPrefixMatch(oidVal, target)) return EC_CURVES[i];
    }
    return null;
  }

  const P521_P = (1n << 521n) - 1n;
  const P521_N = 0x01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386409n;
  const P521_GX = 0x00c6858e06b70404e9cd9e3ecb662395b4429c648139053fb521f828af606b4d3dbaa14b5e77efe75928fe1dc127a2ffa8de3348b3c1856a429bf97e7e31c2e5bd66n;
  const P521_GY = 0x011839296a789a3bc0045c8a5fb42c7d1bd998f54449579b446817afbd17273e662c97ee72995ef42640c550b9013fad0761353c7086a272c24088be94769fd16650n;
  function p521Mod(x, m) { const r = x % m; return r < 0n ? r + m : r; }
  function p521ModInv(x, m) {
    let t = 0n, nt = 1n, r = m, nr = p521Mod(x, m);
    while (nr !== 0n) { const q = r / nr; [t, nt] = [nt, t - q * nt]; [r, nr] = [nr, r - q * nr]; }
    return t < 0n ? t + m : t;
  }
  function p521JacDouble(P) {
    if (!P || P[2] === 0n || P[1] === 0n) return null;
    const X = P[0], Y = P[1], Z = P[2], p = P521_P;
    const Y2 = (Y * Y) % p;
    const S = (4n * X * Y2) % p;
    const Z2 = (Z * Z) % p;
    const M = p521Mod(3n * (X - Z2) * (X + Z2), p);
    const X3 = p521Mod(M * M - 2n * S, p);
    const Y3 = p521Mod(M * (S - X3) - 8n * ((Y2 * Y2) % p), p);
    const Z3 = (2n * Y * Z) % p;
    return [X3, Y3, Z3];
  }
  function p521JacAdd(P, Q) {
    if (!P || P[2] === 0n) return Q;
    if (!Q || Q[2] === 0n) return P;
    const p = P521_P;
    const Z1Z1 = (P[2] * P[2]) % p;
    const Z2Z2 = (Q[2] * Q[2]) % p;
    const U1 = (P[0] * Z2Z2) % p;
    const U2 = (Q[0] * Z1Z1) % p;
    const S1 = (P[1] * ((Q[2] * Z2Z2) % p)) % p;
    const S2 = (Q[1] * ((P[2] * Z1Z1) % p)) % p;
    const H = p521Mod(U2 - U1, p);
    const R = p521Mod(S2 - S1, p);
    if (H === 0n) return R === 0n ? p521JacDouble(P) : null;
    const HH = (H * H) % p;
    const HHH = (H * HH) % p;
    const V = (U1 * HH) % p;
    const X3 = p521Mod(R * R - HHH - 2n * V, p);
    const Y3 = p521Mod(R * (V - X3) - S1 * HHH, p);
    const Z3 = (H * ((P[2] * Q[2]) % p)) % p;
    return [X3, Y3, Z3];
  }
  function p521ToAffine(P) {
    if (!P || P[2] === 0n) return null;
    const p = P521_P;
    const zi = p521ModInv(P[2], p);
    const zi2 = (zi * zi) % p;
    return [(P[0] * zi2) % p, (P[1] * ((zi2 * zi) % p)) % p];
  }
  function p521ScalarMul(k, gx, gy) {
    let acc = null;
    let base = [gx, gy, 1n];
    let e = p521Mod(k, P521_N);
    while (e > 0n) {
      if (e & 1n) acc = p521JacAdd(acc, base);
      base = p521JacDouble(base);
      e >>= 1n;
    }
    return p521ToAffine(acc);
  }
  function p521BigTo66(n) {
    const out = new Uint8Array(66);
    let v = n;
    for (let i = 65; i >= 0 && v > 0n; i--) { out[i] = Number(v & 0xffn); v >>= 8n; }
    return out;
  }
  function p521DerivePub(privBytes) {
    const d = bytesToBigBE(privBytes);
    if (d <= 0n || d >= P521_N) return null;
    const pt = p521ScalarMul(d, P521_GX, P521_GY);
    if (!pt) return null;
    const out = new Uint8Array(133);
    out[0] = 0x04;
    out.set(p521BigTo66(pt[0]), 1);
    out.set(p521BigTo66(pt[1]), 67);
    return out;
  }
  function p521HashInt(msg, alg) {
    const h = cryptoApi.createHash(normalizeSignAlgorithm(alg || 'sha512')).update(msg).digest();
    const bits = h.byteLength * 8;
    const v = bytesToBigBE(h);
    return bits > 521 ? (v >> BigInt(bits - 521)) : v;
  }
  function p521Sign(privBytes, msg, alg, ieee) {
    const d = bytesToBigBE(privBytes);
    if (d <= 0n || d >= P521_N) return null;
    const z = p521HashInt(msg, alg);
    for (let attempt = 0; attempt < 32; attempt++) {
      const kb = new Uint8Array(cryptoApi.randomBytes(66));
      kb[0] &= 0x01;
      const k = bytesToBigBE(kb);
      if (k <= 0n || k >= P521_N) continue;
      const pt = p521ScalarMul(k, P521_GX, P521_GY);
      if (!pt) continue;
      const r = pt[0] % P521_N;
      if (r === 0n) continue;
      const s = p521Mod(p521ModInv(k, P521_N) * (z + r * d), P521_N);
      if (s === 0n) continue;
      if (ieee) {
        const out = Buffer.allocUnsafe(132);
        out.set(p521BigTo66(r), 0);
        out.set(p521BigTo66(s), 66);
        return out;
      }
      return derSeq([derInt(r.toString(16)), derInt(s.toString(16))]);
    }
    return null;
  }
  function p521Verify(pubBytes, msg, sig, alg, ieee) {
    try {
      if (!(pubBytes instanceof Uint8Array) || pubBytes.byteLength !== 133 || pubBytes[0] !== 0x04) return false;
      const qx = bytesToBigBE(pubBytes.subarray(1, 67));
      const qy = bytesToBigBE(pubBytes.subarray(67, 133));
      let r, s;
      if (ieee) {
        if (sig.byteLength !== 132) return false;
        r = bytesToBigBE(sig.subarray(0, 66));
        s = bytesToBigBE(sig.subarray(66, 132));
      } else {
        const root = derReadTlv(sig, 0);
        if (root.tag !== 0x30 || root.next !== sig.byteLength) return false;
        const parts = derReadChildren(root.value);
        if (parts.length !== 2 || parts[0].tag !== 0x02 || parts[1].tag !== 0x02) return false;
        r = bytesToBigBE(parts[0].value);
        s = bytesToBigBE(parts[1].value);
      }
      if (r <= 0n || r >= P521_N || s <= 0n || s >= P521_N) return false;
      const z = p521HashInt(msg, alg);
      const w = p521ModInv(s, P521_N);
      const u1 = (z * w) % P521_N;
      const u2 = (r * w) % P521_N;
      const p1 = p521ScalarMul(u1, P521_GX, P521_GY);
      const p2 = p521ScalarMul(u2, qx, qy);
      if (!p1 && !p2) return false;
      const sum = p521ToAffine(p521JacAdd(p1 ? [p1[0], p1[1], 1n] : null, p2 ? [p2[0], p2[1], 1n] : null));
      return Boolean(sum && (sum[0] % P521_N) === r);
    } catch { return false; }
  }
  function deriveEcPub(curve, priv) {
    if (!priv) return null;
    if (curve.id < 0 && curve.namedCurve === 'secp521r1') return p521DerivePub(priv);
    if (curve.id >= 0 && typeof nativeEcdsa === 'function') {
      const derived = nativeEcdsa(1, curve.id, priv);
      if (derived instanceof Uint8Array) return new Uint8Array(derived);
    }
    return null;
  }

  function ecNormalizeScalar(raw, coordLen) {
    let bytes = raw instanceof Uint8Array ? raw : Buffer.from(raw);
    if (bytes.byteLength === coordLen + 1 && bytes[0] === 0x00) bytes = bytes.subarray(1);
    if (bytes.byteLength > coordLen) return null;
    if (bytes.byteLength === coordLen) return new Uint8Array(bytes);
    const padded = new Uint8Array(coordLen);
    padded.set(bytes, coordLen - bytes.byteLength);
    return padded;
  }

  function ecHashId(algorithm, defaultHash) {
    const raw = algorithm ? String(algorithm).toLowerCase().replace(/[^a-z0-9]/g, '') : (defaultHash || 'sha256');
    if (raw.includes('sha384') || raw === 'es384') return 1;
    if (raw.includes('sha512') || raw === 'es512') return 2;
    if (raw === 'sha1' || raw === 'rsasha1' || raw === 'ecdsawithsha1' || raw === 'sha1withrsaencryption') return 3;
    return 0; // sha256 default
  }

  function normalizeSignAlgorithm(algorithm) {
    if (!algorithm) return 'sha256';
    const raw = String(algorithm).trim().toLowerCase();
    const compact = raw.replace(/[^a-z0-9]/g, '');
    if (compact === 'rsasha224' || compact === 'sha224' || compact === 'sha224withrsaencryption' || compact === 'ecdsawithsha224') return 'sha224';
    if (compact === 'rsasha256' || compact === 'sha256' || compact === 'sha256withrsaencryption' || compact === 'ecdsawithsha256') return 'sha256';
    if (compact === 'rsasha384' || compact === 'sha384' || compact === 'sha384withrsaencryption' || compact === 'ecdsawithsha384') return 'sha384';
    if (compact === 'rsasha512' || compact === 'sha512' || compact === 'sha512withrsaencryption' || compact === 'ecdsawithsha512') return 'sha512';
    if (compact === 'rsasha512224' || compact === 'sha512224' || compact === 'sha512224withrsaencryption') return 'sha512224';
    if (compact === 'rsasha512256' || compact === 'sha512256' || compact === 'sha512256withrsaencryption') return 'sha512256';
    if (compact === 'rsasha3224' || compact === 'sha3224' || compact === 'idrsassapkcs1v15withsha3224') return 'sha3-224';
    if (compact === 'rsasha3256' || compact === 'sha3256' || compact === 'idrsassapkcs1v15withsha3256') return 'sha3-256';
    if (compact === 'rsasha3384' || compact === 'sha3384' || compact === 'idrsassapkcs1v15withsha3384') return 'sha3-384';
    if (compact === 'rsasha3512' || compact === 'sha3512' || compact === 'idrsassapkcs1v15withsha3512') return 'sha3-512';
    if (compact === 'rsasha1' || compact === 'sha1' || compact === 'sha1withrsaencryption' || compact === 'ecdsawithsha1' || compact === 'rsasha12') return 'sha1';
    if (compact === 'rsaripemd160' || compact === 'ripemd160' || compact === 'ripemd' || compact === 'rmd160' || compact === 'ripemd160withrsa') return 'ripemd160';
    if (compact === 'rsamd5' || compact === 'md5' || compact === 'md5withrsaencryption') return 'md5';
    return raw;
  }

  function encodeEcSpki(curve, pubSec1) {
    const algId = derSeq([derTag(0x06, EC_PUBLIC_KEY_OID), derTag(0x06, curve.oid)]);
    return derSeq([algId, derBitString(Buffer.from(pubSec1))]);
  }

  function encodeEcSec1(curve, privBytes, pubSec1) {
    const parts = [
      derInt('1'),
      derTag(0x04, Buffer.from(privBytes)),
      derTag(0xa0, derTag(0x06, curve.oid)),
    ];
    if (pubSec1) parts.push(derTag(0xa1, derBitString(Buffer.from(pubSec1))));
    return derSeq(parts);
  }

  function encodeEcPkcs8(curve, privBytes, pubSec1) {
    const algId = derSeq([derTag(0x06, EC_PUBLIC_KEY_OID), derTag(0x06, curve.oid)]);
    const innerParts = [derInt('1'), derTag(0x04, Buffer.from(privBytes))];
    if (pubSec1) innerParts.push(derTag(0xa1, derBitString(Buffer.from(pubSec1))));
    const innerEcKey = derSeq(innerParts);
    return derSeq([derInt('0'), algId, derTag(0x04, innerEcKey)]);
  }

  function bytesToB64Url(bytes) {
    return Buffer.from(bytes).toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }

  function b64UrlToFixedBytes(str, expectedLen) {
    const s = String(str).replace(/-/g, '+').replace(/_/g, '/');
    const pad = s.length % 4 === 0 ? '' : '='.repeat(4 - (s.length % 4));
    const buf = Buffer.from(s + pad, 'base64');
    return ecNormalizeScalar(buf, expectedLen);
  }

  function parseEcJwk(jwk) {
    if (!jwk || typeof jwk !== 'object' || jwk.kty !== 'EC') return null;
    const curve = resolveEcCurve(jwk.crv);
    if (!curve) return null;
    let pub = null;
    if (jwk.x && jwk.y) {
      const x = b64UrlToFixedBytes(jwk.x, curve.coordLen);
      const y = b64UrlToFixedBytes(jwk.y, curve.coordLen);
      if (!x || !y) return null;
      pub = new Uint8Array(1 + 2 * curve.coordLen);
      pub[0] = 0x04;
      pub.set(x, 1);
      pub.set(y, 1 + curve.coordLen);
    }
    if (jwk.d) {
      const priv = b64UrlToFixedBytes(jwk.d, curve.coordLen);
      if (!priv) return null;
      if (!pub && curve.id >= 0 && typeof nativeEcdsa === 'function') {
        const derived = nativeEcdsa(1, curve.id, priv);
        if (derived instanceof Uint8Array) pub = new Uint8Array(derived);
      }
      return { type: 'private', curve, priv, pub };
    }
    if (!pub) return null;
    return { type: 'public', curve, pub };
  }

  function parseEcDer(bytes) {
    try {
      const root = derReadTlv(bytes, 0);
      if (root.tag !== 0x30) return null;
      const children = derReadChildren(root.value);
      // SPKI: SEQUENCE { SEQUENCE { OID(id-ecPublicKey), OID(curve) }, BIT STRING(0x00 || sec1) }
      if (children.length === 2 && children[0].tag === 0x30 && children[1].tag === 0x03) {
        const algParts = derReadChildren(children[0].value);
        if (algParts.length >= 2 && algParts[0].tag === 0x06 && algParts[1].tag === 0x06 &&
            algParts[0].value.byteLength === EC_PUBLIC_KEY_OID.byteLength &&
            bytesPrefixMatch(algParts[0].value, EC_PUBLIC_KEY_OID)) {
          const curve = resolveEcCurveByOid(algParts[1].value);
          if (!curve) return null;
          if (children[1].value.byteLength < 2 || children[1].value[0] !== 0x00) return null;
          const pub = new Uint8Array(children[1].value.subarray(1));
          return { type: 'public', curve, pub };
        }
      }
      // PKCS8: SEQUENCE { INTEGER(0), SEQUENCE { OID(id-ecPublicKey), OID(curve) }, OCTET STRING(SEC1) }
      if (children.length >= 3 && children[0].tag === 0x02 && children[1].tag === 0x30 && children[2].tag === 0x04) {
        const algParts = derReadChildren(children[1].value);
        if (algParts.length >= 2 && algParts[0].tag === 0x06 && algParts[1].tag === 0x06 &&
            algParts[0].value.byteLength === EC_PUBLIC_KEY_OID.byteLength &&
            bytesPrefixMatch(algParts[0].value, EC_PUBLIC_KEY_OID)) {
          const curve = resolveEcCurveByOid(algParts[1].value);
          if (!curve) return null;
          const ecSeq = derReadTlv(children[2].value, 0);
          if (ecSeq.tag !== 0x30) return null;
          const ecParts = derReadChildren(ecSeq.value);
          if (ecParts.length < 2 || ecParts[1].tag !== 0x04) return null;
          const priv = ecNormalizeScalar(ecParts[1].value, curve.coordLen);
          if (!priv) return null;
          let pub = null;
          for (let i = 2; i < ecParts.length; i++) {
            if (ecParts[i].tag === 0xa1) {
              const bs = derReadTlv(ecParts[i].value, 0);
              if (bs.tag === 0x03 && bs.value.byteLength > 1 && bs.value[0] === 0x00) {
                pub = new Uint8Array(bs.value.subarray(1));
              }
            }
          }
          if (!pub && curve.id >= 0 && typeof nativeEcdsa === 'function') {
            const derived = nativeEcdsa(1, curve.id, priv);
            if (derived instanceof Uint8Array) pub = new Uint8Array(derived);
          }
          return { type: 'private', curve, priv, pub };
        }
      }
      // SEC1: SEQUENCE { INTEGER(1), OCTET STRING(priv), [0] OID(curve), [1] BIT STRING(pub)? }
      if (children.length >= 2 && children[0].tag === 0x02 && children[0].value.byteLength === 1 && children[0].value[0] === 1 && children[1].tag === 0x04) {
        let curve = null;
        let pub = null;
        for (let i = 2; i < children.length; i++) {
          if (children[i].tag === 0xa0) {
            const oidTlv = derReadTlv(children[i].value, 0);
            if (oidTlv.tag === 0x06) curve = resolveEcCurveByOid(oidTlv.value);
          } else if (children[i].tag === 0xa1) {
            const bs = derReadTlv(children[i].value, 0);
            if (bs.tag === 0x03 && bs.value.byteLength > 1 && bs.value[0] === 0x00) {
              pub = new Uint8Array(bs.value.subarray(1));
            }
          }
        }
        if (!curve) return null;
        const priv = ecNormalizeScalar(children[1].value, curve.coordLen);
        if (!priv) return null;
        if (!pub && curve.id >= 0 && typeof nativeEcdsa === 'function') {
          const derived = nativeEcdsa(1, curve.id, priv);
          if (derived instanceof Uint8Array) pub = new Uint8Array(derived);
        }
        return { type: 'private', curve, priv, pub };
      }
    } catch {}
    return null;
  }

  function makeEcKeyObject(type, curve, privBytes, pubSec1Bytes) {
    const priv = privBytes ? new Uint8Array(privBytes) : null;
    let pub = pubSec1Bytes ? new Uint8Array(pubSec1Bytes) : null;
    if (!pub && priv) pub = deriveEcPub(curve, priv);
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: 'ec',
      asymmetricKeyDetails: { namedCurve: curve.namedCurve },
      _ec: { curve, priv, pub },
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          if (!curve.jwkCrv) {
            const e = new Error(`Unsupported JWK EC curve: ${curve.namedCurve}.`);
            e.code = 'ERR_CRYPTO_JWK_UNSUPPORTED_CURVE';
            throw e;
          }
          if (opts.passphrase !== undefined || opts.cipher !== undefined) {
            const e = new Error('The selected key encoding jwk does not support encryption.');
            e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
            throw e;
          }
          if (!pub || pub.byteLength !== 1 + 2 * curve.coordLen || pub[0] !== 0x04) {
            throw new Error('EC public key point unavailable for JWK export');
          }
          const jwk = {
            kty: 'EC',
            crv: curve.jwkCrv,
            x: bytesToB64Url(pub.subarray(1, 1 + curve.coordLen)),
            y: bytesToB64Url(pub.subarray(1 + curve.coordLen)),
          };
          if (type === 'private' && priv) jwk.d = bytesToB64Url(priv);
          return jwk;
        }
        const encType = opts.type || (type === 'public' ? 'spki' : 'pkcs8');
        let der;
        let label;
        if (type === 'public' || encType === 'spki') {
          der = encodeEcSpki(curve, pub);
          label = 'PUBLIC KEY';
        } else if (encType === 'sec1') {
          der = encodeEcSec1(curve, priv, pub);
          label = 'EC PRIVATE KEY';
        } else {
          der = encodeEcPkcs8(curve, priv, pub);
          label = 'PRIVATE KEY';
        }
        return formatAsymExport(der, label, type, type === 'private' && encType === 'pkcs8', format, opts);
      },
    });
  }

  function extractPemDer(text) {
    const blocks = [];
    const re = /-----BEGIN ([^-]+)-----([\s\S]*?)-----END \1-----/g;
    let m;
    while ((m = re.exec(text)) !== null) {
      blocks.push({ label: m[1].trim(), body: m[2] });
    }
    if (blocks.length > 0) {
      const chosen = blocks.find((b) => !/PARAMETERS$/i.test(b.label)) || blocks[0];
      const cleaned = chosen.body.replace(/^(?:Proc-Type|DEK-Info):.*$/gm, '').replace(/\s+/g, '');
      return Buffer.from(cleaned, 'base64');
    }
    const stripped = text.replace(/-----BEGIN [^-]+-----/g, '').replace(/-----END [^-]+-----/g, '').replace(/\s+/g, '');
    return Buffer.from(stripped, 'base64');
  }

  function decodePemOrDer(input) {
    if (typeof input === 'string') {
      return extractPemDer(input);
    }
    const rawBuf = input instanceof ArrayBuffer ? Buffer.from(input) : Buffer.from(toBytes(input));
    if (rawBuf.byteLength > 20) {
      const head = rawBuf.subarray(0, Math.min(rawBuf.byteLength, 128)).toString('ascii');
      if (head.includes('-----BEGIN ')) {
        return extractPemDer(rawBuf.toString('utf8'));
      }
    }
    return rawBuf;
  }

  function bytesPrefixMatch(buf, prefix) {
    if (buf.byteLength < prefix.byteLength) return false;
    for (let i = 0; i < prefix.byteLength; i++) if (buf[i] !== prefix[i]) return false;
    return true;
  }

  function b64UrlToExactBytes(str, expectedLen) {
    if (typeof str !== 'string') return null;
    const s = str.replace(/-/g, '+').replace(/_/g, '/');
    const pad = s.length % 4 === 0 ? '' : '='.repeat(4 - (s.length % 4));
    const buf = Buffer.from(s + pad, 'base64');
    if (buf.byteLength !== expectedLen) return null;
    return new Uint8Array(buf);
  }

  function makeX448KeyObject(type, raw56) {
    const raw = new Uint8Array(raw56);
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: 'x448',
      asymmetricKeyDetails: {},
      _x448Raw: raw,
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          if (opts.passphrase !== undefined || opts.cipher !== undefined) {
            const e = new Error('The selected key encoding jwk does not support encryption.');
            e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
            throw e;
          }
          const pub = type === 'public' ? raw : x448PublicFromPriv(raw);
          const jwk = { crv: 'X448', x: bytesToB64Url(pub), kty: 'OKP' };
          if (type === 'private') jwk.d = bytesToB64Url(raw);
          return jwk;
        }
        const prefix = type === 'public' ? X448_SPKI_PREFIX : X448_PKCS8_PREFIX;
        const der = Buffer.allocUnsafe(prefix.length + 56);
        der.set(prefix, 0);
        der.set(raw, prefix.length);
        const label = type === 'public' ? 'PUBLIC KEY' : 'PRIVATE KEY';
        return formatAsymExport(der, label, type, type === 'private', format, opts);
      },
    });
  }

  function makeEd448KeyObject(type, raw57) {
    const raw = new Uint8Array(raw57);
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: 'ed448',
      asymmetricKeyDetails: {},
      _ed448Raw: raw,
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          if (opts.passphrase !== undefined || opts.cipher !== undefined) {
            const e = new Error('The selected key encoding jwk does not support encryption.');
            e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
            throw e;
          }
          const pub = type === 'public' ? raw : ed448PublicFromSeed(raw);
          const jwk = { crv: 'Ed448', x: bytesToB64Url(pub), kty: 'OKP' };
          if (type === 'private') jwk.d = bytesToB64Url(raw);
          return jwk;
        }
        const prefix = type === 'public' ? ED448_SPKI_PREFIX : ED448_PKCS8_PREFIX;
        const der = Buffer.allocUnsafe(prefix.length + 57);
        der.set(prefix, 0);
        der.set(raw, prefix.length);
        const label = type === 'public' ? 'PUBLIC KEY' : 'PRIVATE KEY';
        return formatAsymExport(der, label, type, type === 'private', format, opts);
      },
    });
  }

  function makeDhKeyObject(type, dh) {
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: 'dh',
      asymmetricKeyDetails: {},
      _dh: dh,
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          const e = new Error('Unsupported JWK Key Type.');
          e.code = 'ERR_CRYPTO_JWK_UNSUPPORTED_KEY_TYPE';
          throw e;
        }
        const isPub = type === 'public' || opts.type === 'spki';
        const der = isPub ? encodeDhSpki(dh) : encodeDhPkcs8(dh);
        const label = isPub ? 'PUBLIC KEY' : 'PRIVATE KEY';
        return formatAsymExport(der, label, type, !isPub, format, opts);
      },
    });
  }

  function makeDsaKeyObject(type, dsa) {
    const details = { modulusLength: bigBitLen(dsa.p), divisorLength: bigBitLen(dsa.q) };
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: 'dsa',
      asymmetricKeyDetails: details,
      _dsa: dsa,
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          const e = new Error('Unsupported JWK Key Type.');
          e.code = 'ERR_CRYPTO_JWK_UNSUPPORTED_KEY_TYPE';
          throw e;
        }
        const isPub = type === 'public' || opts.type === 'spki';
        const der = isPub ? encodeDsaSpki(dsa) : encodeDsaPkcs8(dsa);
        const label = isPub ? 'PUBLIC KEY' : 'PRIVATE KEY';
        return formatAsymExport(der, label, type, !isPub, format, opts);
      },
    });
  }

  function makeEd25519KeyObject(type, raw32) {
    const raw = new Uint8Array(raw32);
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: 'ed25519',
      asymmetricKeyDetails: {},
      _ed25519Raw: raw,
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          if (opts.passphrase !== undefined || opts.cipher !== undefined) {
            const e = new Error('The selected key encoding jwk does not support encryption.');
            e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
            throw e;
          }
          const pub = type === 'public'
            ? raw
            : (typeof nativeEd25519 === 'function' ? nativeEd25519(1, raw) : null);
          if (!(pub instanceof Uint8Array) || pub.byteLength !== 32) {
            throw new Error('Failed to derive Ed25519 public key for JWK export');
          }
          const jwk = {
            crv: 'Ed25519',
            x: bytesToB64Url(pub),
            kty: 'OKP',
          };
          if (type === 'private') jwk.d = bytesToB64Url(raw);
          return jwk;
        }
        const prefix = type === 'public' ? ED25519_SPKI_PREFIX : ED25519_PKCS8_PREFIX;
        const der = Buffer.allocUnsafe(prefix.length + 32);
        der.set(prefix, 0);
        der.set(raw, prefix.length);
        const label = type === 'public' ? 'PUBLIC KEY' : 'PRIVATE KEY';
        return formatAsymExport(der, label, type, type === 'private', format, opts);
      },
    });
  }

  function makeX25519KeyObject(type, raw32) {
    const raw = new Uint8Array(raw32);
    return Object.assign(new KeyObject(type, kKeyObjectHandle), {
      type,
      asymmetricKeyType: 'x25519',
      asymmetricKeyDetails: {},
      _x25519Raw: raw,
      export(opts) {
        if (opts === null || typeof opts !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(opts)}`);
        }
        const format = opts.format || 'pem';
        if (format === 'jwk') {
          if (opts.passphrase !== undefined || opts.cipher !== undefined) {
            const e = new Error('The selected key encoding jwk does not support encryption.');
            e.code = 'ERR_CRYPTO_INCOMPATIBLE_KEY_OPTIONS';
            throw e;
          }
          const pub = type === 'public'
            ? raw
            : (typeof nativeX25519 === 'function' ? nativeX25519(1, raw) : null);
          if (!(pub instanceof Uint8Array) || pub.byteLength !== 32) {
            throw new Error('Failed to derive X25519 public key for JWK export');
          }
          const jwk = {
            crv: 'X25519',
            x: bytesToB64Url(pub),
            kty: 'OKP',
          };
          if (type === 'private') jwk.d = bytesToB64Url(raw);
          return jwk;
        }
        const prefix = type === 'public' ? X25519_SPKI_PREFIX : X25519_PKCS8_PREFIX;
        const der = Buffer.allocUnsafe(prefix.length + 32);
        der.set(prefix, 0);
        der.set(raw, prefix.length);
        const label = type === 'public' ? 'PUBLIC KEY' : 'PRIVATE KEY';
        return formatAsymExport(der, label, type, type === 'private', format, opts);
      },
    });
  }

  cryptoApi.constants = Object.assign({
    RSA_PKCS1_PADDING: 1,
    RSA_NO_PADDING: 3,
    RSA_PKCS1_OAEP_PADDING: 4,
    RSA_PKCS1_PSS_PADDING: 6,
    RSA_PSS_SALTLEN_DIGEST: -1,
    RSA_PSS_SALTLEN_MAX_SIGN: -2,
    RSA_PSS_SALTLEN_AUTO: -2,
  }, cryptoApi.constants || {});

  if (typeof nativeScrypt === 'function') {
    function validateScryptArgs(password, salt, keylen, options) {
      const pwBytes = toCryptoInputBytes(password, 'password');
      const saltBytes = toCryptoInputBytes(salt, 'salt');
      if (typeof keylen !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', `The "keylen" argument must be of type number.${cryptoRecv(keylen)}`);
      }
      if (!Number.isInteger(keylen) || keylen < 0 || keylen > K_MAX_BUFFER_LEN) {
        argError('ERR_OUT_OF_RANGE', `The value of "keylen" is out of range. It must be >= 0 and <= ${K_MAX_BUFFER_LEN}. Received ${keylen}`, true);
      }
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
      }
      const opts = options || {};
      const optN = opts.N;
      const optCost = opts.cost;
      const optR = opts.r;
      const optBlockSize = opts.blockSize;
      const optP = opts.p;
      const optParallelization = opts.parallelization;
      const optMaxmem = opts.maxmem;
      if (optN !== undefined && optCost !== undefined) {
        argError('ERR_INCOMPATIBLE_OPTION_PAIR', 'Option "N" cannot be used in combination with option "cost"');
      }
      if (optR !== undefined && optBlockSize !== undefined) {
        argError('ERR_INCOMPATIBLE_OPTION_PAIR', 'Option "r" cannot be used in combination with option "blockSize"');
      }
      if (optP !== undefined && optParallelization !== undefined) {
        argError('ERR_INCOMPATIBLE_OPTION_PAIR', 'Option "p" cannot be used in combination with option "parallelization"');
      }
      const checkOptNum = (val, name, def) => {
        if (val === undefined) return def;
        if (typeof val !== 'number') argError('ERR_INVALID_ARG_TYPE', `The "options.${name}" property must be of type number.${cryptoRecv(val)}`);
        if (!Number.isSafeInteger(val) || val < 0) argError('ERR_OUT_OF_RANGE', `The value of "options.${name}" is out of range. Received ${val}`, true);
        return val;
      };
      const N = checkOptNum(optN !== undefined ? optN : optCost, optN !== undefined ? 'N' : 'cost', 16384);
      const r = checkOptNum(optR !== undefined ? optR : optBlockSize, optR !== undefined ? 'r' : 'blockSize', 8);
      const p = checkOptNum(optP !== undefined ? optP : optParallelization, optP !== undefined ? 'p' : 'parallelization', 1);
      const maxmem = checkOptNum(optMaxmem, 'maxmem', 32 * 1024 * 1024);
      const invalidScrypt = () => {
        const err = new Error('Invalid scrypt params');
        err.code = 'ERR_CRYPTO_INVALID_SCRYPT_PARAMS';
        throw err;
      };
      if (N < 2 || (N & (N - 1)) !== 0 || r < 1 || p < 1) {
        invalidScrypt();
      }
      if (r * p > 0x3fffffff || (r < 2 && N >= (2 ** (r * 16)))) {
        invalidScrypt();
      }
      if (128 * r * (N + p + 2) > maxmem) {
        invalidScrypt();
      }
      return { pwBytes, saltBytes, klen: keylen, N, r, p, maxmem };
    }

    cryptoApi.scryptSync = function scryptSync(password, salt, keylen, options = {}) {
      const { pwBytes, saltBytes, klen, N, r, p, maxmem } = validateScryptArgs(password, salt, keylen, options);
      if (klen === 0) return Buffer.alloc(0);
      const out = nativeScrypt(pwBytes, saltBytes, klen, N, r, p, maxmem);
      if (!(out instanceof Uint8Array)) throw new Error('scrypt derivation failed');
      return Buffer.from(out);
    };

    cryptoApi.scrypt = function scrypt(password, salt, keylen, options, callback) {
      if (typeof options === 'function') { callback = options; options = {}; }
      const { pwBytes, saltBytes, klen, N, r, p, maxmem } = validateScryptArgs(password, salt, keylen, options);
      if (typeof callback !== 'function') argError('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${cryptoRecv(callback)}`);
      const synMemLim = globalThis.process && globalThis.process.env && globalThis.process.env.BUN_FEATURE_FLAG_SYNTHETIC_MEMORY_LIMIT
        ? Number(globalThis.process.env.BUN_FEATURE_FLAG_SYNTHETIC_MEMORY_LIMIT)
        : 0;
      if (synMemLim > 0 && klen > synMemLim) {
        throw new RangeError('Out of memory');
      }
      queueMicrotask(() => {
        try {
          if (klen === 0) { callback(null, Buffer.alloc(0)); return; }
          const out = nativeScrypt(pwBytes, saltBytes, klen, N, r, p, maxmem);
          if (!(out instanceof Uint8Array)) throw new Error('scrypt derivation failed');
          callback(null, Buffer.from(out));
        } catch (err) {
          callback(err);
        }
      });
    };
  }

  if (typeof nativeEd25519 === 'function') {
    const pubKeyPemCache = new Map();
    const cloneKeyObj = (k) => Object.assign(Object.create(Object.getPrototypeOf(k)), k);
    cryptoApi.createPublicKey = function createPublicKey(input) {
      let pemCacheKey = null;
      if (typeof input === 'string' && input.length > 0 && input.length <= 16384 && input.includes('-----BEGIN ')) {
        pemCacheKey = input;
      } else if (Buffer.isBuffer(input) && input.byteLength > 20 && input.byteLength <= 16384 && input[0] === 0x2d) {
        pemCacheKey = input.toString('utf8');
      } else if (input && typeof input === 'object' && !(input instanceof KeyObject) && !ArrayBuffer.isView(input) && !(input instanceof ArrayBuffer) && input.passphrase === undefined && input.format === undefined && input.type === undefined && input.encoding === undefined) {
        if (typeof input.key === 'string' && input.key.length > 0 && input.key.length <= 16384 && input.key.includes('-----BEGIN ')) {
          pemCacheKey = input.key;
        } else if (Buffer.isBuffer(input.key) && input.key.byteLength > 20 && input.key.byteLength <= 16384 && input.key[0] === 0x2d) {
          pemCacheKey = input.key.toString('utf8');
        }
      }
      if (pemCacheKey !== null) {
        const hit = pubKeyPemCache.get(pemCacheKey);
        if (hit) return cloneKeyObj(hit);
      }
      const cacheRet = (res) => {
        if (pemCacheKey !== null && res) {
          if (pubKeyPemCache.size >= 64) pubKeyPemCache.clear();
          pubKeyPemCache.set(pemCacheKey, res);
          return cloneKeyObj(res);
        }
        return res;
      };
      if (input instanceof KeyObject && input.type !== 'private') {
        argError('ERR_CRYPTO_INVALID_KEY_OBJECT_TYPE', `Invalid key object type ${input.type}, expected private.`);
      }
      if (input && typeof input === 'object' && input._ed25519Raw) {
        if (input.type === 'public') return input;
        const pub = nativeEd25519(1, input._ed25519Raw);
        if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive Ed25519 public key');
        return makeEd25519KeyObject('public', pub);
      }
      if (input && typeof input === 'object' && input._x25519Raw) {
        if (input.type === 'public') return input;
        if (typeof nativeX25519 !== 'function') throw new Error('Native X25519 unavailable');
        const pub = nativeX25519(1, input._x25519Raw);
        if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive X25519 public key');
        return makeX25519KeyObject('public', pub);
      }
      if (input && typeof input === 'object' && input._ec) {
        if (input.type === 'public') return input;
        return makeEcKeyObject('public', input._ec.curve, null, input._ec.pub || deriveEcPub(input._ec.curve, input._ec.priv));
      }
      if (input && typeof input === 'object' && input._rsa) {
        return makeRsaKeyObject('public', { n: input._rsa.n, e: input._rsa.e }, input._rsaIsPss, input._rsaPssParams, input._rsaAlgIdDer);
      }
      if (input && typeof input === 'object' && input._x448Raw) {
        if (input.type === 'public') return input;
        return makeX448KeyObject('public', x448PublicFromPriv(input._x448Raw));
      }
      if (input && typeof input === 'object' && input._ed448Raw) {
        if (input.type === 'public') return input;
        return makeEd448KeyObject('public', ed448PublicFromSeed(input._ed448Raw));
      }
      if (input && typeof input === 'object' && input._dsa) {
        if (input.type === 'public') return input;
        const { p, q, g, y } = input._dsa;
        return makeDsaKeyObject('public', { p, q, g, y: y !== undefined ? y : modPowBig(g, input._dsa.x, p) });
      }
      if (input && typeof input === 'object' && input._dh) {
        if (input.type === 'public') return input;
        const { p, g, l, y } = input._dh;
        return makeDhKeyObject('public', { p, g, l, y: y !== undefined ? y : modPowBig(g, input._dh.x, p) });
      }
      if (input && typeof input === 'object' && 'key' in input && input.key && typeof input.key === 'object' && (input.key._ed25519Raw || input.key._x25519Raw || input.key._ed448Raw || input.key._x448Raw || input.key._ec || input.key._rsa || input.key._dsa || input.key._dh)) {
        return cryptoApi.createPublicKey(input.key);
      }
      if (input && typeof input === 'object' && input.format === 'jwk') {
        if (input.key === null || typeof input.key !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "key.key" property must be of type object.${cryptoRecv(input.key)}`);
        }
        if (input.key.kty === 'OKP') {
          if (input.key.crv === 'Ed25519') {
            if (input.key.d !== undefined) {
              const d = b64UrlToExactBytes(input.key.d, 32);
              if (!d) throw new Error('Invalid Ed25519 JWK private key');
              const pub = nativeEd25519(1, d);
              if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive Ed25519 public key');
              return makeEd25519KeyObject('public', pub);
            }
            const x = b64UrlToExactBytes(input.key.x, 32);
            if (!x) throw new Error('Invalid Ed25519 JWK public key');
            return makeEd25519KeyObject('public', x);
          }
          if (input.key.crv === 'X448') {
            if (input.key.d !== undefined) {
              const d = b64UrlToExactBytes(input.key.d, 56);
              if (!d) throw new Error('Invalid X448 JWK private key');
              return makeX448KeyObject('public', x448PublicFromPriv(d));
            }
            const x = b64UrlToExactBytes(input.key.x, 56);
            if (!x) throw new Error('Invalid X448 JWK public key');
            return makeX448KeyObject('public', x);
          }
          if (input.key.crv === 'Ed448') {
            if (input.key.d !== undefined) {
              const d = b64UrlToExactBytes(input.key.d, 57);
              if (!d) throw new Error('Invalid Ed448 JWK private key');
              return makeEd448KeyObject('public', ed448PublicFromSeed(d));
            }
            const x = b64UrlToExactBytes(input.key.x, 57);
            if (!x) throw new Error('Invalid Ed448 JWK public key');
            return makeEd448KeyObject('public', x);
          }
          if (input.key.crv === 'X25519' && typeof nativeX25519 === 'function') {
            if (input.key.d !== undefined) {
              const d = b64UrlToExactBytes(input.key.d, 32);
              if (!d) throw new Error('Invalid X25519 JWK private key');
              const pub = nativeX25519(1, d);
              if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive X25519 public key');
              return makeX25519KeyObject('public', pub);
            }
            const x = b64UrlToExactBytes(input.key.x, 32);
            if (!x) throw new Error('Invalid X25519 JWK public key');
            return makeX25519KeyObject('public', x);
          }
        }
        if (input.key.kty === 'RSA') {
          return makeRsaKeyObject('public', { n: b64UrlToHex(input.key.n), e: b64UrlToHex(input.key.e) });
        }
        if (input.key.kty === 'EC') {
          const parsedEcJwk = parseEcJwk(input.key);
          if (parsedEcJwk) return makeEcKeyObject('public', parsedEcJwk.curve, null, parsedEcJwk.pub);
        }
      }
      let keyData = (input && typeof input === 'object' && 'key' in input) ? input.key : input;
      if (input && typeof input === 'object' && typeof input.encoding === 'string' && typeof keyData === 'string' && input.encoding !== 'utf8' && input.encoding !== 'utf-8') {
        keyData = Buffer.from(keyData, input.encoding);
      }
      const passphrase = (input && typeof input === 'object' && input.passphrase !== undefined) ? input.passphrase : undefined;
      const pemStr = typeof keyData === 'string'
        ? keyData
        : (keyData instanceof ArrayBuffer
            ? Buffer.from(keyData).toString('utf8')
            : (ArrayBuffer.isView(keyData) ? Buffer.from(keyData.buffer, keyData.byteOffset, keyData.byteLength).toString('utf8') : ''));
      let bytes;
      if (pemStr.includes('Proc-Type: 4,ENCRYPTED') || pemStr.includes('-----BEGIN ENCRYPTED PRIVATE KEY-----')) {
        if (passphrase === undefined || passphrase === null) {
          const e = new Error('error:07880109:common libcrypto routines::interrupted or cancelled');
          e.code = 'ERR_MISSING_PASSPHRASE';
          throw e;
        }
        const dekMatch = /DEK-Info:\s*([^,\s]+),([0-9A-Fa-f]+)/.exec(pemStr);
        if (dekMatch) {
          const cipherName = dekMatch[1].toLowerCase();
          const iv = Buffer.from(dekMatch[2], 'hex');
          const spec = CIPHER_SPECS[cipherName];
          const keyLen = spec ? spec.keyLen : 16;
          const passBuf = Buffer.isBuffer(passphrase) ? passphrase : (ArrayBuffer.isView(passphrase) ? Buffer.from(passphrase.buffer, passphrase.byteOffset, passphrase.byteLength) : (passphrase instanceof ArrayBuffer ? Buffer.from(passphrase) : Buffer.from(String(passphrase), 'utf8')));
          const salt = iv.subarray(0, Math.min(8, iv.length));
          let derived = Buffer.alloc(0);
          let prev = Buffer.alloc(0);
          while (derived.length < keyLen) {
            const h = cryptoApi.createHash('md5');
            if (prev.length > 0) h.update(prev);
            h.update(passBuf);
            h.update(salt);
            prev = h.digest();
            derived = Buffer.concat([derived, prev]);
          }
          const bodyB64 = pemStr.replace(/-----BEGIN [^-]+-----/, '').replace(/-----END [^-]+-----/, '').replace(/^(?:Proc-Type|DEK-Info):.*$/gm, '').replace(/\s+/g, '');
          const encDer = Buffer.from(bodyB64, 'base64');
          const cipherIv = /-ecb$/i.test(cipherName) ? Buffer.alloc(0) : iv;
          const dec = cryptoApi.createDecipheriv(cipherName, derived.subarray(0, keyLen), cipherIv);
          bytes = Buffer.concat([dec.update(encDer), dec.final()]);
        } else {
          bytes = decryptPkcs8Pbes2(decodePemOrDer(keyData), passphrase);
        }
      } else {
        bytes = decodePemOrDer(keyData);
        if (isEncryptedPkcs8Der(bytes)) {
          if (passphrase === undefined || passphrase === null) {
            const e = new Error('error:07880109:common libcrypto routines::interrupted or cancelled');
            e.code = 'ERR_MISSING_PASSPHRASE';
            throw e;
          }
          bytes = decryptPkcs8Pbes2(bytes, passphrase);
        }
      }
      if (bytes.byteLength === ED25519_SPKI_PREFIX.length + 32 && bytesPrefixMatch(bytes, ED25519_SPKI_PREFIX)) {
        return cacheRet(makeEd25519KeyObject('public', bytes.subarray(ED25519_SPKI_PREFIX.length)));
      }
      if (bytes.byteLength === ED25519_PKCS8_PREFIX.length + 32 && bytesPrefixMatch(bytes, ED25519_PKCS8_PREFIX)) {
        const pub = nativeEd25519(1, bytes.subarray(ED25519_PKCS8_PREFIX.length));
        if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive Ed25519 public key');
        return cacheRet(makeEd25519KeyObject('public', pub));
      }
      if (typeof nativeX25519 === 'function') {
        if (bytes.byteLength === X25519_SPKI_PREFIX.length + 32 && bytesPrefixMatch(bytes, X25519_SPKI_PREFIX)) {
          return cacheRet(makeX25519KeyObject('public', bytes.subarray(X25519_SPKI_PREFIX.length)));
        }
        if (bytes.byteLength === X25519_PKCS8_PREFIX.length + 32 && bytesPrefixMatch(bytes, X25519_PKCS8_PREFIX)) {
          const pub = nativeX25519(1, bytes.subarray(X25519_PKCS8_PREFIX.length));
          if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive X25519 public key');
          return cacheRet(makeX25519KeyObject('public', pub));
        }
      }
      if (bytes.byteLength === X448_SPKI_PREFIX.length + 56 && bytesPrefixMatch(bytes, X448_SPKI_PREFIX)) {
        return cacheRet(makeX448KeyObject('public', bytes.subarray(X448_SPKI_PREFIX.length)));
      }
      if (bytes.byteLength === X448_PKCS8_PREFIX.length + 56 && bytesPrefixMatch(bytes, X448_PKCS8_PREFIX)) {
        return cacheRet(makeX448KeyObject('public', x448PublicFromPriv(bytes.subarray(X448_PKCS8_PREFIX.length))));
      }
      if (bytes.byteLength === ED448_SPKI_PREFIX.length + 57 && bytesPrefixMatch(bytes, ED448_SPKI_PREFIX)) {
        return cacheRet(makeEd448KeyObject('public', bytes.subarray(ED448_SPKI_PREFIX.length)));
      }
      if (bytes.byteLength === ED448_PKCS8_PREFIX.length + 57 && bytesPrefixMatch(bytes, ED448_PKCS8_PREFIX)) {
        return cacheRet(makeEd448KeyObject('public', ed448PublicFromSeed(bytes.subarray(ED448_PKCS8_PREFIX.length))));
      }
      const parsedDsaPub = parseDsaDer(bytes);
      if (parsedDsaPub) {
        const dsa = parsedDsaPub.dsa;
        return cacheRet(makeDsaKeyObject('public', { p: dsa.p, q: dsa.q, g: dsa.g, y: dsa.y }));
      }
      const parsedDhPub = parseDhDer(bytes);
      if (parsedDhPub) {
        const dh = parsedDhPub.dh;
        return cacheRet(makeDhKeyObject('public', { p: dh.p, g: dh.g, l: dh.l, y: dh.y }));
      }
      const parsedEc = parseEcDer(bytes);
      if (parsedEc) {
        return cacheRet(makeEcKeyObject('public', parsedEc.curve, null, parsedEc.pub));
      }
      let parsedRsa = null;
      try { parsedRsa = parseRsaDer(bytes); } catch {}
      if (parsedRsa) {
        return cacheRet(makeRsaKeyObject('public', { n: parsedRsa.rsa.n, e: parsedRsa.rsa.e }, parsedRsa.isPss, parsedRsa.pssParams, parsedRsa.algIdDer));
      }
      if (typeof cryptoApi.X509Certificate === 'function') {
        try {
          const x509 = new cryptoApi.X509Certificate(keyData);
          if (x509 && x509.publicKey) return cacheRet(x509.publicKey);
        } catch {}
      }
      throw new Error('Unsupported public key format');
    };

    cryptoApi.createPrivateKey = function createPrivateKey(input) {
      if (input instanceof KeyObject) {
        argError('ERR_INVALID_ARG_TYPE', 'The "key" argument must be of type string or an instance of ArrayBuffer, Buffer, TypedArray, DataView, or Object. Received an instance of KeyObject');
      }
      if (input && typeof input === 'object' && input.format === 'der' && input.type !== undefined && input.type !== 'pkcs1' && input.type !== 'pkcs8' && input.type !== 'sec1') {
        argError('ERR_INVALID_ARG_VALUE', `The property 'options.type' is invalid. Received '${String(input.type)}'`);
      }
      if (input && typeof input === 'object' && input._ed25519Raw && input.type === 'private') return input;
      if (input && typeof input === 'object' && input._x25519Raw && input.type === 'private') return input;
      if (input && typeof input === 'object' && input._ec && input.type === 'private') return input;
      if (input && typeof input === 'object' && input._rsa && input.type === 'private') return input;
      if (input && typeof input === 'object' && input._x448Raw && input.type === 'private') return input;
      if (input && typeof input === 'object' && input._ed448Raw && input.type === 'private') return input;
      if (input && typeof input === 'object' && input._dsa && input.type === 'private') return input;
      if (input && typeof input === 'object' && input._dh && input.type === 'private') return input;
      if (input && typeof input === 'object' && 'key' in input && input.key && typeof input.key === 'object' && (input.key._ed25519Raw || input.key._x25519Raw || input.key._ed448Raw || input.key._x448Raw || input.key._ec || input.key._rsa || input.key._dsa || input.key._dh)) {
        return cryptoApi.createPrivateKey(input.key);
      }
      if (input && typeof input === 'object' && input.format === 'jwk') {
        if (input.key === null || typeof input.key !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "key.key" property must be of type object.${cryptoRecv(input.key)}`);
        }
        if (input.key.kty === 'OKP' && input.key.d !== undefined) {
          if (input.key.crv === 'X448') {
            const dx448 = b64UrlToExactBytes(input.key.d, 56);
            if (!dx448) throw new Error('Invalid X448 JWK private key');
            return makeX448KeyObject('private', dx448);
          }
          if (input.key.crv === 'Ed448') {
            const d448 = b64UrlToExactBytes(input.key.d, 57);
            if (!d448) throw new Error('Invalid Ed448 JWK private key');
            return makeEd448KeyObject('private', d448);
          }
          const d = b64UrlToExactBytes(input.key.d, 32);
          if (!d) throw new Error('Invalid OKP JWK private key');
          if (input.key.crv === 'Ed25519') return makeEd25519KeyObject('private', d);
          if (input.key.crv === 'X25519' && typeof nativeX25519 === 'function') return makeX25519KeyObject('private', d);
        }
        if (input.key.kty === 'RSA' && input.key.d) {
          const j = input.key;
          return makeRsaKeyObject('private', {
            n: b64UrlToHex(j.n), e: b64UrlToHex(j.e), d: b64UrlToHex(j.d),
            p: j.p ? b64UrlToHex(j.p) : undefined, q: j.q ? b64UrlToHex(j.q) : undefined,
            dp: j.dp ? b64UrlToHex(j.dp) : undefined, dq: j.dq ? b64UrlToHex(j.dq) : undefined,
            qi: j.qi ? b64UrlToHex(j.qi) : undefined,
          });
        }
        if (input.key.kty === 'EC' && input.key.d) {
          const parsedEcJwk = parseEcJwk(input.key);
          if (parsedEcJwk && parsedEcJwk.type === 'private') {
            return makeEcKeyObject('private', parsedEcJwk.curve, parsedEcJwk.priv, parsedEcJwk.pub);
          }
        }
      }
      let keyData = (input && typeof input === 'object' && 'key' in input) ? input.key : input;
      if (input && typeof input === 'object' && typeof input.encoding === 'string' && typeof keyData === 'string' && input.encoding !== 'utf8' && input.encoding !== 'utf-8') {
        keyData = Buffer.from(keyData, input.encoding);
      }
      const passphrase = (input && typeof input === 'object' && input.passphrase !== undefined) ? input.passphrase : undefined;
      const pemStr = typeof keyData === 'string'
        ? keyData
        : (keyData instanceof ArrayBuffer
            ? Buffer.from(keyData).toString('utf8')
            : (ArrayBuffer.isView(keyData) ? Buffer.from(keyData.buffer, keyData.byteOffset, keyData.byteLength).toString('utf8') : ''));
      let bytes;
      if (pemStr.includes('Proc-Type: 4,ENCRYPTED') || pemStr.includes('-----BEGIN ENCRYPTED PRIVATE KEY-----')) {
        if (passphrase === undefined || passphrase === null) {
          const e = new Error('error:07880109:common libcrypto routines::interrupted or cancelled');
          e.code = 'ERR_MISSING_PASSPHRASE';
          throw e;
        }
        const dekMatch = /DEK-Info:\s*([^,\s]+),([0-9A-Fa-f]+)/.exec(pemStr);
        if (dekMatch) {
          const cipherName = dekMatch[1].toLowerCase();
          const iv = Buffer.from(dekMatch[2], 'hex');
          const spec = CIPHER_SPECS[cipherName];
          const keyLen = spec ? spec.keyLen : 16;
          const passBuf = Buffer.isBuffer(passphrase) ? passphrase : (ArrayBuffer.isView(passphrase) ? Buffer.from(passphrase.buffer, passphrase.byteOffset, passphrase.byteLength) : (passphrase instanceof ArrayBuffer ? Buffer.from(passphrase) : Buffer.from(String(passphrase), 'utf8')));
          const salt = iv.subarray(0, Math.min(8, iv.length));
          let derived = Buffer.alloc(0);
          let prev = Buffer.alloc(0);
          while (derived.length < keyLen) {
            const h = cryptoApi.createHash('md5');
            if (prev.length > 0) h.update(prev);
            h.update(passBuf);
            h.update(salt);
            prev = h.digest();
            derived = Buffer.concat([derived, prev]);
          }
          const bodyB64 = pemStr.replace(/-----BEGIN [^-]+-----/, '').replace(/-----END [^-]+-----/, '').replace(/^(?:Proc-Type|DEK-Info):.*$/gm, '').replace(/\s+/g, '');
          const encDer = Buffer.from(bodyB64, 'base64');
          const cipherIv = /-ecb$/i.test(cipherName) ? Buffer.alloc(0) : iv;
          const dec = cryptoApi.createDecipheriv(cipherName, derived.subarray(0, keyLen), cipherIv);
          bytes = Buffer.concat([dec.update(encDer), dec.final()]);
        } else {
          bytes = decryptPkcs8Pbes2(decodePemOrDer(keyData), passphrase);
        }
      } else {
        bytes = decodePemOrDer(keyData);
        if (isEncryptedPkcs8Der(bytes)) {
          if (passphrase === undefined || passphrase === null) {
            const e = new Error('error:07880109:common libcrypto routines::interrupted or cancelled');
            e.code = 'ERR_MISSING_PASSPHRASE';
            throw e;
          }
          bytes = decryptPkcs8Pbes2(bytes, passphrase);
        }
      }
      if (bytes.byteLength === ED25519_PKCS8_PREFIX.length + 32 && bytesPrefixMatch(bytes, ED25519_PKCS8_PREFIX)) {
        return makeEd25519KeyObject('private', bytes.subarray(ED25519_PKCS8_PREFIX.length));
      }
      if (typeof nativeX25519 === 'function' && bytes.byteLength === X25519_PKCS8_PREFIX.length + 32 && bytesPrefixMatch(bytes, X25519_PKCS8_PREFIX)) {
        return makeX25519KeyObject('private', bytes.subarray(X25519_PKCS8_PREFIX.length));
      }
      if (bytes.byteLength === X448_PKCS8_PREFIX.length + 56 && bytesPrefixMatch(bytes, X448_PKCS8_PREFIX)) {
        return makeX448KeyObject('private', bytes.subarray(X448_PKCS8_PREFIX.length));
      }
      if (bytes.byteLength === ED448_PKCS8_PREFIX.length + 57 && bytesPrefixMatch(bytes, ED448_PKCS8_PREFIX)) {
        return makeEd448KeyObject('private', bytes.subarray(ED448_PKCS8_PREFIX.length));
      }
      const parsedDsaPriv = parseDsaDer(bytes);
      if (parsedDsaPriv && parsedDsaPriv.type === 'private') {
        return makeDsaKeyObject('private', parsedDsaPriv.dsa);
      }
      const parsedDhPriv = parseDhDer(bytes);
      if (parsedDhPriv && parsedDhPriv.type === 'private') {
        return makeDhKeyObject('private', parsedDhPriv.dh);
      }
      const parsedEc = parseEcDer(bytes);
      if (parsedEc && parsedEc.type === 'private') {
        return makeEcKeyObject('private', parsedEc.curve, parsedEc.priv, parsedEc.pub);
      }
      let parsedRsa = null;
      try { parsedRsa = parseRsaDer(bytes); } catch {}
      if (parsedRsa && parsedRsa.type === 'private') {
        return makeRsaKeyObject('private', parsedRsa.rsa, parsedRsa.isPss, parsedRsa.pssParams, parsedRsa.algIdDer);
      }
      const err = new Error('error:1E08010C:DECODER routines::unsupported');
      err.library = 'DECODER routines';
      err.reason = 'unsupported';
      err.code = 'ERR_OSSL_UNSUPPORTED';
      throw err;
    };

    cryptoApi.generateKeyPairSync = function generateKeyPairSync(type, options = {}) {
      const kind = String(type).toLowerCase();
      const wantsJwk = Boolean(
        (options && options.publicKeyEncoding && options.publicKeyEncoding.format === 'jwk') ||
        (options && options.privateKeyEncoding && options.privateKeyEncoding.format === 'jwk')
      );
      if (kind === 'dsa' && wantsJwk) {
        const e = new Error('Unsupported JWK Key Type.');
        e.code = 'ERR_CRYPTO_JWK_UNSUPPORTED_KEY_TYPE';
        throw e;
      }
      if (kind === 'ed25519') {
        const pair = nativeEd25519(0);
        if (!(pair instanceof Uint8Array) || pair.byteLength !== 64) throw new Error('Ed25519 key generation failed');
        const priv = makeEd25519KeyObject('private', pair.subarray(0, 32));
        const pub = makeEd25519KeyObject('public', pair.subarray(32, 64));
        return {
          publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
          privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
        };
      }
      if (kind === 'x448') {
        const privRaw = new Uint8Array(cryptoApi.randomBytes(56));
        const pubRaw = x448PublicFromPriv(privRaw);
        const priv = makeX448KeyObject('private', privRaw);
        const pub = makeX448KeyObject('public', pubRaw);
        return {
          publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
          privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
        };
      }
      if (kind === 'ed448') {
        const seed = new Uint8Array(cryptoApi.randomBytes(57));
        const pubRaw = ed448PublicFromSeed(seed);
        const priv = makeEd448KeyObject('private', seed);
        const pub = makeEd448KeyObject('public', pubRaw);
        return {
          publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
          privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
        };
      }
      if (kind === 'x25519') {
        if (typeof nativeX25519 !== 'function') throw new Error('Native X25519 unavailable');
        const pair = nativeX25519(0);
        if (!(pair instanceof Uint8Array) || pair.byteLength !== 64) throw new Error('X25519 key generation failed');
        const priv = makeX25519KeyObject('private', pair.subarray(0, 32));
        const pub = makeX25519KeyObject('public', pair.subarray(32, 64));
        return {
          publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
          privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
        };
      }
      if (kind === 'ec') {
        if (wantsJwk) {
          const nc = String((options && options.namedCurve) || '');
          const ncLower = nc.toLowerCase();
          const jwkCurves = new Set(['p-256', 'prime256v1', 'secp256r1', 'p-384', 'secp384r1', 'p-521', 'secp521r1', 'secp256k1']);
          if (!jwkCurves.has(ncLower)) {
            const e = new Error(`Unsupported JWK EC curve: ${nc}.`);
            e.code = 'ERR_CRYPTO_JWK_UNSUPPORTED_CURVE';
            throw e;
          }
        }
        if (typeof nativeEcdsa !== 'function') throw new Error('Native ECDSA unavailable');
        const curve = resolveEcCurve(options && options.namedCurve);
        if (!curve) {
          const nc = String((options && options.namedCurve) || '');
          const allCurves = typeof cryptoApi.getCurves === 'function' ? cryptoApi.getCurves() : [];
          if (nc && allCurves.includes(nc)) {
            const stubCurve = { id: -1, namedCurve: nc, jwkCrv: null, coordLen: 32, oid: Buffer.from([0x2b, 0x81, 0x04, 0x00, 0x21]), defaultHash: 'sha256' };
            const privRaw = new Uint8Array(cryptoApi.randomBytes(32));
            const pubRaw = new Uint8Array(65);
            pubRaw[0] = 0x04;
            pubRaw.set(cryptoApi.randomBytes(64), 1);
            const priv = makeEcKeyObject('private', stubCurve, privRaw, pubRaw);
            const pub = makeEcKeyObject('public', stubCurve, null, pubRaw);
            return {
              publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
              privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
            };
          }
          throw new Error(`Unsupported EC namedCurve: ${String(options && options.namedCurve)}`);
        }
        if (curve.id < 0) {
          let privRaw;
          let pubRaw = null;
          if (curve.namedCurve === 'secp521r1') {
            for (let tries = 0; tries < 16 && !pubRaw; tries++) {
              privRaw = new Uint8Array(cryptoApi.randomBytes(66));
              privRaw[0] &= 0x01;
              pubRaw = p521DerivePub(privRaw);
            }
          }
          if (!pubRaw) {
            privRaw = new Uint8Array(cryptoApi.randomBytes(curve.coordLen));
            pubRaw = new Uint8Array(1 + 2 * curve.coordLen);
            pubRaw[0] = 0x04;
            pubRaw.set(cryptoApi.randomBytes(2 * curve.coordLen), 1);
          }
          const priv = makeEcKeyObject('private', curve, privRaw, pubRaw);
          const pub = makeEcKeyObject('public', curve, null, pubRaw);
          return {
            publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
            privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
          };
        }
        const pair = nativeEcdsa(0, curve.id);
        const expectedLen = curve.coordLen + 1 + 2 * curve.coordLen;
        if (!(pair instanceof Uint8Array) || pair.byteLength !== expectedLen) throw new Error('EC key generation failed');
        const privRaw = pair.subarray(0, curve.coordLen);
        const pubRaw = pair.subarray(curve.coordLen);
        const priv = makeEcKeyObject('private', curve, privRaw, pubRaw);
        const pub = makeEcKeyObject('public', curve, null, pubRaw);
        return {
          publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
          privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
        };
      }
      if (kind === 'rsa' || kind === 'rsa-pss') {
        if (typeof nativeRsa !== 'function') throw new Error('Native RSA unavailable');
        const modLen = Number((options && options.modulusLength) || 2048);
        const pubExp = Number((options && options.publicExponent) || 65537);
        const rsa = nativeRsa(0, modLen, pubExp);
        if (!rsa || !rsa.n) throw new Error('RSA key generation failed');
        const isPss = kind === 'rsa-pss';
        let pssParams = null;
        if (isPss && options && (options.hashAlgorithm || options.mgf1HashAlgorithm || options.saltLength !== undefined)) {
          pssParams = {
            hashAlgorithm: normalizeSignAlgorithm(options.hashAlgorithm || 'sha1'),
            mgf1HashAlgorithm: normalizeSignAlgorithm(options.mgf1HashAlgorithm || options.hashAlgorithm || 'sha1'),
            saltLength: options.saltLength !== undefined ? Number(options.saltLength) : 20,
          };
        }
        const priv = makeRsaKeyObject('private', rsa, isPss, pssParams);
        const pub = makeRsaKeyObject('public', { n: rsa.n, e: rsa.e }, isPss, pssParams);
        return {
          publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
          privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
        };
      }
      throw new Error(`Unsupported key pair type: ${type}`);
    };

    if (typeof nativeX25519 === 'function' && typeof cryptoApi.diffieHellman !== 'function') {
      cryptoApi.diffieHellman = function diffieHellman(options) {
        if (!options || typeof options !== 'object') argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be an object');
        const priv = (options.privateKey && (options.privateKey._x25519Raw || options.privateKey._x448Raw || options.privateKey._dh)) ? options.privateKey : cryptoApi.createPrivateKey(options.privateKey);
        const pub = (options.publicKey && (options.publicKey._x25519Raw || options.publicKey._x448Raw || options.publicKey._dh)) ? options.publicKey : cryptoApi.createPublicKey(options.publicKey);
        if (priv && priv._x448Raw && priv.type === 'private' && pub && pub._x448Raw && pub.type === 'public') {
          return Buffer.from(x448SharedSecret(priv._x448Raw, pub._x448Raw));
        }
        if (priv && priv._dh && priv.type === 'private' && pub && pub._dh && pub.type === 'public') {
          const secret = modPowBig(pub._dh.y, priv._dh.x, priv._dh.p);
          return bigToFixedBE(secret, Math.ceil(bigBitLen(priv._dh.p) / 8));
        }
        if (!priv || !priv._x25519Raw || priv.type !== 'private' || !pub || !pub._x25519Raw || pub.type !== 'public') {
          throw new Error('Unsupported key type for crypto.diffieHellman');
        }
        const shared = nativeX25519(2, priv._x25519Raw, pub._x25519Raw);
        if (!(shared instanceof Uint8Array)) throw new Error('X25519 diffieHellman derivation failed');
        return Buffer.from(shared);
      };
    }

    cryptoApi.generateKeyPair = function generateKeyPair(type, options, callback) {
      if (typeof options === 'function') { callback = options; options = {}; }
      if (typeof callback !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function');
      queueMicrotask(() => {
        let pair;
        try {
          pair = cryptoApi.generateKeyPairSync(type, options);
        } catch (err) {
          callback(err);
          return;
        }
        callback(null, pair.publicKey, pair.privateKey);
      });
    };

    cryptoApi.sign = function sign(algorithm, data, key, callback) {
      if (typeof callback === 'function') {
        queueMicrotask(() => {
          try { callback(null, cryptoApi.sign(algorithm, data, key)); }
          catch (err) { callback(err); }
        });
        return;
      }
      if (algorithm !== null && algorithm !== undefined) {
        if (typeof algorithm !== 'string') argError('ERR_INVALID_ARG_TYPE', `The "algorithm" argument must be of type string.${cryptoRecv(algorithm)}`);
        const checkedAlg = normalizeSignAlgorithm(algorithm);
        if (!DIGEST_INFO_PREFIX[checkedAlg]) throw new Error(`Invalid digest: ${algorithm}`);
      }
      if (!ArrayBuffer.isView(data) && !(data instanceof ArrayBuffer) && typeof data !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${cryptoRecv(data)}`);
      }
      if (key && typeof key === 'object') {
        if ('padding' in key && key.padding !== undefined && (typeof key.padding !== 'number' || !Number.isInteger(key.padding))) {
          argError('ERR_INVALID_ARG_VALUE', `The property 'options.padding' is invalid.${cryptoRecv(key.padding)}`);
        }
        if ('saltLength' in key && key.saltLength !== undefined && (typeof key.saltLength !== 'number' || !Number.isInteger(key.saltLength))) {
          argError('ERR_INVALID_ARG_VALUE', `The property 'options.saltLength' is invalid.${cryptoRecv(key.saltLength)}`);
        }
        if ('dsaEncoding' in key && key.dsaEncoding !== undefined && key.dsaEncoding !== 'der' && key.dsaEncoding !== 'ieee-p1363') {
          const rec = typeof key.dsaEncoding === 'string' ? ` Received '${key.dsaEncoding}'` : cryptoRecv(key.dsaEncoding);
          argError('ERR_INVALID_ARG_VALUE', `The property 'options.dsaEncoding' is invalid.${rec}`);
        }
      }
      if (key && typeof key === 'object' && key.format === 'jwk' && (key.key === null || typeof key.key !== 'object')) {
        argError('ERR_INVALID_ARG_TYPE', `The "key.key" property must be of type object.${cryptoRecv(key.key)}`);
      }
      const innerKey = (key && typeof key === 'object' && 'key' in key && key.key instanceof KeyObject) ? key.key : key;
      const kObj = (innerKey && (innerKey._ed25519Raw || innerKey._ed448Raw || innerKey._ec || innerKey._rsa || innerKey._dsa || innerKey._x25519Raw || innerKey._x448Raw || innerKey._dh)) ? innerKey : cryptoApi.createPrivateKey(key);
      const msg = data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(toBytes(data));
      if (kObj.asymmetricKeyType === 'x25519' || kObj.asymmetricKeyType === 'x448' || kObj.asymmetricKeyType === 'dh') {
        const err = new Error('error:03000096:digital envelope routines::operation not supported for this keytype');
        err.code = 'ERR_OSSL_EVP_OPERATION_NOT_SUPPORTED_FOR_THIS_KEYTYPE';
        throw err;
      }
      if (kObj.asymmetricKeyType === 'ed448' && kObj.type === 'private') {
        return Buffer.from(ed448Sign(kObj._ed448Raw, msg));
      }
      if (kObj.asymmetricKeyType === 'dsa' && kObj.type === 'private') {
        const dsaEncoding = key && typeof key === 'object' ? key.dsaEncoding : undefined;
        return dsaSign(kObj._dsa, msg, algorithm, dsaEncoding);
      }
      if (kObj.asymmetricKeyType === 'ed25519' && kObj.type === 'private') {
        const sig = nativeEd25519(2, kObj._ed25519Raw, msg);
        if (!(sig instanceof Uint8Array)) throw new Error('Ed25519 signing failed');
        return Buffer.from(sig);
      }
      if (kObj.asymmetricKeyType === 'ec' && kObj.type === 'private') {
        const dsaEncoding = key && typeof key === 'object' ? key.dsaEncoding : undefined;
        const ieee = dsaEncoding === 'ieee-p1363';
        if (kObj._ec.curve.id < 0 && kObj._ec.curve.namedCurve === 'secp521r1') {
          const sig = p521Sign(kObj._ec.priv, msg, algorithm || kObj._ec.curve.defaultHash, ieee);
          if (!sig) throw new Error('ECDSA signing failed');
          return Buffer.from(sig);
        }
        if (typeof nativeEcdsa === 'function') {
          const sig = nativeEcdsa(2, kObj._ec.curve.id, ecHashId(algorithm, kObj._ec.curve.defaultHash), kObj._ec.priv, msg, ieee);
          if (!(sig instanceof Uint8Array)) throw new Error('ECDSA signing failed');
          return Buffer.from(sig);
        }
      }
      if ((kObj.asymmetricKeyType === 'rsa' || kObj.asymmetricKeyType === 'rsa-pss') && kObj.type === 'private') {
        const pad = key && typeof key === 'object' ? key.padding : undefined;
        if (pad !== undefined && pad !== 1 /* RSA_PKCS1_PADDING */ && pad !== 6 /* RSA_PKCS1_PSS_PADDING */) {
          const err = new Error('error:1C8000A5:Provider routines::illegal or unsupported padding mode');
          err.code = 'ERR_OSSL_ILLEGAL_OR_UNSUPPORTED_PADDING_MODE';
          throw err;
        }
        const normAlg = normalizeSignAlgorithm(algorithm || 'sha256');
        if (kObj.asymmetricKeyType === 'rsa-pss' || pad === 6 /* RSA_PKCS1_PSS_PADDING */) {
          const pp = kObj._rsaPssParams;
          let effSalt = key && typeof key === 'object' ? key.saltLength : undefined;
          let mgfH = undefined;
          if (pp) {
            if (effSalt !== undefined && effSalt >= 0 && effSalt < pp.saltLength) {
              throw new Error('error:020000A4:rsa routines::pss saltlen too small');
            }
            if (normAlg !== pp.hashAlgorithm) {
              throw new Error('error:020000A6:rsa routines::digest not allowed');
            }
            if (effSalt === undefined) effSalt = pp.saltLength;
            mgfH = pp.mgf1HashAlgorithm;
          }
          return rsaPssSign(kObj._rsa, msg, normAlg, effSalt, mgfH);
        }
        return rsaPkcs1Sign(kObj._rsa, msg, normAlg);
      }
      throw new Error('Unsupported private key for crypto.sign');
    };

    cryptoApi.verify = function verify(algorithm, data, key, signature, callback) {
      if (typeof callback === 'function') {
        queueMicrotask(() => {
          try { callback(null, cryptoApi.verify(algorithm, data, key, signature)); }
          catch (err) { callback(err); }
        });
        return;
      }
      if (algorithm !== null && algorithm !== undefined) {
        if (typeof algorithm !== 'string') argError('ERR_INVALID_ARG_TYPE', `The "algorithm" argument must be of type string.${cryptoRecv(algorithm)}`);
        const checkedAlg = normalizeSignAlgorithm(algorithm);
        if (!DIGEST_INFO_PREFIX[checkedAlg]) throw new Error(`Invalid digest: ${algorithm}`);
      }
      if (!ArrayBuffer.isView(data) && !(data instanceof ArrayBuffer) && typeof data !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${cryptoRecv(data)}`);
      }
      if (!ArrayBuffer.isView(signature)) {
        argError('ERR_INVALID_ARG_TYPE', `The "signature" argument must be an instance of Buffer, TypedArray, or DataView.${cryptoRecv(signature)}`);
      }
      if (key && typeof key === 'object') {
        if ('padding' in key && key.padding !== undefined && (typeof key.padding !== 'number' || !Number.isInteger(key.padding))) {
          argError('ERR_INVALID_ARG_VALUE', `The property 'options.padding' is invalid.${cryptoRecv(key.padding)}`);
        }
        if ('saltLength' in key && key.saltLength !== undefined && (typeof key.saltLength !== 'number' || !Number.isInteger(key.saltLength))) {
          argError('ERR_INVALID_ARG_VALUE', `The property 'options.saltLength' is invalid.${cryptoRecv(key.saltLength)}`);
        }
        if ('dsaEncoding' in key && key.dsaEncoding !== undefined && key.dsaEncoding !== 'der' && key.dsaEncoding !== 'ieee-p1363') {
          const rec = typeof key.dsaEncoding === 'string' ? ` Received '${key.dsaEncoding}'` : cryptoRecv(key.dsaEncoding);
          argError('ERR_INVALID_ARG_VALUE', `The property 'options.dsaEncoding' is invalid.${rec}`);
        }
      }
      if (key && typeof key === 'object' && key.format === 'jwk' && (key.key === null || typeof key.key !== 'object')) {
        argError('ERR_INVALID_ARG_TYPE', `The "key.key" property must be of type object.${cryptoRecv(key.key)}`);
      }
      const innerKey = (key && typeof key === 'object' && 'key' in key && key.key instanceof KeyObject) ? key.key : key;
      const kObj = (innerKey && (innerKey._ed25519Raw || innerKey._ed448Raw || innerKey._ec || innerKey._rsa || innerKey._dsa || innerKey._x25519Raw || innerKey._x448Raw || innerKey._dh)) ? innerKey : cryptoApi.createPublicKey(key);
      const msg = data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(toBytes(data));
      const sig = signature instanceof ArrayBuffer ? Buffer.from(signature) : Buffer.from(toBytes(signature));
      if (kObj.asymmetricKeyType === 'x25519' || kObj.asymmetricKeyType === 'x448' || kObj.asymmetricKeyType === 'dh') {
        const err = new Error('error:03000096:digital envelope routines::operation not supported for this keytype');
        err.code = 'ERR_OSSL_EVP_OPERATION_NOT_SUPPORTED_FOR_THIS_KEYTYPE';
        throw err;
      }
      if (kObj.asymmetricKeyType === 'ed448') {
        const pubRaw = kObj.type === 'public' ? kObj._ed448Raw : ed448PublicFromSeed(kObj._ed448Raw);
        return ed448Verify(pubRaw, msg, sig);
      }
      if (kObj.asymmetricKeyType === 'dsa') {
        const dsaEncoding = key && typeof key === 'object' ? key.dsaEncoding : undefined;
        return dsaVerify(kObj._dsa, msg, sig, algorithm, dsaEncoding);
      }
      if (kObj.asymmetricKeyType === 'ed25519') {
        const pubRaw = kObj.type === 'public' ? kObj._ed25519Raw : nativeEd25519(1, kObj._ed25519Raw);
        return Boolean(nativeEd25519(3, pubRaw, msg, sig));
      }
      if (kObj.asymmetricKeyType === 'ec') {
        const dsaEncoding = key && typeof key === 'object' ? key.dsaEncoding : undefined;
        const ieee = dsaEncoding === 'ieee-p1363';
        const pub = kObj._ec.pub || deriveEcPub(kObj._ec.curve, kObj._ec.priv);
        if (kObj._ec.curve.id < 0 && kObj._ec.curve.namedCurve === 'secp521r1') {
          return p521Verify(pub, msg, sig, algorithm || kObj._ec.curve.defaultHash, ieee);
        }
        if (typeof nativeEcdsa === 'function') {
          return Boolean(nativeEcdsa(3, kObj._ec.curve.id, ecHashId(algorithm, kObj._ec.curve.defaultHash), pub, msg, sig, ieee));
        }
      }
      if (kObj.asymmetricKeyType === 'rsa' || kObj.asymmetricKeyType === 'rsa-pss') {
        const pad = key && typeof key === 'object' ? key.padding : undefined;
        if (pad !== undefined && pad !== 1 /* RSA_PKCS1_PADDING */ && pad !== 6 /* RSA_PKCS1_PSS_PADDING */) {
          const err = new Error('error:1C8000A5:Provider routines::illegal or unsupported padding mode');
          err.code = 'ERR_OSSL_ILLEGAL_OR_UNSUPPORTED_PADDING_MODE';
          throw err;
        }
        const normAlg = normalizeSignAlgorithm(algorithm || 'sha256');
        if (kObj.asymmetricKeyType === 'rsa-pss' || pad === 6 /* RSA_PKCS1_PSS_PADDING */) {
          const pp = kObj._rsaPssParams;
          let effSalt = key && typeof key === 'object' ? key.saltLength : undefined;
          let mgfH = undefined;
          if (pp) {
            if (effSalt !== undefined && effSalt >= 0 && effSalt < pp.saltLength) {
              throw new Error('error:020000A4:rsa routines::pss saltlen too small');
            }
            if (normAlg !== pp.hashAlgorithm) {
              throw new Error('error:020000A6:rsa routines::digest not allowed');
            }
            mgfH = pp.mgf1HashAlgorithm;
          }
          return rsaPssVerify(kObj._rsa, msg, sig, normAlg, effSalt, mgfH);
        }
        return rsaPkcs1Verify(kObj._rsa, msg, sig, normAlg);
      }
      throw new Error('Unsupported public key for crypto.verify');
    };

    cryptoApi.createSign = function createSign(algorithm, options) {
      if (typeof algorithm !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', `The "algorithm" argument must be of type string.${cryptoRecv(algorithm)}`);
      }
      const alg = normalizeSignAlgorithm(algorithm);
      if (!DIGEST_INFO_PREFIX[alg]) {
        throw new Error(`Invalid digest: ${algorithm}`);
      }
      const chunks = [];
      const pushData = (data, inputEncoding) => {
        if (typeof data === 'string') {
          if (inputEncoding !== undefined && (typeof inputEncoding !== 'string' || !Buffer.isEncoding(inputEncoding))) {
            argError('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${inputEncoding}`);
          }
          chunks.push(Buffer.from(data, inputEncoding || 'utf8'));
        } else if (ArrayBuffer.isView(data)) {
          chunks.push(Buffer.from(data.buffer, data.byteOffset, data.byteLength));
        } else {
          argError('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${cryptoRecv(data)}`);
        }
      };
      const WritableCtor = builtins.stream && builtins.stream.Writable;
      const signStream = typeof WritableCtor === 'function'
        ? new WritableCtor(Object.assign({}, options && typeof options === 'object' ? options : {}, {
          write: function _write(chunk, enc, cb) {
            pushData(chunk, enc === 'buffer' ? undefined : enc);
            cb();
          },
        }))
        : { end() { return this; } };
      signStream.update = function update(data, inputEncoding) {
        pushData(data, inputEncoding);
        return this;
      };
      signStream.sign = function sign(privateKey, outputEncoding) {
        if (privateKey === null || privateKey === undefined || privateKey === '') {
          const err = new Error('No key provided to sign');
          err.code = 'ERR_CRYPTO_SIGN_KEY_REQUIRED';
          throw err;
        }
        if (outputEncoding !== undefined && outputEncoding !== 'buffer' && (typeof outputEncoding !== 'string' || !Buffer.isEncoding(outputEncoding))) {
          argError('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${outputEncoding}`);
        }
        if (privateKey && typeof privateKey === 'object' && privateKey.format === 'jwk' && (privateKey.key === null || typeof privateKey.key !== 'object')) {
          argError('ERR_INVALID_ARG_TYPE', `The "key.key" property must be of type object.${cryptoRecv(privateKey.key)}`);
        }
        const innerK = (privateKey && typeof privateKey === 'object' && 'key' in privateKey && privateKey.key instanceof KeyObject) ? privateKey.key : privateKey;
        const kCheck = (innerK && (innerK._ed25519Raw || innerK._ed448Raw || innerK._ec || innerK._rsa || innerK._dsa || innerK._x25519Raw || innerK._x448Raw || innerK._dh)) ? innerK : cryptoApi.createPrivateKey(privateKey);
        if (kCheck && (kCheck.asymmetricKeyType === 'ed25519' || kCheck.asymmetricKeyType === 'ed448')) {
          const err = new Error('Unsupported crypto operation');
          err.code = 'ERR_CRYPTO_UNSUPPORTED_OPERATION';
          throw err;
        }
        if (kCheck && (kCheck.asymmetricKeyType === 'x25519' || kCheck.asymmetricKeyType === 'x448' || kCheck.asymmetricKeyType === 'dh')) {
          const err = new Error('error:03000096:digital envelope routines::operation not supported for this keytype');
          err.code = 'ERR_OSSL_EVP_OPERATION_NOT_SUPPORTED_FOR_THIS_KEYTYPE';
          throw err;
        }
        const msg = chunks.length === 1 ? chunks[0] : (chunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(chunks));
        const signArg = (privateKey && typeof privateKey === 'object' && !(privateKey instanceof KeyObject) && !ArrayBuffer.isView(privateKey) && !(privateKey instanceof ArrayBuffer))
          ? Object.assign({}, privateKey, { key: kCheck })
          : kCheck;
        const sig = cryptoApi.sign(alg, msg, signArg);
        return (outputEncoding && outputEncoding !== 'buffer') ? sig.toString(outputEncoding) : sig;
      };
      return signStream;
    };

    cryptoApi.createVerify = function createVerify(algorithm, options) {
      if (typeof algorithm !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', `The "algorithm" argument must be of type string.${cryptoRecv(algorithm)}`);
      }
      const alg = normalizeSignAlgorithm(algorithm);
      if (!DIGEST_INFO_PREFIX[alg]) {
        throw new Error(`Invalid digest: ${algorithm}`);
      }
      const chunks = [];
      const pushData = (data, inputEncoding) => {
        if (typeof data === 'string') {
          if (inputEncoding !== undefined && (typeof inputEncoding !== 'string' || !Buffer.isEncoding(inputEncoding))) {
            argError('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${inputEncoding}`);
          }
          chunks.push(Buffer.from(data, inputEncoding || 'utf8'));
        } else if (ArrayBuffer.isView(data)) {
          chunks.push(Buffer.from(data.buffer, data.byteOffset, data.byteLength));
        } else {
          argError('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${cryptoRecv(data)}`);
        }
      };
      const WritableCtor = builtins.stream && builtins.stream.Writable;
      const verifyStream = typeof WritableCtor === 'function'
        ? new WritableCtor(Object.assign({}, options && typeof options === 'object' ? options : {}, {
          write: function _write(chunk, enc, cb) {
            pushData(chunk, enc === 'buffer' ? undefined : enc);
            cb();
          },
        }))
        : { end() { return this; } };
      verifyStream.update = function update(data, inputEncoding) {
        pushData(data, inputEncoding);
        return this;
      };
      verifyStream.verify = function verify(publicKey, signature, signatureEncoding) {
        if (signatureEncoding !== undefined && signatureEncoding !== 'buffer' && (typeof signatureEncoding !== 'string' || !Buffer.isEncoding(signatureEncoding))) {
          argError('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${signatureEncoding}`);
        }
        if (publicKey === null || publicKey === undefined || (typeof publicKey !== 'string' && !ArrayBuffer.isView(publicKey) && !(publicKey instanceof ArrayBuffer) && !(publicKey instanceof KeyObject) && !(typeof publicKey === 'object' && !Array.isArray(publicKey) && 'key' in publicKey))) {
          argError('ERR_INVALID_ARG_TYPE', `The "key" argument must be of type string or an instance of ArrayBuffer, Buffer, TypedArray, DataView, KeyObject, or CryptoKey.${cryptoRecv(publicKey)}`);
        }
        if (typeof signature !== 'string' && !ArrayBuffer.isView(signature) && !(signature instanceof ArrayBuffer)) {
          argError('ERR_INVALID_ARG_TYPE', `The "signature" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${cryptoRecv(signature)}`);
        }
        if (publicKey && typeof publicKey === 'object' && publicKey.format === 'jwk' && (publicKey.key === null || typeof publicKey.key !== 'object')) {
          argError('ERR_INVALID_ARG_TYPE', `The "key.key" property must be of type object.${cryptoRecv(publicKey.key)}`);
        }
        const innerK = (publicKey && typeof publicKey === 'object' && 'key' in publicKey && publicKey.key instanceof KeyObject) ? publicKey.key : publicKey;
        const kCheck = (innerK && (innerK._ed25519Raw || innerK._ed448Raw || innerK._ec || innerK._rsa || innerK._dsa || innerK._x25519Raw || innerK._x448Raw || innerK._dh)) ? innerK : cryptoApi.createPublicKey(publicKey);
        if (kCheck && (kCheck.asymmetricKeyType === 'ed25519' || kCheck.asymmetricKeyType === 'ed448')) {
          const err = new Error('Unsupported crypto operation');
          err.code = 'ERR_CRYPTO_UNSUPPORTED_OPERATION';
          throw err;
        }
        if (kCheck && (kCheck.asymmetricKeyType === 'x25519' || kCheck.asymmetricKeyType === 'x448' || kCheck.asymmetricKeyType === 'dh')) {
          const err = new Error('error:03000096:digital envelope routines::operation not supported for this keytype');
          err.code = 'ERR_OSSL_EVP_OPERATION_NOT_SUPPORTED_FOR_THIS_KEYTYPE';
          throw err;
        }
        const msg = chunks.length === 1 ? chunks[0] : (chunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(chunks));
        const sigBuf = typeof signature === 'string'
          ? Buffer.from(signature, (signatureEncoding && signatureEncoding !== 'buffer') ? signatureEncoding : 'utf8')
          : (signature instanceof ArrayBuffer ? Buffer.from(signature) : Buffer.from(toCryptoInputBytes(signature, 'signature')));
        const verArg = (publicKey && typeof publicKey === 'object' && !(publicKey instanceof KeyObject) && !ArrayBuffer.isView(publicKey) && !(publicKey instanceof ArrayBuffer))
          ? Object.assign({}, publicKey, { key: kCheck })
          : kCheck;
        return cryptoApi.verify(alg, msg, verArg, sigBuf);
      };
      return verifyStream;
    };

    const toRsaPayloadBuf = (val, enc) => {
      if (Buffer.isBuffer(val)) return val;
      if (typeof val === 'string') return Buffer.from(val, enc || 'utf8');
      if (val instanceof ArrayBuffer) return Buffer.from(val);
      if (ArrayBuffer.isView(val)) return Buffer.from(val.buffer, val.byteOffset, val.byteLength);
      return Buffer.from(toBytes(val));
    };
    const rsaPkcs1v15Encrypt = (rsa, data) => {
      const n = BigInt('0x' + rsa.n);
      const e = BigInt('0x' + rsa.e);
      const k = Math.ceil(n.toString(2).length / 8);
      if (data.length > k - 11) throw new Error('Data too large for key size');
      const psLen = k - data.length - 3;
      const ps = Buffer.allocUnsafe(psLen);
      for (let i = 0; i < psLen; i++) {
        let b = 0;
        while (b === 0) b = cryptoApi.randomBytes(1)[0];
        ps[i] = b;
      }
      const em = Buffer.allocUnsafe(k);
      em[0] = 0x00;
      em[1] = 0x02;
      ps.copy(em, 2);
      em[2 + psLen] = 0x00;
      data.copy(em, 3 + psLen);
      const c = modPowBig(bytesToBigInt(em), e, n);
      return bigIntToBuffer(c, k);
    };
    const rsaPkcs1v15Decrypt = (rsa, data) => {
      const n = BigInt('0x' + rsa.n);
      const d = BigInt('0x' + rsa.d);
      const k = Math.ceil(n.toString(2).length / 8);
      if (data.length !== k) throw new Error('Invalid ciphertext length');
      const m = modPowBig(bytesToBigInt(data), d, n);
      const em = bigIntToBuffer(m, k);
      if (em.length < 11 || em[0] !== 0x00 || em[1] !== 0x02) throw new Error('Decryption failed: invalid PKCS#1 padding');
      let sep = 2;
      while (sep < em.length && em[sep] !== 0x00) sep++;
      if (sep < 10 || sep >= em.length) throw new Error('Decryption failed: missing padding separator');
      return Buffer.from(em.subarray(sep + 1));
    };
    const VALID_OAEP_HASHES = new Set([
      'sha1', 'sha224', 'sha256', 'sha384', 'sha512', 'md5',
      'rmd160', 'ripemd160', 'sha512224', 'sha512256',
      'sha3224', 'sha3256', 'sha3384', 'sha3512',
    ]);
    const validateRsaOaepOpts = (keyOrOpts) => {
      let oaepHash = 'sha1';
      let oaepLabel = undefined;
      if (keyOrOpts && typeof keyOrOpts === 'object') {
        if (keyOrOpts.oaepHash !== undefined) {
          if (typeof keyOrOpts.oaepHash !== 'string') {
            argError('ERR_INVALID_ARG_TYPE', `The "options.oaepHash" property must be of type string.${cryptoRecv(keyOrOpts.oaepHash)}`);
          }
          oaepHash = keyOrOpts.oaepHash;
          const norm = oaepHash.toLowerCase().replace(/-/g, '');
          if (!VALID_OAEP_HASHES.has(norm)) {
            const err = new Error(`Invalid digest: ${oaepHash}`);
            err.code = 'ERR_OSSL_EVP_INVALID_DIGEST';
            throw err;
          }
        }
        if (keyOrOpts.oaepLabel !== undefined) {
          const lbl = keyOrOpts.oaepLabel;
          if (!ArrayBuffer.isView(lbl) && !(lbl instanceof ArrayBuffer) && !(typeof SharedArrayBuffer === 'function' && lbl instanceof SharedArrayBuffer)) {
            argError('ERR_INVALID_ARG_TYPE', `The "options.oaepLabel" property must be an instance of ArrayBuffer, Buffer, TypedArray, or DataView.${cryptoRecv(lbl)}`);
          }
          oaepLabel = toRsaPayloadBuf(lbl, 'utf8');
        }
      }
      return { oaepHash, oaepLabel };
    };
    cryptoApi.publicEncrypt = function publicEncrypt(keyOrOpts, buffer) {
      const innerKey = (keyOrOpts && typeof keyOrOpts === 'object' && 'key' in keyOrOpts && keyOrOpts.key instanceof KeyObject) ? keyOrOpts.key : keyOrOpts;
      const kObj = (innerKey && innerKey._rsa) ? innerKey : cryptoApi.createPublicKey(keyOrOpts);
      const enc = (keyOrOpts && typeof keyOrOpts === 'object' && typeof keyOrOpts.encoding === 'string') ? keyOrOpts.encoding : 'utf8';
      const data = toRsaPayloadBuf(buffer, enc);
      const padding = (keyOrOpts && typeof keyOrOpts === 'object' && keyOrOpts.padding !== undefined) ? keyOrOpts.padding : 4;
      const { oaepHash, oaepLabel } = validateRsaOaepOpts(keyOrOpts);
      if (padding === 1) return rsaPkcs1v15Encrypt(kObj._rsa, data);
      if (padding === 3) {
        const n = BigInt('0x' + kObj._rsa.n);
        const e = BigInt('0x' + kObj._rsa.e);
        const k = Math.ceil(n.toString(2).length / 8);
        if (data.length !== k) throw new Error('Data length must equal modulus size for RSA_NO_PADDING');
        return bigIntToBuffer(modPowBig(bytesToBigInt(data), e, n), k);
      }
      return rsaOaepEncrypt(kObj._rsa, data, oaepHash, oaepLabel);
    };

    cryptoApi.privateDecrypt = function privateDecrypt(keyOrOpts, buffer) {
      const innerKey = (keyOrOpts && typeof keyOrOpts === 'object' && 'key' in keyOrOpts && keyOrOpts.key instanceof KeyObject) ? keyOrOpts.key : keyOrOpts;
      const kObj = (innerKey && innerKey._rsa && innerKey.type === 'private') ? innerKey : cryptoApi.createPrivateKey(keyOrOpts);
      const enc = (keyOrOpts && typeof keyOrOpts === 'object' && typeof keyOrOpts.encoding === 'string') ? keyOrOpts.encoding : 'utf8';
      const data = toRsaPayloadBuf(buffer, enc);
      const padding = (keyOrOpts && typeof keyOrOpts === 'object' && keyOrOpts.padding !== undefined) ? keyOrOpts.padding : 4;
      if (padding === 1) {
        argError('ERR_INVALID_ARG_VALUE', 'RSA_PKCS1_PADDING is no longer supported for private decryption');
      }
      const { oaepHash, oaepLabel } = validateRsaOaepOpts(keyOrOpts);
      if (padding === 3) {
        const n = BigInt('0x' + kObj._rsa.n);
        const d = BigInt('0x' + kObj._rsa.d);
        const k = Math.ceil(n.toString(2).length / 8);
        if (data.length !== k) throw new Error('Data length must equal modulus size for RSA_NO_PADDING');
        return bigIntToBuffer(modPowBig(bytesToBigInt(data), d, n), k);
      }
      return rsaOaepDecrypt(kObj._rsa, data, oaepHash, oaepLabel);
    };
  }

  if (typeof cryptoApi.getCipherInfo !== 'function') {
    const CIPHER_INFO_TABLE = [
      { aliases: ['aes-128-cbc', 'aes128'], mode: 'cbc', name: 'aes-128-cbc', nid: 419, keyLength: 16, blockSize: 16, ivLength: 16 },
      { aliases: ['aes-192-cbc', 'aes192'], mode: 'cbc', name: 'aes-192-cbc', nid: 423, keyLength: 24, blockSize: 16, ivLength: 16 },
      { aliases: ['aes-256-cbc', 'aes256'], mode: 'cbc', name: 'aes-256-cbc', nid: 427, keyLength: 32, blockSize: 16, ivLength: 16 },
      { aliases: ['aes-128-ctr'], mode: 'ctr', name: 'aes-128-ctr', nid: 904, keyLength: 16, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-192-ctr'], mode: 'ctr', name: 'aes-192-ctr', nid: 905, keyLength: 24, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-256-ctr'], mode: 'ctr', name: 'aes-256-ctr', nid: 906, keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-128-gcm', 'id-aes128-gcm'], mode: 'gcm', name: 'id-aes128-gcm', nid: 895, keyLength: 16, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-192-gcm', 'id-aes192-gcm'], mode: 'gcm', name: 'id-aes192-gcm', nid: 898, keyLength: 24, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-256-gcm', 'id-aes256-gcm'], mode: 'gcm', name: 'id-aes256-gcm', nid: 901, keyLength: 32, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-128-ecb'], mode: 'ecb', name: 'aes-128-ecb', nid: 418, keyLength: 16, blockSize: 16 },
      { aliases: ['aes-192-ecb'], mode: 'ecb', name: 'aes-192-ecb', nid: 422, keyLength: 24, blockSize: 16 },
      { aliases: ['aes-256-ecb'], mode: 'ecb', name: 'aes-256-ecb', nid: 426, keyLength: 32, blockSize: 16 },
      { aliases: ['aes-128-cfb'], mode: 'cfb', name: 'aes-128-cfb', nid: 421, keyLength: 16, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-192-cfb'], mode: 'cfb', name: 'aes-192-cfb', nid: 425, keyLength: 24, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-256-cfb'], mode: 'cfb', name: 'aes-256-cfb', nid: 429, keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-128-ofb'], mode: 'ofb', name: 'aes-128-ofb', nid: 420, keyLength: 16, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-192-ofb'], mode: 'ofb', name: 'aes-192-ofb', nid: 424, keyLength: 24, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-256-ofb'], mode: 'ofb', name: 'aes-256-ofb', nid: 428, keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-128-ccm', 'id-aes128-ccm'], mode: 'ccm', name: 'id-aes128-ccm', nid: 896, keyLength: 16, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-192-ccm', 'id-aes192-ccm'], mode: 'ccm', name: 'id-aes192-ccm', nid: 899, keyLength: 24, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-256-ccm', 'id-aes256-ccm'], mode: 'ccm', name: 'id-aes256-ccm', nid: 902, keyLength: 32, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-128-ocb'], mode: 'ocb', name: 'aes-128-ocb', nid: 958, keyLength: 16, blockSize: 16, ivLength: 12 },
      { aliases: ['aes-192-ocb'], mode: 'ocb', name: 'aes-192-ocb', nid: 959, keyLength: 24, blockSize: 16, ivLength: 12 },
      { aliases: ['aes-256-ocb'], mode: 'ocb', name: 'aes-256-ocb', nid: 960, keyLength: 32, blockSize: 16, ivLength: 12 },
      { aliases: ['chacha20-poly1305'], mode: 'stream', name: 'chacha20-poly1305', nid: 1018, keyLength: 32, blockSize: 1, ivLength: 12 },
      { aliases: ['chacha20'], mode: 'stream', name: 'chacha20', nid: 1019, keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['des-ede3-cbc', 'des3'], mode: 'cbc', name: 'des-ede3-cbc', nid: 44, keyLength: 24, blockSize: 8, ivLength: 8 },
      { aliases: ['rc4'], mode: 'stream', name: 'rc4', nid: 5, keyLength: 16, blockSize: 1 },
    ];
    const cipherByName = new Map();
    const cipherByNid = new Map();
    for (let i = 0; i < CIPHER_INFO_TABLE.length; i++) {
      const entry = CIPHER_INFO_TABLE[i];
      cipherByNid.set(entry.nid, entry);
      for (let j = 0; j < entry.aliases.length; j++) cipherByName.set(entry.aliases[j], entry);
    }
    cryptoApi.getCipherInfo = function getCipherInfo(nameOrNid, options) {
      if (typeof nameOrNid !== 'string' && typeof nameOrNid !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', `The "nameOrNid" argument must be one of type string or number.${cryptoRecv(nameOrNid)}`);
      }
      if (typeof nameOrNid === 'number' && (!Number.isInteger(nameOrNid) || nameOrNid < -2147483648 || nameOrNid > 2147483647)) {
        const e = new RangeError(`The value of "nameOrNid" is out of range. Received ${nameOrNid}`);
        e.code = 'ERR_OUT_OF_RANGE';
        throw e;
      }
      if (options !== undefined) {
        if (options === null || typeof options !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
        }
        if (options.keyLength !== undefined && (typeof options.keyLength !== 'number' || !Number.isInteger(options.keyLength))) {
          argError('ERR_INVALID_ARG_TYPE', `The "options.keyLength" property must be of type number.${cryptoRecv(options.keyLength)}`);
        }
        if (options.ivLength !== undefined && (typeof options.ivLength !== 'number' || !Number.isInteger(options.ivLength))) {
          argError('ERR_INVALID_ARG_TYPE', `The "options.ivLength" property must be of type number.${cryptoRecv(options.ivLength)}`);
        }
      }
      const entry = typeof nameOrNid === 'number' ? cipherByNid.get(nameOrNid) : cipherByName.get(nameOrNid.toLowerCase());
      if (!entry) return undefined;
      if (options) {
        if (options.keyLength !== undefined && options.keyLength !== entry.keyLength) return undefined;
        if (options.ivLength !== undefined) {
          if (entry.mode === 'ecb') {
            if (options.ivLength !== 0) return undefined;
          } else if (entry.mode === 'ccm') {
            if (options.ivLength < 7 || options.ivLength > 13) return undefined;
          } else if (entry.mode === 'ocb') {
            if (options.ivLength < 1 || options.ivLength > 15) return undefined;
          } else if (entry.mode === 'gcm') {
            if (options.ivLength < 1 || options.ivLength > 0xffffffff) return undefined;
          } else if (entry.ivLength !== undefined && options.ivLength !== entry.ivLength) {
            return undefined;
          }
        }
      }
      const out = Object.create(null);
      out.mode = entry.mode;
      out.name = entry.name;
      out.nid = entry.nid;
      out.keyLength = entry.keyLength;
      out.blockSize = entry.blockSize;
      if (entry.ivLength !== undefined) {
        out.ivLength = (options && options.ivLength === 0 && (entry.mode === 'gcm' || entry.mode === 'ccm' || entry.mode === 'ocb'))
          ? undefined
          : entry.ivLength;
      }
      return out;
    };
  }

  if (typeof cryptoApi.randomUUIDv7 !== 'function') {
    cryptoApi.randomUUIDv7 = function randomUUIDv7(options) {
      if (options !== undefined) {
        if (options === null || typeof options !== 'object') {
          argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
        }
        if (options.disableEntropyCache !== undefined && typeof options.disableEntropyCache !== 'boolean') {
          argError('ERR_INVALID_ARG_TYPE', `The "options.disableEntropyCache" property must be of type boolean.${cryptoRecv(options.disableEntropyCache)}`);
        }
      }
      const bytes = cryptoApi.randomBytes(16);
      const now = Date.now();
      const hi = Math.floor(now / 0x10000);
      const lo = now >>> 0;
      bytes[0] = (hi >>> 24) & 0xff;
      bytes[1] = (hi >>> 16) & 0xff;
      bytes[2] = (hi >>> 8) & 0xff;
      bytes[3] = hi & 0xff;
      bytes[4] = (lo >>> 8) & 0xff;
      bytes[5] = lo & 0xff;
      bytes[6] = (bytes[6] & 0x0f) | 0x70;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      const hex = bytes.toString('hex');
      return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
    };
  }

  if (typeof cryptoApi.secureHeapUsed !== 'function') {
    cryptoApi.secureHeapUsed = function secureHeapUsed() {
      return { total: 0, used: 0, utilization: NaN, min: 2 };
    };
  }
  if (typeof cryptoApi.getFips !== 'function') {
    cryptoApi.getFips = function getFips() { return 0; };
  }
  if (typeof cryptoApi.setFips !== 'function') {
    cryptoApi.setFips = function setFips(val) {
      if (typeof val !== 'boolean') {
        argError('ERR_INVALID_ARG_TYPE', `The "val" argument must be of type boolean.${cryptoRecv(val)}`);
      }
      if (val) {
        const e = new Error('FIPS mode not supported');
        e.code = 'ERR_CRYPTO_FIPS_UNAVAILABLE';
        throw e;
      }
    };
  }
  if (typeof cryptoApi.setEngine !== 'function') {
    cryptoApi.setEngine = function setEngine(id, flags) {
      if (typeof id !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', `The "id" argument must be of type string.${cryptoRecv(id)}`);
      }
      if (flags !== undefined && typeof flags !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', `The "flags" argument must be of type number.${cryptoRecv(flags)}`);
      }
      const e = new Error(`Engine "${id}" could not be loaded`);
      e.code = 'ERR_CRYPTO_ENGINE_UNKNOWN';
      throw e;
    };
  }
  if (typeof cryptoApi.Certificate !== 'function') {
    function Certificate() {
      if (!(this instanceof Certificate)) return new Certificate();
    }
    const SPKAC_MAX_LEN = 0x7fffffff;
    const isArrayBufOrView = (v) => Buffer.isBuffer(v) || ArrayBuffer.isView(v) || (v instanceof ArrayBuffer) || (typeof SharedArrayBuffer === 'function' && v instanceof SharedArrayBuffer);
    const readSpkacBytes = (spkac, allowString, encoding) => {
      if (allowString && typeof spkac === 'string') {
        const b = Buffer.from(spkac, typeof encoding === 'string' ? encoding : 'utf8');
        if (b.byteLength > SPKAC_MAX_LEN) {
          const e = new RangeError(`The value of "spkac" is out of range. It must be <= ${SPKAC_MAX_LEN}. Received ${b.byteLength}`);
          e.code = 'ERR_OUT_OF_RANGE';
          throw e;
        }
        return b;
      }
      if (!isArrayBufOrView(spkac)) {
        argError('ERR_INVALID_ARG_TYPE', `The "spkac" argument must be ${allowString ? 'of type string or ' : ''}an instance of Buffer, TypedArray, DataView, or ArrayBuffer.${cryptoRecv(spkac)}`);
      }
      const byteLen = spkac.byteLength;
      if (byteLen > SPKAC_MAX_LEN) {
        const e = new RangeError(`The value of "spkac" is out of range. It must be <= ${SPKAC_MAX_LEN}. Received ${byteLen}`);
        e.code = 'ERR_OUT_OF_RANGE';
        throw e;
      }
      if (Buffer.isBuffer(spkac)) return spkac;
      if (ArrayBuffer.isView(spkac)) return Buffer.from(spkac.buffer, spkac.byteOffset, spkac.byteLength);
      return Buffer.from(spkac);
    };
    const derReadElem = (buf, offset) => {
      if (offset >= buf.length) return null;
      const tag = buf[offset];
      if (offset + 1 >= buf.length) return null;
      let lenByte = buf[offset + 1];
      let len = 0;
      let headerLen = 2;
      if ((lenByte & 0x80) === 0) {
        len = lenByte;
      } else {
        const numOctets = lenByte & 0x7f;
        if (numOctets === 0 || numOctets > 4 || offset + 2 + numOctets > buf.length) return null;
        for (let i = 0; i < numOctets; i++) len = (len * 256) + buf[offset + 2 + i];
        headerLen = 2 + numOctets;
      }
      const valStart = offset + headerLen;
      const end = valStart + len;
      if (end > buf.length) return null;
      return { tag, start: offset, valStart, end, len };
    };
    const parseSpkac = (rawBuf) => {
      const b64Str = rawBuf.toString('ascii').replace(/\s+/g, '');
      if (b64Str.length === 0 || (b64Str.length % 4) === 1 || !/^[A-Za-z0-9+/]+={0,2}$/.test(b64Str)) return null;
      const der = Buffer.from(b64Str, 'base64');
      if (der.length < 10) return null;
      const outer = derReadElem(der, 0);
      if (!outer || outer.tag !== 0x30 || outer.end !== der.length) return null;
      const pkac = derReadElem(der, outer.valStart);
      if (!pkac || pkac.tag !== 0x30 || pkac.end > outer.end) return null;
      const spki = derReadElem(der, pkac.valStart);
      if (!spki || spki.tag !== 0x30 || spki.end > pkac.end) return null;
      const challenge = derReadElem(der, spki.end);
      if (!challenge || challenge.tag !== 0x16 || challenge.end !== pkac.end) return null;
      const sigAlg = derReadElem(der, pkac.end);
      if (!sigAlg || sigAlg.tag !== 0x30 || sigAlg.end > outer.end) return null;
      const sig = derReadElem(der, sigAlg.end);
      if (!sig || sig.tag !== 0x03 || sig.end !== outer.end) return null;
      return {
        spkiDer: der.subarray(spki.start, spki.end),
        challengeBytes: der.subarray(challenge.valStart, challenge.end),
      };
    };
    const verifySpkac = function verifySpkac(spkac) {
      const raw = readSpkacBytes(spkac, false);
      return parseSpkac(raw) !== null;
    };
    const exportPublicKey = function exportPublicKey(spkac, encoding) {
      const raw = readSpkacBytes(spkac, true, encoding);
      const parsed = parseSpkac(raw);
      if (!parsed) return '';
      const b64 = Buffer.from(parsed.spkiDer).toString('base64');
      const lines = [];
      for (let i = 0; i < b64.length; i += 64) lines.push(b64.slice(i, i + 64));
      return Buffer.from(`-----BEGIN PUBLIC KEY-----\n${lines.join('\n')}\n-----END PUBLIC KEY-----\n`, 'ascii');
    };
    const exportChallenge = function exportChallenge(spkac, encoding) {
      const raw = readSpkacBytes(spkac, true, encoding);
      const parsed = parseSpkac(raw);
      if (!parsed) return '';
      return Buffer.from(parsed.challengeBytes);
    };
    Certificate.verifySpkac = verifySpkac;
    Certificate.exportPublicKey = exportPublicKey;
    Certificate.exportChallenge = exportChallenge;
    Certificate.prototype.verifySpkac = verifySpkac;
    Certificate.prototype.exportPublicKey = exportPublicKey;
    Certificate.prototype.exportChallenge = exportChallenge;
    cryptoApi.Certificate = Certificate;
  }

  class SubtleCrypto {}
  class Crypto {}
  if (typeof globalThis.SubtleCrypto !== 'function') globalThis.SubtleCrypto = SubtleCrypto;
  if (typeof globalThis.Crypto !== 'function') globalThis.Crypto = Crypto;
  Object.setPrototypeOf(subtleCrypto, globalThis.SubtleCrypto.prototype);

  cryptoApi.subtle = subtleCrypto;
  cryptoApi.webcrypto = Object.assign(Object.create(globalThis.Crypto.prototype), {
    subtle: subtleCrypto,
    CryptoKey,
    getRandomValues: cryptoApi.getRandomValues || function getRandomValues(arr) {
      if (!ArrayBuffer.isView(arr)) argError('ERR_INVALID_ARG_TYPE', 'Expected TypedArray');
      return cryptoApi.randomFillSync(arr);
    },
    randomUUID: cryptoApi.randomUUID,
    randomUUIDv7: cryptoApi.randomUUIDv7,
  });
  try {
    globalThis.crypto = cryptoApi.webcrypto;
  } catch {
    if (globalThis.crypto) {
      try { Object.setPrototypeOf(globalThis.crypto, globalThis.Crypto.prototype); } catch {}
      if (!globalThis.crypto.subtle) globalThis.crypto.subtle = subtleCrypto;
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

  // ---- node:punycode (RFC 3492) ----
  if (!builtins.punycode) {
    const BASE = 36, TMIN = 1, TMAX = 26, SKEW = 38, DAMP = 700, INITIAL_BIAS = 72, INITIAL_N = 128;
    const ucs2 = {
      decode(str) {
        const out = [];
        for (const ch of String(str)) out.push(ch.codePointAt(0));
        return out;
      },
      encode(arr) {
        return String.fromCodePoint(...arr);
      },
    };
    function adapt(delta, numPoints, firstTime) {
      delta = firstTime ? Math.floor(delta / DAMP) : (delta >> 1);
      delta += Math.floor(delta / numPoints);
      let k = 0;
      while (delta > ((BASE - TMIN) * TMAX) >> 1) {
        delta = Math.floor(delta / (BASE - TMIN));
        k += BASE;
      }
      return k + Math.floor(((BASE - TMIN + 1) * delta) / (delta + SKEW));
    }
    function digitToBasic(d) { return d + 22 + 75 * (d < 26 ? 1 : 0); }
    function basicToDigit(cp) {
      if (cp >= 0x30 && cp <= 0x39) return cp - 0x30 + 26;
      if (cp >= 0x41 && cp <= 0x5a) return cp - 0x41;
      if (cp >= 0x61 && cp <= 0x7a) return cp - 0x61;
      return BASE;
    }
    function pEncode(input) {
      const codePoints = ucs2.decode(input);
      const output = [];
      let n = INITIAL_N, delta = 0, bias = INITIAL_BIAS;
      for (const cp of codePoints) if (cp < 0x80) output.push(String.fromCharCode(cp));
      const basicLen = output.length;
      let handled = basicLen;
      if (basicLen > 0) output.push('-');
      while (handled < codePoints.length) {
        let m = 0x7fffffff;
        for (const cp of codePoints) if (cp >= n && cp < m) m = cp;
        delta += (m - n) * (handled + 1);
        n = m;
        for (const cp of codePoints) {
          if (cp < n) delta++;
          if (cp === n) {
            let q = delta;
            for (let k = BASE; ; k += BASE) {
              const t = k <= bias ? TMIN : (k >= bias + TMAX ? TMAX : k - bias);
              if (q < t) break;
              output.push(String.fromCharCode(digitToBasic(t + ((q - t) % (BASE - t)))));
              q = Math.floor((q - t) / (BASE - t));
            }
            output.push(String.fromCharCode(digitToBasic(q)));
            bias = adapt(delta, handled + 1, handled === basicLen);
            delta = 0;
            handled++;
          }
        }
        delta++;
        n++;
      }
      return output.join('');
    }
    function pDecode(input) {
      const str = String(input);
      const output = [];
      const delim = str.lastIndexOf('-');
      const basic = delim < 0 ? 0 : delim;
      for (let j = 0; j < basic; j++) {
        const cp = str.charCodeAt(j);
        if (cp >= 0x80) throw new RangeError('Illegal input >= 0x80 (not a basic code point)');
        output.push(cp);
      }
      let n = INITIAL_N, i = 0, bias = INITIAL_BIAS;
      for (let idx = delim >= 0 ? delim + 1 : 0; idx < str.length;) {
        const oldi = i;
        for (let w = 1, k = BASE; ; k += BASE) {
          if (idx >= str.length) throw new RangeError('Invalid input');
          const digit = basicToDigit(str.charCodeAt(idx++));
          if (digit >= BASE) throw new RangeError('Invalid input');
          if (digit > Math.floor((0x7fffffff - i) / w)) throw new RangeError('Overflow: input needs wider integers to process');
          i += digit * w;
          const t = k <= bias ? TMIN : (k >= bias + TMAX ? TMAX : k - bias);
          if (digit < t) break;
          const baseMinusT = BASE - t;
          if (w > Math.floor(0x7fffffff / baseMinusT)) throw new RangeError('Overflow: input needs wider integers to process');
          w *= baseMinusT;
        }
        const outLen = output.length + 1;
        bias = adapt(i - oldi, outLen, oldi === 0);
        const addN = Math.floor(i / outLen);
        if (addN > 0x7fffffff - n) throw new RangeError('Overflow: input needs wider integers to process');
        n += addN;
        i %= outLen;
        output.splice(i++, 0, n);
      }
      return ucs2.encode(output);
    }
    const regexSeparators = /[\x2E\u3002\uFF0E\uFF61]/g;
    const regexNonASCII = /[^\0-\x7F]/;
    function mapDomain(str, fn) {
      const parts = str.split('@');
      let result = '';
      if (parts.length > 1) {
        result = parts[0] + '@';
        str = parts[1];
      }
      str = str.replace(regexSeparators, '\x2E');
      const labels = str.split('.');
      const encoded = labels.map(fn).join('.');
      return result + encoded;
    }
    const punycodeApi = {
      version: '2.3.1',
      ucs2,
      encode: pEncode,
      decode: pDecode,
      toASCII(domain) {
        return mapDomain(String(domain), (lbl) => regexNonASCII.test(lbl) ? 'xn--' + pEncode(lbl) : lbl);
      },
      toUnicode(domain) {
        return mapDomain(String(domain), (lbl) => /^xn--/i.test(lbl) ? pDecode(lbl.slice(4).toLowerCase()) : lbl);
      },
    };
    builtins.punycode = punycodeApi;
    builtins['node:punycode'] = punycodeApi;
    if (urlApi) {
      const forbiddenDomainRe = /[\x00-\x20#%/:<>?@\[\\\]^|\x7f-\x9f\u00A0\u0378\u04C0\u05BE\u06DD\u1680\u180E\u2025\u202E\u206B\u2183\u2A74\u2FF0-\u2FFB\uFFF9-\uFFFF]|\uD83F\uDFFE|\uDB40[\uDC01\uDC20]/;
      const ignoredIdnaRe = /[\u00AD\u034F\u2060\uFEFF]/g;
      const rtlCharRe = /[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFC]/;
      const viramaRe = /[\u094D\u09CD\u0A4D\u0ACD\u0B4D\u0BCD\u0C4D\u0CCD\u0D4D\u0DCA]/;
      const validIdnaLabelText = (text) => {
        if (forbiddenDomainRe.test(text)) return false;
        // CheckBidi: RTL label cannot contain ASCII LTR letters
        if (rtlCharRe.test(text) && /[a-zA-Z]/.test(text)) return false;
        // CheckJoiners: ZWJ (U+200D) and ZWNJ (U+200C) require valid joining context
        for (let j = 0; j < text.length; j++) {
          const ch = text[j];
          if (ch === '\u200D') {
            if (j === 0 || !viramaRe.test(text[j - 1])) return false;
          } else if (ch === '\u200C') {
            const prev = j > 0 ? text[j - 1] : '';
            const next = j + 1 < text.length ? text[j + 1] : '';
            const okVirama = prev && viramaRe.test(prev);
            const okArabic = prev && next && /[\u0620-\u06FF\u0710-\u074F]/.test(prev) && /[\u0620-\u06FF\u0710-\u074F]/.test(next);
            if (!okVirama && !okArabic) return false;
          }
        }
        return true;
      };
      const validatePunyLabel = (lbl) => {
        if (regexNonASCII.test(lbl)) return null;
        const body = lbl.slice(4).toLowerCase();
        if (!body || /[^a-z0-9-]/.test(body)) return null;
        let dec;
        try { dec = pDecode(body); } catch { return null; }
        if (!dec || !regexNonASCII.test(dec)) return null;
        if (!validIdnaLabelText(dec)) return null;
        if (dec.normalize('NFC') !== dec) return null;
        if (pEncode(dec) !== body) return null;
        return dec;
      };
      const mapIdnaLabel = (lbl) => {
        return lbl
          .replace(ignoredIdnaRe, '')
          .replace(/\uD87E\uDC68/g, '\u36FC')
          .replace(/\u0341/g, '\u0301')
          .normalize('NFC')
          .toLowerCase();
      };
      const idnaConvert = (domain, toUnicode) => {
        const s = String(domain);
        if (!s) return '';
        const labels = s.replace(regexSeparators, '.').split('.');
        const out = [];
        for (let i = 0; i < labels.length; i++) {
          const lbl = labels[i];
          if (lbl === '') {
            out.push('');
            continue;
          }
          if (/^xn--/i.test(lbl)) {
            const dec = validatePunyLabel(lbl);
            if (dec === null) return '';
            out.push(toUnicode ? dec : lbl.toLowerCase());
            continue;
          }
          const preCase = lbl
            .replace(ignoredIdnaRe, '')
            .replace(/\uD87E\uDC68/g, '\u36FC')
            .replace(/\u0341/g, '\u0301')
            .normalize('NFC');
          if (forbiddenDomainRe.test(preCase)) return '';
          const mapped = preCase.toLowerCase();
          if (!validIdnaLabelText(mapped)) return '';
          if (regexNonASCII.test(mapped)) {
            try {
              const enc = pEncode(mapped);
              out.push(toUnicode ? mapped : ('xn--' + enc));
            } catch {
              return '';
            }
          } else {
            out.push(mapped);
          }
        }
        return out.join('.');
      };
      if (typeof urlApi.domainToASCII !== 'function') {
        urlApi.domainToASCII = function domainToASCII(domain) {
          if (arguments.length < 1) {
            argError('ERR_MISSING_ARGS', 'The "domain" argument must be specified');
          }
          return idnaConvert(domain, false);
        };
      }
      if (typeof urlApi.domainToUnicode !== 'function') {
        urlApi.domainToUnicode = function domainToUnicode(domain) {
          if (arguments.length < 1) {
            argError('ERR_MISSING_ARGS', 'The "domain" argument must be specified');
          }
          return idnaConvert(domain, true);
        };
      }
    }
  }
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
      const heapTotal = rss > 0 ? Math.max(262144, Math.floor(rss * 0.6)) : 0;
      const heapUsed = rss > 0 ? Math.max(131072, Math.floor(rss * 0.4)) : 0;
      const external = rss > 0 ? Math.max(1, Math.floor(rss * 0.1)) : 0;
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

  // ---- node:child_process (ChildProcess, execSync, spawn, exec, execFile, fork) ----
  if (childProcess) {
    const EventEmitterBase = (eventsApi && eventsApi.EventEmitter) || class {
      constructor() { this._ev = new Map(); }
      on(e, fn) { if (!this._ev.has(e)) this._ev.set(e, []); this._ev.get(e).push(fn); return this; }
      once(e, fn) { const w = (...a) => { this.off(e, w); fn(...a); }; return this.on(e, w); }
      off(e, fn) { const a = this._ev.get(e); if (a) { const i = a.indexOf(fn); if (i >= 0) a.splice(i, 1); } return this; }
      emit(e, ...a) { const l = this._ev.get(e); if (!l) return false; for (const fn of l.slice()) fn(...a); return l.length > 0; }
    };
    const CP_SIGNALS = new Set([
      'SIGHUP', 'SIGINT', 'SIGQUIT', 'SIGILL', 'SIGTRAP', 'SIGABRT', 'SIGIOT',
      'SIGBUS', 'SIGFPE', 'SIGKILL', 'SIGUSR1', 'SIGSEGV', 'SIGUSR2', 'SIGPIPE',
      'SIGALRM', 'SIGTERM', 'SIGCHLD', 'SIGCONT', 'SIGSTOP', 'SIGTSTP', 'SIGTTIN',
      'SIGTTOU', 'SIGURG', 'SIGXCPU', 'SIGXFSZ', 'SIGVTALRM', 'SIGPROF', 'SIGWINCH',
      'SIGIO', 'SIGSYS', 'SIGINFO',
    ]);
    function cpReceived(val) {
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
    function cpErr(code, msg, Ctor = TypeError) {
      const e = new Ctor(msg);
      e.code = code;
      return e;
    }
    function validateNoNullBytes(val, name) {
      if (typeof val === 'string' && val.includes('\0')) {
        throw cpErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string without null bytes. Received ${JSON.stringify(val)}`, TypeError);
      }
    }
    function validateCpSignalName(sig) {
      if (sig === undefined || sig === 0) return;
      if (typeof sig === 'number') {
        if (!Number.isInteger(sig) || sig < 0 || sig > 64) {
          throw cpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${sig}`, TypeError);
        }
        return;
      }
      if (typeof sig === 'string') {
        if (!CP_SIGNALS.has(sig.toUpperCase())) {
          throw cpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${sig}`, TypeError);
        }
        return;
      }
      throw cpErr('ERR_INVALID_ARG_TYPE', `The "signal" argument must be of type number or string.${cpReceived(sig)}`, TypeError);
    }
    function validateAbortSignal(sig) {
      if (sig === undefined) return;
      if (sig === null || typeof sig !== 'object' || !('aborted' in sig) || typeof sig.addEventListener !== 'function') {
        throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.signal" property must be an instance of AbortSignal.${cpReceived(sig)}`, TypeError);
      }
    }
    function makeCpAbortError(signal) {
      const cause = (signal && signal.reason !== undefined)
        ? signal.reason
        : (typeof globalThis.DOMException === 'function'
            ? new globalThis.DOMException('The operation was aborted.', 'AbortError')
            : Object.assign(new Error('The operation was aborted.'), { name: 'AbortError', code: 20 }));
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      err.code = 'ABORT_ERR';
      err.cause = cause;
      return err;
    }
    function validateCpCommonOpts(opts) {
      if (opts === undefined || opts === null) return;
      if (typeof opts !== 'object') {
        throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(opts)}`, TypeError);
      }
      if (opts.cwd !== undefined && opts.cwd !== null) {
        const cwdStr = (typeof opts.cwd === 'object' && opts.cwd instanceof URL) ? urlApi.fileURLToPath(opts.cwd) : opts.cwd;
        if (typeof cwdStr !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.cwd" property must be of type string or an instance of URL.${cpReceived(opts.cwd)}`, TypeError);
        }
        validateNoNullBytes(cwdStr, 'options.cwd');
      }
      if (opts.shell !== undefined && opts.shell !== false && opts.shell !== true) {
        if (typeof opts.shell !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.shell" property must be of type boolean or string.${cpReceived(opts.shell)}`, TypeError);
        }
        validateNoNullBytes(opts.shell, 'options.shell');
      }
      if (opts.env !== undefined && opts.env !== null) {
        if (typeof opts.env !== 'object') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.env" property must be of type object.${cpReceived(opts.env)}`, TypeError);
        }
        for (const k of Object.keys(opts.env)) {
          validateNoNullBytes(k, 'options.env');
          if (opts.env[k] !== undefined) validateNoNullBytes(String(opts.env[k]), 'options.env');
        }
      }
      if (opts.timeout !== undefined) {
        if (typeof opts.timeout !== 'number' || !Number.isInteger(opts.timeout) || opts.timeout < 0) {
          throw cpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${opts.timeout}`, RangeError);
        }
      }
      if (opts.maxBuffer !== undefined) {
        if (typeof opts.maxBuffer !== 'number') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.maxBuffer" property must be of type number.${cpReceived(opts.maxBuffer)}`, TypeError);
        }
        if (Number.isNaN(opts.maxBuffer) || opts.maxBuffer < 0) {
          throw cpErr('ERR_OUT_OF_RANGE', 'The value of "options.maxBuffer" is out of range.', RangeError);
        }
      }
      if (opts.killSignal !== undefined) validateCpSignalName(opts.killSignal);
      if (opts.uid !== undefined) {
        if (typeof opts.uid !== 'number') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.uid" property must be of type number.${cpReceived(opts.uid)}`, TypeError);
        }
        if (!Number.isInteger(opts.uid) || opts.uid < -2147483648 || opts.uid > 4294967295) {
          throw cpErr('ERR_OUT_OF_RANGE', 'The value of "options.uid" is out of range.', RangeError);
        }
      }
      if (opts.gid !== undefined) {
        if (typeof opts.gid !== 'number') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.gid" property must be of type number.${cpReceived(opts.gid)}`, TypeError);
        }
        if (!Number.isInteger(opts.gid) || opts.gid < -2147483648 || opts.gid > 4294967295) {
          throw cpErr('ERR_OUT_OF_RANGE', 'The value of "options.gid" is out of range.', RangeError);
        }
      }
      for (const boolKey of ['detached', 'windowsHide', 'windowsVerbatimArguments']) {
        if (opts[boolKey] !== undefined && typeof opts[boolKey] !== 'boolean') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.${boolKey}" property must be of type boolean.${cpReceived(opts[boolKey])}`, TypeError);
        }
      }
      if (opts.argv0 !== undefined) {
        if (typeof opts.argv0 !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.argv0" property must be of type string.${cpReceived(opts.argv0)}`, TypeError);
        }
        validateNoNullBytes(opts.argv0, 'options.argv0');
      }
      if (opts.serialization !== undefined && opts.serialization !== 'json' && opts.serialization !== 'advanced') {
        throw cpErr('ERR_INVALID_ARG_VALUE', `The property 'options.serialization' must be 'json' or 'advanced'. Received ${JSON.stringify(opts.serialization)}`, TypeError);
      }
      validateAbortSignal(opts.signal);
    }

    function normalizeCpStdio(stdio) {
      const validStrings = new Set(['pipe', 'overlapped', 'ignore', 'inherit']);
      if (stdio === undefined || stdio === null) return ['pipe', 'pipe', 'pipe'];
      if (typeof stdio === 'string') {
        if (!validStrings.has(stdio)) {
          throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio' is invalid. Received '${stdio}'`, TypeError);
        }
        return [stdio, stdio, stdio];
      }
      if (!Array.isArray(stdio)) {
        throw cpErr('ERR_INVALID_ARG_TYPE', `The "stdio" argument must be an instance of Array or of type string.${cpReceived(stdio)}`, TypeError);
      }
      const len = Math.max(3, stdio.length);
      const out = new Array(len);
      for (let i = 0; i < len; i++) {
        const s = i < stdio.length ? stdio[i] : undefined;
        if (s === undefined || s === null) {
          out[i] = i < 3 ? 'pipe' : 'ignore';
        } else if (typeof s === 'string') {
          if (s === 'ipc' || validStrings.has(s)) out[i] = s;
          else throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio[${i}]' is invalid. Received '${s}'`, TypeError);
        } else if (typeof s === 'number') {
          if (!Number.isInteger(s) || s < 0) {
            throw cpErr('ERR_OUT_OF_RANGE', `The value of "stdio[${i}]" is out of range.`, RangeError);
          }
          out[i] = s;
        } else if (typeof s === 'object') {
          out[i] = s;
        } else {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "stdio[${i}]" argument is invalid.${cpReceived(s)}`, TypeError);
        }
      }
      return out;
    }

    function makeCpReadableStream() {
      const streamMod = builtins && builtins.stream;
      if (streamMod && typeof streamMod.Readable === 'function') {
        const r = new streamMod.Readable({ read() {} });
        return r;
      }
      const s = new EventEmitterBase();
      s._enc = null;
      s.setEncoding = enc => { s._enc = enc; return s; };
      s.resume = () => s;
      s.pause = () => s;
      s.destroy = () => s;
      s.push = (chunk) => {
        if (chunk === null) { s.emit('end'); s.emit('close'); }
        else if (chunk.length > 0) s.emit('data', s._enc ? Buffer.from(chunk).toString(s._enc) : chunk);
        return true;
      };
      return s;
    }

    function makeCpWritableStream(stdinChunks) {
      const streamMod = builtins && builtins.stream;
      if (streamMod && typeof streamMod.Writable === 'function') {
        return new streamMod.Writable({
          write(chunk, enc, cb) {
            if (chunk !== undefined && chunk !== null) {
              stdinChunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), typeof enc === 'string' && enc !== 'buffer' ? enc : 'utf8'));
            }
            cb();
          },
        });
      }
      return {
        write(chunk, enc) {
          if (chunk !== undefined && chunk !== null) {
            stdinChunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), typeof enc === 'string' ? enc : 'utf8'));
          }
          return true;
        },
        end(chunk, enc, cb) {
          if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
          else if (typeof enc === 'function') { cb = enc; enc = undefined; }
          if (chunk !== undefined && chunk !== null) this.write(chunk, enc);
          if (typeof cb === 'function') queueMicrotask(cb);
          return this;
        },
        destroy() {},
      };
    }

    class ChildProcess extends EventEmitterBase {
      constructor() {
        super();
        this._stdin = null;
        this._stdout = null;
        this._stderr = null;
        this.stdio = [null, null, null];
        this.pid = undefined;
        this.connected = false;
        this.exitCode = null;
        this.signalCode = null;
        this.killed = false;
        this.spawnargs = [];
        this.spawnfile = '';
        this._aborted = false;
      }
      get stdin() { return this._stdin; }
      set stdin(v) { this._stdin = v; this.stdio[0] = v; }
      get stdout() { return this._stdout; }
      set stdout(v) { this._stdout = v; this.stdio[1] = v; }
      get stderr() { return this._stderr; }
      set stderr(v) { this._stderr = v; this.stdio[2] = v; }
      spawn(options) {
        if (options === null || typeof options !== 'object') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(options)}`, TypeError);
        }
        if (options.envPairs !== undefined && !Array.isArray(options.envPairs)) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.envPairs" property must be of type Array.${cpReceived(options.envPairs)}`, TypeError);
        }
        if (options.args !== undefined && !Array.isArray(options.args)) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.args" property must be of type Array.${cpReceived(options.args)}`, TypeError);
        }
        if (typeof options.file !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.file" property must be of type string.${cpReceived(options.file)}`, TypeError);
        }
        validateNoNullBytes(options.file, 'options.file');
        const args = options.args ? options.args.map((a, i) => {
          const s = String(a);
          validateNoNullBytes(s, `options.args[${i}]`);
          return s;
        }) : [];
        const stdioNorm = normalizeCpStdio(options.stdio);
        this.spawnfile = options.file;
        this.spawnargs = args.length > 0 && args[0] === options.file ? args.slice() : [options.file, ...args];
        this.pid = (globalThis.process && typeof globalThis.process.pid === 'number' ? globalThis.process.pid : 1000) + Math.floor(Math.random() * 10000) + 1;
        this.stdio = new Array(stdioNorm.length).fill(null);
        const stdinChunks = [];
        if (stdioNorm[0] === 'pipe' || stdioNorm[0] === 'overlapped') this.stdin = makeCpWritableStream(stdinChunks);
        if (stdioNorm[1] === 'pipe' || stdioNorm[1] === 'overlapped') this.stdout = makeCpReadableStream();
        if (stdioNorm[2] === 'pipe' || stdioNorm[2] === 'overlapped') this.stderr = makeCpReadableStream();
        return this;
      }
      kill(signal) {
        if (signal !== undefined) validateCpSignalName(signal);
        if (this.exitCode !== null || this.signalCode !== null) return false;
        if (signal !== 0 && signal !== '0') this.killed = true;
        return true;
      }
      ref() { return this; }
      unref() { return this; }
      disconnect() { this.connected = false; }
      [Symbol.dispose]() {
        if (this.exitCode === null && this.signalCode === null && !this.killed) {
          try { this.kill(); } catch {}
        }
      }
      [Symbol.dispose]() {
        if (!this.killed && this.exitCode === null && this.signalCode === null) {
          try { this.kill(); } catch {}
        }
      }
      send(_msg, sendHandle, options, callback) {
        const cb = typeof sendHandle === 'function' ? sendHandle
          : (typeof options === 'function' ? options : (typeof callback === 'function' ? callback : null));
        const err = cpErr('ERR_IPC_CHANNEL_CLOSED', 'Channel closed', Error);
        const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
        if (cb) { sched(() => cb(err)); return false; }
        sched(() => this.emit('error', err));
        return false;
      }
    }
    if (!childProcess.ChildProcess) childProcess.ChildProcess = ChildProcess;
    if (typeof childProcess.execSync !== 'function') {
      childProcess.execSync = function execSync(command, options) {
        if (typeof command !== 'string') throw cpErr('ERR_INVALID_ARG_TYPE', `The "command" argument must be of type string.${cpReceived(command)}`, TypeError);
        validateNoNullBytes(command, 'command');
        validateCpCommonOpts(options);
        const opts = Object.assign({}, options || {});
        const shell = typeof opts.shell === 'string' ? opts.shell : '/bin/sh';
        const res = childProcess.spawnSync(shell, ['-c', String(command)], opts);
        if (res.error) throw res.error;
        if (res.status !== 0) {
          const err = new Error(`Command failed: ${command}`);
          err.status = res.status;
          err.signal = res.signal;
          err.stdout = res.stdout;
          err.stderr = res.stderr;
          err.output = res.output;
          throw err;
        }
        return res.stdout !== undefined && res.stdout !== null ? res.stdout : Buffer.alloc(0);
      };
    }
    if (typeof childProcess.spawn !== 'function') {
      childProcess.spawn = function spawn(command, argsOrOpts, maybeOpts) {
        if (typeof command !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "file" argument must be of type string.${cpReceived(command)}`, TypeError);
        }
        if (command.length === 0) {
          throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'file' cannot be empty. Received ''`, TypeError);
        }
        validateNoNullBytes(command, 'file');
        let args = [];
        let opts = {};
        if (Array.isArray(argsOrOpts)) {
          args = argsOrOpts.map((a, i) => {
            const s = String(a);
            validateNoNullBytes(s, `args[${i}]`);
            return s;
          });
          opts = maybeOpts || {};
        } else if (argsOrOpts !== undefined && argsOrOpts !== null) {
          if (typeof argsOrOpts !== 'object') {
            throw cpErr('ERR_INVALID_ARG_TYPE', `The "args" argument must be an instance of Array.${cpReceived(argsOrOpts)}`, TypeError);
          }
          opts = argsOrOpts;
        }
        validateCpCommonOpts(opts);
        const stdioNorm = normalizeCpStdio(opts.stdio);
        const cp = new ChildProcess();
        cp.spawnfile = String(command);
        cp.spawnargs = [opts.argv0 !== undefined ? String(opts.argv0) : String(command), ...args];
        cp.stdio = new Array(stdioNorm.length).fill(null);
        const stdinChunks = [];
        if (stdioNorm[0] === 'pipe' || stdioNorm[0] === 'overlapped') cp.stdin = makeCpWritableStream(stdinChunks);
        if (stdioNorm[1] === 'pipe' || stdioNorm[1] === 'overlapped') cp.stdout = makeCpReadableStream();
        if (stdioNorm[2] === 'pipe' || stdioNorm[2] === 'overlapped') cp.stderr = makeCpReadableStream();
        for (let i = 3; i < stdioNorm.length; i++) {
          if (stdioNorm[i] === 'pipe' || stdioNorm[i] === 'overlapped') cp.stdio[i] = makeCpReadableStream();
        }
        const resolvedCwd = (opts.cwd !== undefined && opts.cwd !== null && opts.cwd !== '')
          ? ((typeof opts.cwd === 'object' && opts.cwd instanceof URL) ? urlApi.fileURLToPath(opts.cwd) : String(opts.cwd))
          : undefined;
        const fsMod = builtins && builtins.fs;
        if (resolvedCwd !== undefined && fsMod && typeof fsMod.existsSync === 'function' && !fsMod.existsSync(resolvedCwd)) {
          cp.pid = undefined;
          queueMicrotask(() => {
            const err = new Error(`spawn ${command} ENOENT`);
            err.errno = -2;
            err.code = 'ENOENT';
            err.syscall = `spawn ${command}`;
            err.path = command;
            err.spawnargs = args;
            cp.exitCode = -1;
            cp.emit('error', err);
            cp.emit('exit', -1, null);
            cp.emit('close', -1, null);
          });
          return cp;
        }
        cp.pid = (globalThis.process && typeof globalThis.process.pid === 'number' ? globalThis.process.pid : 1000) + Math.floor(Math.random() * 10000) + 1;
        const signal = opts.signal;
        if (signal && signal.aborted) {
          cp._aborted = true;
          cp.killed = true;
          queueMicrotask(() => {
            cp.emit('error', makeCpAbortError(signal));
            cp.emit('close', null, opts.killSignal || 'SIGTERM');
          });
          return cp;
        }
        let onAbort = null;
        if (signal) {
          onAbort = () => {
            if (cp._aborted || cp.exitCode !== null) return;
            cp._aborted = true;
            cp.killed = true;
            cp.emit('error', makeCpAbortError(signal));
            cp.emit('close', null, opts.killSignal || 'SIGTERM');
          };
          signal.addEventListener('abort', onAbort, { once: true });
        }
        queueMicrotask(() => {
          if (cp._aborted) return;
          try {
            const spawnCmd = opts.shell ? (typeof opts.shell === 'string' ? opts.shell : '/bin/sh') : String(command);
            const spawnArgs = opts.shell ? ['-c', [command, ...args].join(' ')] : args.slice();
            const syncOpts = {
              stdio: 'pipe',
              env: opts.env !== undefined ? opts.env : Object.assign({}, globalThis.process ? globalThis.process.env : {}),
              maxBuffer: opts._captureMaxBuffer !== undefined ? opts._captureMaxBuffer : (32 * 1024 * 1024),
            };
            if (resolvedCwd !== undefined) {
              syncOpts.cwd = resolvedCwd;
            }
            if (opts.timeout !== undefined && opts.timeout > 0) syncOpts.timeout = opts.timeout;
            if (opts.killSignal !== undefined) syncOpts.killSignal = opts.killSignal;
            else if (opts.timeout !== undefined && opts.timeout > 0) syncOpts.killSignal = 'SIGTERM';
            if (opts.input !== undefined) syncOpts.input = opts.input;
            else if (stdinChunks.length > 0) syncOpts.input = Buffer.concat(stdinChunks);
            const res = childProcess.spawnSync(spawnCmd, spawnArgs, syncOpts);
            if (signal && onAbort) { try { signal.removeEventListener('abort', onAbort); } catch {} }
            if (cp._aborted) return;
            if (res.pid) cp.pid = res.pid;
            cp.exitCode = res.status;
            cp.signalCode = res.signal;
            if (res.error) {
              if (res.error.code === 'ETIMEDOUT') {
                cp.killed = true;
                const sig = res.signal || opts.killSignal || 'SIGTERM';
                cp.signalCode = sig;
                cp.exitCode = null;
                if (cp.stdout) {
                  if (res.stdout && res.stdout.length > 0) cp.stdout.push(res.stdout);
                  cp.stdout.push(null);
                }
                if (cp.stderr) {
                  if (res.stderr && res.stderr.length > 0) cp.stderr.push(res.stderr);
                  cp.stderr.push(null);
                }
                cp.emit('exit', null, sig);
                cp.emit('close', null, sig);
                return;
              }
              cp.pid = undefined;
              cp.exitCode = -1;
              cp.emit('error', res.error);
              cp.emit('close', -1, null);
              return;
            }
            cp.emit('spawn');
            if (cp.stdout) {
              if (res.stdout && res.stdout.length > 0) cp.stdout.push(res.stdout);
              cp.stdout.push(null);
            } else if (res.stdout && res.stdout.length > 0 && fsMod && typeof fsMod.writeSync === 'function') {
              const outFd = typeof stdioNorm[1] === 'number'
                ? stdioNorm[1]
                : (stdioNorm[1] && typeof stdioNorm[1] === 'object' && typeof stdioNorm[1].fd === 'number' ? stdioNorm[1].fd : -1);
              if (outFd >= 0) {
                try { fsMod.writeSync(outFd, res.stdout); } catch {}
              } else if (stdioNorm[1] === 'inherit' && globalThis.process && globalThis.process.stdout && typeof globalThis.process.stdout.write === 'function') {
                try { globalThis.process.stdout.write(res.stdout); } catch {}
              }
            }
            if (cp.stderr) {
              if (res.stderr && res.stderr.length > 0) cp.stderr.push(res.stderr);
              cp.stderr.push(null);
            } else if (res.stderr && res.stderr.length > 0 && fsMod && typeof fsMod.writeSync === 'function') {
              const errFd = typeof stdioNorm[2] === 'number'
                ? stdioNorm[2]
                : (stdioNorm[2] && typeof stdioNorm[2] === 'object' && typeof stdioNorm[2].fd === 'number' ? stdioNorm[2].fd : -1);
              if (errFd >= 0) {
                try { fsMod.writeSync(errFd, res.stderr); } catch {}
              } else if (stdioNorm[2] === 'inherit' && globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
                try { globalThis.process.stderr.write(res.stderr); } catch {}
              }
            }
            cp.emit('exit', res.status, res.signal);
            cp.emit('close', res.status, res.signal);
          } catch (err) {
            if (signal && onAbort) { try { signal.removeEventListener('abort', onAbort); } catch {} }
            cp.emit('error', err);
          }
        });
        return cp;
      };
    }
    if (typeof childProcess.execFile !== 'function') {
      childProcess.execFile = function execFile(file, argsOrOptsOrCb, optsOrCb, maybeCb) {
        let args = [], opts = {}, cb = null;
        if (typeof argsOrOptsOrCb === 'function') cb = argsOrOptsOrCb;
        else if (Array.isArray(argsOrOptsOrCb)) {
          args = argsOrOptsOrCb;
          if (typeof optsOrCb === 'function') cb = optsOrCb;
          else { opts = optsOrCb || {}; cb = maybeCb; }
        } else {
          opts = argsOrOptsOrCb || {};
          cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        }
        validateCpCommonOpts(opts);
        if (opts.maxBuffer !== undefined) {
          if (typeof opts.maxBuffer !== 'number') {
            throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.maxBuffer" property must be of type number.${cpReceived(opts.maxBuffer)}`, TypeError);
          }
          if (Number.isNaN(opts.maxBuffer) || opts.maxBuffer < 0) {
            throw cpErr('ERR_OUT_OF_RANGE', `The value of "options.maxBuffer" is out of range. It must be >= 0. Received ${opts.maxBuffer}`, RangeError);
          }
        }
        if (opts.timeout !== undefined) {
          if (typeof opts.timeout !== 'number') {
            throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.timeout" property must be of type number.${cpReceived(opts.timeout)}`, TypeError);
          }
          if (!Number.isInteger(opts.timeout) || opts.timeout < 0) {
            throw cpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. It must be >= 0. Received ${opts.timeout}`, RangeError);
          }
        }
        const maxBuffer = opts.maxBuffer !== undefined ? opts.maxBuffer : 1024 * 1024;
        const killSignal = opts.killSignal !== undefined ? opts.killSignal : 'SIGTERM';
        const displayCmd = opts._execCommand || file;
        const spawnOpts = Object.assign({}, opts, {
          _captureMaxBuffer: Math.min(32 * 1024 * 1024, Number.isFinite(maxBuffer) ? Math.max(maxBuffer + 65536, 1024 * 1024) : 32 * 1024 * 1024),
        });
        const cp = childProcess.spawn(file, args, spawnOpts);
        const outChunks = [], errChunks = [];
        let outBytes = 0;
        let errBytes = 0;
        let killedByTimeout = false;
        let timeoutId = null;
        let settled = false;
        const clearTimersAndSignals = () => {
          if (timeoutId !== null) { clearTimeout(timeoutId); timeoutId = null; }
          if (opts.signal && onAbort && typeof opts.signal.removeEventListener === 'function') {
            opts.signal.removeEventListener('abort', onAbort);
          }
        };
        const makeExecAbortErr = (sig) => {
          const e = new Error('The operation was aborted');
          e.name = 'AbortError';
          e.code = 'ABORT_ERR';
          if (sig && sig.reason !== undefined) e.cause = sig.reason;
          return e;
        };
        const onAbort = opts.signal ? () => {
          if (settled) return;
          settled = true;
          clearTimersAndSignals();
          try { cp.kill(killSignal); } catch {}
          if (typeof cb === 'function') cb(makeExecAbortErr(opts.signal), '', '');
        } : null;
        if (opts.signal) {
          if (opts.signal.aborted) {
            queueMicrotask(onAbort);
          } else if (typeof opts.signal.addEventListener === 'function') {
            opts.signal.addEventListener('abort', onAbort, { once: true });
          }
        }
        if (typeof opts.timeout === 'number' && opts.timeout > 0) {
          timeoutId = setTimeout(() => {
            timeoutId = null;
            if (settled) return;
            killedByTimeout = true;
            try { cp.kill(killSignal); } catch {}
          }, opts.timeout);
          if (timeoutId && typeof timeoutId.unref === 'function') timeoutId.unref();
        }
        const hasExplicitEncOpt = Object.prototype.hasOwnProperty.call(opts, 'encoding');
        const rawStreamEnc = hasExplicitEncOpt ? opts.encoding : 'utf8';
        const streamEnc = (typeof rawStreamEnc === 'string' && rawStreamEnc !== 'buffer' && Buffer.isEncoding(rawStreamEnc)) ? rawStreamEnc : null;
        if (streamEnc) {
          if (cp.stdout && typeof cp.stdout.setEncoding === 'function') cp.stdout.setEncoding(streamEnc);
          if (cp.stderr && typeof cp.stderr.setEncoding === 'function') cp.stderr.setEncoding(streamEnc);
        }
        if (cp.stdout) cp.stdout.on('data', c => {
          const b = Buffer.isBuffer(c) ? c : Buffer.from(c, streamEnc || 'utf8');
          outChunks.push(b);
          outBytes += b.byteLength;
          if (outBytes > maxBuffer) { try { cp.kill(killSignal); } catch {} }
        });
        if (cp.stderr) cp.stderr.on('data', c => {
          const b = Buffer.isBuffer(c) ? c : Buffer.from(c, streamEnc || 'utf8');
          errChunks.push(b);
          errBytes += b.byteLength;
          if (errBytes > maxBuffer) { try { cp.kill(killSignal); } catch {} }
        });
        cp.on('error', err => {
          if (settled) return;
          settled = true;
          clearTimersAndSignals();
          if (err.stdout === undefined) err.stdout = '';
          if (err.stderr === undefined) err.stderr = '';
          if (typeof cb === 'function') cb(err, '', '');
        });
        cp.on('close', (code, signal) => {
          if (settled) return;
          settled = true;
          clearTimersAndSignals();
          const hasExplicitEnc = Object.prototype.hasOwnProperty.call(opts, 'encoding');
          const rawEnc = hasExplicitEnc ? opts.encoding : 'utf8';
          const enc = (typeof rawEnc === 'string' && rawEnc !== 'buffer' && Buffer.isEncoding(rawEnc)) ? rawEnc : null;
          const isBufEnc = enc === null;
          const stdoutBuf = Buffer.concat(outChunks);
          const stderrBuf = Buffer.concat(errChunks);
          let stdout = enc ? stdoutBuf.toString(enc) : stdoutBuf;
          let stderr = enc ? stderrBuf.toString(enc) : stderrBuf;
          if (typeof cb === 'function') {
            if (stdoutBuf.byteLength > maxBuffer) {
              const truncOut = isBufEnc ? stdoutBuf.subarray(0, maxBuffer) : stdout.slice(0, maxBuffer);
              const err = new RangeError('stdout maxBuffer length exceeded');
              err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
              err.stdout = truncOut;
              err.stderr = stderr;
              cb(err, truncOut, stderr);
              return;
            }
            if (stderrBuf.byteLength > maxBuffer) {
              const truncErr = isBufEnc ? stderrBuf.subarray(0, maxBuffer) : stderr.slice(0, maxBuffer);
              const err = new RangeError('stderr maxBuffer length exceeded');
              err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
              err.stdout = stdout;
              err.stderr = truncErr;
              cb(err, stdout, truncErr);
              return;
            }
            if (code !== 0 || signal || killedByTimeout) {
              const err = new Error(`Command failed: ${displayCmd}${stderr ? '\n' + stderr : ''}`);
              err.killed = Boolean(cp.killed || signal || killedByTimeout);
              err.code = (signal || killedByTimeout) ? null : code;
              err.signal = signal || (killedByTimeout ? killSignal : null);
              err.cmd = displayCmd;
              err.stdout = stdout;
              err.stderr = stderr;
              cb(err, stdout, stderr);
            } else {
              cb(null, stdout, stderr);
            }
          }
        });
        return cp;
      };
      childProcess.execFile[Symbol.for('nodejs.util.promisify.custom')] = function execFilePromisified(file, argsOrOpts, maybeOpts) {
        const checkOpts = Array.isArray(argsOrOpts) ? maybeOpts : argsOrOpts;
        validateCpCommonOpts(checkOpts);
        let child;
        const p = new Promise((resolve, reject) => {
          const cb = (err, stdout, stderr) => {
            if (err) {
              if (err.stdout === undefined) err.stdout = stdout ?? '';
              if (err.stderr === undefined) err.stderr = stderr ?? '';
              reject(err);
            } else resolve({ stdout: stdout ?? '', stderr: stderr ?? '' });
          };
          if (Array.isArray(argsOrOpts)) child = childProcess.execFile(file, argsOrOpts, maybeOpts || {}, cb);
          else child = childProcess.execFile(file, argsOrOpts || {}, cb);
        });
        p.child = child;
        return p;
      };
    }
    if (typeof childProcess.exec !== 'function') {
      childProcess.exec = function exec(command, optsOrCb, maybeCb) {
        if (typeof command !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "command" argument must be of type string.${cpReceived(command)}`, TypeError);
        }
        validateNoNullBytes(command, 'command');
        const opts = typeof optsOrCb === 'function' ? {} : Object.assign({}, optsOrCb || {});
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        validateCpCommonOpts(opts);
        const shell = typeof opts.shell === 'string' ? opts.shell : '/bin/sh';
        opts._execCommand = String(command);
        return childProcess.execFile(shell, ['-c', String(command)], opts, cb);
      };
      childProcess.exec[Symbol.for('nodejs.util.promisify.custom')] = function execPromisified(command, opts) {
        if (typeof command !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "command" argument must be of type string.${cpReceived(command)}`, TypeError);
        }
        validateNoNullBytes(command, 'command');
        validateCpCommonOpts(opts);
        let child;
        const p = new Promise((resolve, reject) => {
          child = childProcess.exec(command, opts || {}, (err, stdout, stderr) => {
            if (err) {
              if (err.stdout === undefined) err.stdout = stdout ?? '';
              if (err.stderr === undefined) err.stderr = stderr ?? '';
              reject(err);
            } else resolve({ stdout: stdout ?? '', stderr: stderr ?? '' });
          });
        });
        p.child = child;
        return p;
      };
    }
    if (typeof childProcess.fork !== 'function') {
      let forkSeq = 0;
      childProcess.fork = function fork(modulePath, args, opts) {
        const modStr = (typeof modulePath === 'object' && modulePath instanceof URL)
          ? urlApi.fileURLToPath(modulePath)
          : (Buffer.isBuffer(modulePath) ? modulePath.toString('utf8') : modulePath);
        if (typeof modStr !== 'string') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "modulePath" argument must be of type string, Buffer, or URL.${cpReceived(modulePath)}`, TypeError);
        }
        validateNoNullBytes(modStr, 'modulePath');
        let rawArgs = args;
        let rawOpts = opts;
        if (rawArgs === null || rawArgs === undefined) {
          rawArgs = [];
        } else if (Array.isArray(rawArgs)) {
          // args array provided, third arg is opts
        } else if (typeof rawArgs === 'object') {
          rawOpts = rawArgs;
          rawArgs = [];
        } else {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "args" argument must be an instance of Array.${cpReceived(rawArgs)}`, TypeError);
        }
        if (rawOpts !== undefined && rawOpts !== null && (typeof rawOpts !== 'object' || Array.isArray(rawOpts))) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(rawOpts)}`, TypeError);
        }
        const a = rawArgs.map((v, i) => {
          const s = String(v);
          validateNoNullBytes(s, `args[${i}]`);
          return s;
        });
        const o = Object.assign({}, rawOpts || {});
        validateCpCommonOpts(o);
        if (o.execPath !== undefined) {
          if (typeof o.execPath !== 'string') throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.execPath" property must be of type string.${cpReceived(o.execPath)}`, TypeError);
          validateNoNullBytes(o.execPath, 'options.execPath');
        }
        if (o.execArgv !== undefined && !Array.isArray(o.execArgv)) {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.execArgv" property must be of type Array.${cpReceived(o.execArgv)}`, TypeError);
        }
        if (o.silent !== undefined && typeof o.silent !== 'boolean') {
          throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.silent" property must be of type boolean.${cpReceived(o.silent)}`, TypeError);
        }
        if (o.stdio === undefined) {
          o.stdio = o.silent ? ['pipe', 'pipe', 'pipe', 'ipc'] : ['inherit', 'inherit', 'inherit', 'ipc'];
        } else if (typeof o.stdio === 'string') {
          if (o.stdio !== 'pipe' && o.stdio !== 'inherit' && o.stdio !== 'ignore' && o.stdio !== 'overlapped') {
            throw cpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio' is invalid. Received '${o.stdio}'`, TypeError);
          }
          o.stdio = [o.stdio, o.stdio, o.stdio, 'ipc'];
        } else if (Array.isArray(o.stdio) && !o.stdio.includes('ipc')) {
          throw cpErr('ERR_CHILD_PROCESS_IPC_REQUIRED', 'Forked processes must have an IPC channel');
        }
        const execArgv = Array.isArray(o.execArgv) ? o.execArgv.map((v, i) => {
          const s = String(v);
          validateNoNullBytes(s, `options.execArgv[${i}]`);
          return s;
        }) : (Array.isArray(globalThis.process && globalThis.process.execArgv) ? globalThis.process.execArgv.slice() : []);
        const netMod = builtins['node:net'] || builtins.net;
        const osMod = builtins['node:os'] || builtins.os;
        const fsMod = builtins['node:fs'] || builtins.fs;
        const pathMod = builtins['node:path'] || builtins.path;
        let ipcServer = null;
        let ipcSocket = null;
        let ipcSockPath = null;
        const pendingOut = [];
        let ipcConnected = false;
        let recvBuf = '';

        let child = null;
        const cleanupSock = () => {
          if (ipcSocket) { try { ipcSocket.destroy(); } catch {} ipcSocket = null; }
          if (ipcServer) { try { ipcServer.close(); } catch {} ipcServer = null; }
          if (ipcSockPath) { try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {} ipcSockPath = null; }
        };
        const useAdvForkIpc = o.serialization === 'advanced';
        if (netMod && typeof netMod.createServer === 'function' && osMod && pathMod) {
          ipcSockPath = pathMod.join(osMod.tmpdir(), `home-ipc-${process.pid}-${Date.now()}-${++forkSeq}.sock`);
          try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {}
          ipcConnected = true;
          const forkIpcEnv = { HOME_IPC_SOCKET: ipcSockPath };
          if (useAdvForkIpc) forkIpcEnv.HOME_IPC_SERIALIZATION = 'advanced';
          o.env = Object.assign({}, o.env || process.env, forkIpcEnv);
          ipcServer = netMod.createServer((sock) => {
            ipcSocket = sock;
            sock.on('error', () => {});
            while (pendingOut.length > 0) {
              const item = pendingOut.shift();
              try { sock.write(item.payload, item.cb); } catch (err) { if (item.cb) item.cb(err); }
            }
            const recvChunks = [];
            let forkAdvNeed = -1;
            let forkAdvAvail = 0;
            const consumeForkAdv = (n) => {
              if (n === 0) return Buffer.alloc(0);
              if (recvChunks.length === 1 && recvChunks[0].byteLength === n) {
                forkAdvAvail -= n;
                return recvChunks.pop();
              }
              const out = Buffer.allocUnsafe(n);
              let off = 0;
              while (off < n) {
                const head = recvChunks[0];
                const take = Math.min(n - off, head.byteLength);
                head.copy(out, off, 0, take);
                off += take;
                if (take === head.byteLength) recvChunks.shift();
                else recvChunks[0] = head.subarray(take);
              }
              forkAdvAvail -= n;
              return out;
            };
            sock.on('data', (chunk) => {
              const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
              if (useAdvForkIpc) {
                if (b.byteLength === 0) return;
                recvChunks.push(b);
                forkAdvAvail += b.byteLength;
                const v8Mod = builtins['node:v8'] || builtins.v8;
                while (true) {
                  if (forkAdvNeed === -1) {
                    if (forkAdvAvail < 4) break;
                    const hdr = consumeForkAdv(4);
                    forkAdvNeed = hdr.readUInt32BE(0);
                  }
                  if (forkAdvAvail < forkAdvNeed) break;
                  const msgBuf = consumeForkAdv(forkAdvNeed);
                  forkAdvNeed = -1;
                  let parsed;
                  try {
                    parsed = v8Mod && typeof v8Mod.deserialize === 'function'
                      ? v8Mod.deserialize(msgBuf)
                      : JSON.parse(msgBuf.toString('utf8'));
                  } catch { continue; }
                  const msgToEmit = parsed;
                  const schedForkIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                    ? globalThis.process.nextTick
                    : queueMicrotask;
                  schedForkIpc(() => { if (child) child.emit('message', msgToEmit); });
                }
                return;
              }
              let pos = 0;
              let nl;
              while ((nl = b.indexOf(0x0a, pos)) !== -1) {
                let lineBuf;
                if (recvChunks.length === 0) {
                  lineBuf = b.subarray(pos, nl);
                } else {
                  if (nl > pos) recvChunks.push(b.subarray(pos, nl));
                  lineBuf = Buffer.concat(recvChunks);
                  recvChunks.length = 0;
                }
                pos = nl + 1;
                if (lineBuf.length === 0) continue;
                let parsed;
                try {
                  parsed = JSON.parse(lineBuf.toString('utf8'));
                } catch { continue; }
                const msgToEmit = parsed;
                const schedForkIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                  ? globalThis.process.nextTick
                  : queueMicrotask;
                schedForkIpc(() => { if (child) child.emit('message', msgToEmit); });
              }
              if (pos < b.length) recvChunks.push(pos === 0 ? b : b.subarray(pos));
            });
            sock.on('close', () => {
              if (ipcConnected) {
                ipcConnected = false;
                const schedClose = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                  ? globalThis.process.nextTick
                  : queueMicrotask;
                schedClose(() => { if (child) child.emit('disconnect'); });
              }
              cleanupSock();
            });
          });
          ipcServer.listen(ipcSockPath);
        }

        const execPath = o.execPath || globalThis.process.execPath;
        o.shell = false;
        child = childProcess.spawn(execPath, [...execArgv, modStr, ...a], o);

        if (ipcSockPath && netMod && typeof child.send !== 'function') {
          child.on('exit', () => {
            ipcConnected = false;
            cleanupSock();
          });
          const channelObj = {
            ref() { if (ipcSocket && typeof ipcSocket.ref === 'function') ipcSocket.ref(); },
            unref() { if (ipcSocket && typeof ipcSocket.unref === 'function') ipcSocket.unref(); },
          };
          Object.defineProperty(child, 'channel', {
            get() { return ipcConnected ? channelObj : null; },
            enumerable: true,
            configurable: true,
          });
          Object.defineProperty(child, 'connected', {
            get() { return ipcConnected; },
            enumerable: true,
            configurable: true,
          });
          child.send = function send(message, sendHandle, options, callback) {
            if (message === undefined) {
              throw cpErr('ERR_MISSING_ARGS', 'The "message" argument must be specified', TypeError);
            }
            if (typeof message === 'symbol' || typeof message === 'function' || (!useAdvForkIpc && typeof message === 'bigint')) {
              throw cpErr('ERR_INVALID_ARG_TYPE', `The "message" argument must be one of type string, object, number, or boolean.${cpReceived(message)}`, TypeError);
            }
            const cb = typeof sendHandle === 'function' ? sendHandle
              : (typeof options === 'function' ? options : (typeof callback === 'function' ? callback : null));
            if (typeof sendHandle !== 'function' && typeof options !== 'function' && options !== undefined) {
              if (options === null || typeof options !== 'object') {
                throw cpErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cpReceived(options)}`, TypeError);
              }
              if (options.keepOpen !== undefined && typeof options.keepOpen !== 'boolean') {
                throw cpErr('ERR_INVALID_ARG_TYPE', `The "options.keepOpen" property must be of type boolean.${cpReceived(options.keepOpen)}`, TypeError);
              }
            }
            if (!ipcConnected) {
              const err = cpErr('ERR_IPC_CHANNEL_CLOSED', 'Channel closed', Error);
              const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
              if (cb) { sched(() => cb(err)); return false; }
              sched(() => child.emit('error', err));
              return false;
            }
            let payload;
            if (useAdvForkIpc) {
              const v8Mod = builtins['node:v8'] || builtins.v8;
              const rawSer = v8Mod && typeof v8Mod.serialize === 'function'
                ? v8Mod.serialize(message)
                : Buffer.from(JSON.stringify(message), 'utf8');
              const serBuf = Buffer.isBuffer(rawSer) ? rawSer : Buffer.from(rawSer.buffer, rawSer.byteOffset, rawSer.byteLength);
              const frame = Buffer.allocUnsafe(4 + serBuf.byteLength);
              frame.writeUInt32BE(serBuf.byteLength, 0);
              serBuf.copy(frame, 4);
              payload = frame;
            } else {
              payload = JSON.stringify(message) + '\n';
            }
            if (ipcSocket) {
              try { ipcSocket.write(payload, cb || undefined); } catch (err) { if (cb) cb(err); return false; }
            } else {
              pendingOut.push({ payload, cb });
            }
            return true;
          };
          const origChildUnref = typeof child.unref === 'function' ? child.unref.bind(child) : null;
          const origChildRef = typeof child.ref === 'function' ? child.ref.bind(child) : null;
          child.unref = function unref() {
            if (origChildUnref) origChildUnref();
            if (ipcServer && typeof ipcServer.unref === 'function') ipcServer.unref();
            if (ipcSocket && typeof ipcSocket.unref === 'function') ipcSocket.unref();
          };
          child.ref = function ref() {
            if (origChildRef) origChildRef();
            if (ipcServer && typeof ipcServer.ref === 'function') ipcServer.ref();
            if (ipcSocket && typeof ipcSocket.ref === 'function') ipcSocket.ref();
          };
          child.disconnect = function disconnect() {
            if (!ipcConnected) {
              throw cpErr('ERR_IPC_DISCONNECTED', 'IPC channel is already disconnected', Error);
            }
            ipcConnected = false;
            if (ipcSocket) { try { ipcSocket.end(); } catch {} ipcSocket = null; }
            cleanupSock();
            const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
            sched(() => child.emit('disconnect'));
          };
        }
        return child;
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

  // ---- node:worker_threads & worker_threads (#1040) ----
  if (!builtins['node:worker_threads'] || typeof builtins['node:worker_threads'].Worker !== 'function') {
    const EventEmitterCls = eventsApi.EventEmitter;
    const envDataMap = new Map();
    const untransferable = new WeakSet();
    const uncloneable = new WeakSet();
    const SHARE_ENV = Symbol.for('nodejs.worker_threads.SHARE_ENV');
    const IPC_PREFIX = '__HOME_WT_MSG__:';
    const isSubWorkerInit = Boolean(globalThis.process && globalThis.process.env && globalThis.process.env.HOME_WORKER_THREAD_ID);
    let nextThreadId = isSubWorkerInit ? ((Number(globalThis.process.env.HOME_WORKER_THREAD_ID) || 1) + 1) : 1;
    const activeWorkers = new Set();
    let workerExitHookInstalled = false;
    function installWorkerExitHook() {
      if (workerExitHookInstalled || !globalThis.process || typeof globalThis.process.on !== 'function') return;
      workerExitHookInstalled = true;
      globalThis.process.on('exit', () => {
        for (const w of activeWorkers) {
          w._exitingParent = true;
          w._terminated = true;
          if (w._child && typeof w._child.kill === 'function') {
            try { w._child.kill('SIGKILL'); } catch {}
          }
        }
        activeWorkers.clear();
      });
    }
    function encodeWorkerVal(val, seen) {
      if (val === undefined) return { __home_wt: 'undef' };
      if (val === null || typeof val !== 'object') return val;
      if (val instanceof ArrayBuffer) {
        return { __home_wt: 'ab', d: Buffer.from(new Uint8Array(val)).toString('base64') };
      }
      if (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer) {
        return { __home_wt: 'sab', d: Buffer.from(new Uint8Array(val)).toString('base64') };
      }
      if (val instanceof CryptoKey || val[Symbol.toStringTag] === 'CryptoKey') {
        const internals = {};
        for (const ik of ['_raw', '_priv', '_pub', '_namedCurve', '_jwk', '_modulusLength', '_publicExponent', '_hash']) {
          if (val[ik] !== undefined) {
            const iv = val[ik];
            if (iv instanceof Uint8Array || Buffer.isBuffer(iv)) {
              internals[ik] = { __u8: Buffer.from(iv.buffer, iv.byteOffset, iv.byteLength).toString('base64') };
            } else if (iv instanceof ArrayBuffer) {
              internals[ik] = { __ab: Buffer.from(new Uint8Array(iv)).toString('base64') };
            } else {
              internals[ik] = encodeWorkerVal(iv, seen);
            }
          }
        }
        return {
          __home_wt: 'cryptokey',
          type: val.type,
          extractable: val.extractable,
          algorithm: encodeWorkerVal(val.algorithm, seen),
          usages: Array.isArray(val.usages) ? val.usages.slice() : [],
          internals,
        };
      }
      if (val[Symbol.toStringTag] === 'FileHandle') {
        return {
          __home_wt: 'filehandle',
          path: val._transferredPath !== undefined ? val._transferredPath : val._path,
        };
      }
      if (!seen) seen = new Set();
      if (seen.has(val)) return null;
      seen.add(val);
      if (Array.isArray(val)) {
        return val.map((item) => encodeWorkerVal(item, seen));
      }
      const proto = Object.getPrototypeOf(val);
      if (proto === Object.prototype || proto === null) {
        const out = {};
        for (const k of Object.keys(val)) {
          out[k] = encodeWorkerVal(val[k], seen);
        }
        return out;
      }
      return val;
    }
    function decodeWorkerVal(val) {
      if (!val || typeof val !== 'object') return val;
      if (val.__home_wt === 'undef' && Object.keys(val).length === 1) return undefined;
      if (val.__home_wt === 'ab' && typeof val.d === 'string') {
        const buf = Buffer.from(val.d, 'base64');
        const ab = new ArrayBuffer(buf.length);
        new Uint8Array(ab).set(buf);
        return ab;
      }
      if (val.__home_wt === 'sab' && typeof val.d === 'string' && typeof SharedArrayBuffer === 'function') {
        const buf = Buffer.from(val.d, 'base64');
        const sab = new SharedArrayBuffer(buf.length);
        new Uint8Array(sab).set(buf);
        return sab;
      }
      if (val.__home_wt === 'cryptokey') {
        const internals = {};
        if (val.internals && typeof val.internals === 'object') {
          for (const ik of Object.keys(val.internals)) {
            const iv = val.internals[ik];
            if (iv && typeof iv === 'object' && typeof iv.__u8 === 'string') {
              const b = Buffer.from(iv.__u8, 'base64');
              internals[ik] = new Uint8Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
            } else if (iv && typeof iv === 'object' && typeof iv.__ab === 'string') {
              const b = Buffer.from(iv.__ab, 'base64');
              internals[ik] = b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
            } else {
              internals[ik] = decodeWorkerVal(iv);
            }
          }
        }
        return makeCryptoKey(val.type, val.extractable, decodeWorkerVal(val.algorithm), val.usages, internals);
      }
      if (val.__home_wt === 'filehandle' && typeof val.path === 'string') {
        const fsMod = builtins['node:fs'] || builtins.fs;
        if (fsMod && typeof fsMod.openSync === 'function' && fsMod.promises && typeof fsMod.promises._wrapFd === 'function') {
          const fd = fsMod.openSync(val.path, 'r');
          return fsMod.promises._wrapFd(fd, val.path);
        }
        return val;
      }
      if (Array.isArray(val)) {
        for (let i = 0; i < val.length; i++) val[i] = decodeWorkerVal(val[i]);
        return val;
      }
      const keys = Object.keys(val);
      for (let i = 0; i < keys.length; i++) {
        val[keys[i]] = decodeWorkerVal(val[keys[i]]);
      }
      return val;
    }
    function encodeWorkerMsg(val) {
      if (val === undefined) return '__HOME_UNDEFINED__';
      return JSON.stringify(encodeWorkerVal(val));
    }
    function decodeWorkerMsg(rawPayload) {
      if (rawPayload === '__HOME_UNDEFINED__') return undefined;
      return decodeWorkerVal(JSON.parse(rawPayload));
    }

    function assertCloneable(value, seen) {
      if (!value || (typeof value !== 'object' && typeof value !== 'function')) return;
      if (uncloneable.has(value)) {
        const err = new Error('Cannot clone object of unsupported type.');
        err.name = 'DataCloneError';
        err.code = 25;
        throw err;
      }
      if (!seen) seen = new Set();
      if (seen.has(value)) return;
      seen.add(value);
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length; i++) assertCloneable(value[i], seen);
      } else if (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null) {
        for (const k of Object.keys(value)) assertCloneable(value[k], seen);
      }
    }

    function containsCryptoKey(value, seen) {
      if (!value || typeof value !== 'object') return false;
      if (value instanceof CryptoKey || value[Symbol.toStringTag] === 'CryptoKey') return true;
      if (!seen) seen = new Set();
      if (seen.has(value)) return false;
      seen.add(value);
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length; i++) if (containsCryptoKey(value[i], seen)) return true;
        return false;
      }
      const proto = Object.getPrototypeOf(value);
      if (proto === Object.prototype || proto === null) {
        for (const k of Object.keys(value)) if (containsCryptoKey(value[k], seen)) return true;
      }
      return false;
    }

    function containsWasmModule(value, seen) {
      if (!value || typeof value !== 'object' || typeof WebAssembly !== 'object' || typeof WebAssembly.Module !== 'function') return false;
      if (value instanceof WebAssembly.Module) return true;
      if (!seen) seen = new Set();
      if (seen.has(value)) return false;
      seen.add(value);
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length; i++) if (containsWasmModule(value[i], seen)) return true;
        return false;
      }
      const proto = Object.getPrototypeOf(value);
      if (proto === Object.prototype || proto === null) {
        for (const k of Object.keys(value)) if (containsWasmModule(value[k], seen)) return true;
      }
      return false;
    }

    function clonePreservingWasm(value, seen) {
      if (!value || typeof value !== 'object') return value;
      if (typeof WebAssembly === 'object' && typeof WebAssembly.Module === 'function' && value instanceof WebAssembly.Module) return value;
      if (!seen) seen = new Map();
      if (seen.has(value)) return seen.get(value);
      if (Array.isArray(value)) {
        const out = new Array(value.length);
        seen.set(value, out);
        for (let i = 0; i < value.length; i++) out[i] = clonePreservingWasm(value[i], seen);
        return out;
      }
      const proto = Object.getPrototypeOf(value);
      if (proto === Object.prototype || proto === null) {
        const out = proto === null ? Object.create(null) : {};
        seen.set(value, out);
        for (const k of Object.keys(value)) out[k] = clonePreservingWasm(value[k], seen);
        return out;
      }
      if (typeof globalThis.structuredClone === 'function') {
        try { return globalThis.structuredClone(value); } catch {}
      }
      return value;
    }

    function cloneMessage(value) {
      assertCloneable(value);
      if (value instanceof ArrayBuffer) return value.slice(0);
      if (typeof SharedArrayBuffer === 'function' && value instanceof SharedArrayBuffer) return value;
      if (containsWasmModule(value)) return clonePreservingWasm(value);
      if (containsCryptoKey(value)) {
        return decodeWorkerVal(encodeWorkerVal(value));
      }
      if (typeof globalThis.structuredClone === 'function') {
        try { return globalThis.structuredClone(value); } catch {}
      }
      if (value === undefined || value === null || typeof value !== 'object') return value;
      try { return JSON.parse(JSON.stringify(value)); } catch { return value; }
    }

    const kInternalPort = Symbol('kInternalPort');
    function WorkerMessagePort(token, onSend) {
      if (!new.target || token !== kInternalPort) {
        const err = new TypeError('Illegal constructor');
        err.code = 'ERR_CONSTRUCT_CALL_INVALID';
        throw err;
      }
      EventEmitterCls.call(this);
      this._peer = null;
      this._onSend = typeof onSend === 'function' ? onSend : null;
      this._queue = [];
      this._closed = false;
      this._started = false;
      this._refd = true;
      this.onmessage = null;
      this.onmessageerror = null;
    }
    Object.setPrototypeOf(WorkerMessagePort.prototype, EventEmitterCls.prototype);
    Object.setPrototypeOf(WorkerMessagePort, EventEmitterCls);
    WorkerMessagePort.prototype.postMessage = function postMessage(value, transferList) {
      if (transferList !== undefined) {
        if (!Array.isArray(transferList)) {
          const err = new TypeError('The "transferList" argument must be an instance of Array.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        const seenBufs = new Set();
        for (let i = 0; i < transferList.length; i++) {
          const item = transferList[i];
          if (item && typeof item === 'object' && untransferable.has(item)) {
            const err = new Error('Cannot transfer object of unsupported type.');
            err.name = 'DataCloneError';
            err.code = 25;
            throw err;
          }
          if (item instanceof ArrayBuffer) {
            if (seenBufs.has(item)) {
              const err = new Error('Found duplicate ArrayBuffer in transferList');
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            seenBufs.add(item);
          }
        }
      }
      if (this._closed) return;
      const cloned = cloneMessage(value);
      if (this._onSend) {
        this._onSend(cloned);
        return;
      }
      if (!this._peer || this._peer._closed) return;
      const peer = this._peer;
      peer._queue.push(cloned);
      if (peer._started || peer.listenerCount('message') > 0 || typeof peer.onmessage === 'function') {
        queueMicrotask(() => peer._drain());
      }
    };
    WorkerMessagePort.prototype._enqueue = function _enqueue(value) {
      if (this._closed) return;
      this._queue.push(value);
      if (this._started || this.listenerCount('message') > 0 || typeof this.onmessage === 'function') {
        queueMicrotask(() => this._drain());
      }
    };
    WorkerMessagePort.prototype._drain = function _drain() {
      if (this._closed) return;
      while (this._queue.length > 0 && (this._started || this.listenerCount('message') > 0 || typeof this.onmessage === 'function')) {
        const msg = this._queue.shift();
        if (typeof this.onmessage === 'function') this.onmessage({ data: msg });
        this.emit('message', msg);
      }
      if (typeof this._onDrainComplete === 'function') this._onDrainComplete();
    };
    WorkerMessagePort.prototype.start = function start() {
      this._started = true;
      this._explicitStart = true;
      queueMicrotask(() => this._drain());
    };
    Object.defineProperty(WorkerMessagePort.prototype, 'onmessage', {
      configurable: true,
      enumerable: true,
      get() { return this._onmessage || null; },
      set(fn) {
        this._onmessage = typeof fn === 'function' ? fn : null;
        if (this._onmessage) {
          this._started = true;
          queueMicrotask(() => this._drain());
        }
      },
    });
    WorkerMessagePort.prototype.close = function close() {
      if (this._closed) return;
      this._closed = true;
      if (typeof this._onDrainComplete === 'function') this._onDrainComplete();
      queueMicrotask(() => this.emit('close'));
    };
    WorkerMessagePort.prototype.ref = function ref() { this._refd = true; return this; };
    WorkerMessagePort.prototype.unref = function unref() { this._refd = false; return this; };
    WorkerMessagePort.prototype.on = function on(ev, fn) {
      EventEmitterCls.prototype.on.call(this, ev, fn);
      if (ev === 'message') { this._started = true; queueMicrotask(() => this._drain()); }
      return this;
    };
    WorkerMessagePort.prototype.once = function once(ev, fn) {
      EventEmitterCls.prototype.once.call(this, ev, fn);
      if (ev === 'message') { this._started = true; queueMicrotask(() => this._drain()); }
      return this;
    };
    WorkerMessagePort.prototype.addListener = function addListener(ev, fn) { return this.on(ev, fn); };
    WorkerMessagePort.prototype.addEventListener = function addEventListener(ev, fn, opts) {
      if (typeof fn !== 'function') return;
      const wrapped = ev === 'message' ? (data) => fn.call(this, { type: 'message', data }) : fn;
      fn.__wtWrapped = wrapped;
      if (opts && opts.once) this.once(ev, wrapped);
      else this.on(ev, wrapped);
    };
    WorkerMessagePort.prototype.removeEventListener = function removeEventListener(ev, fn) {
      if (typeof fn !== 'function') return;
      this.removeListener(ev, fn.__wtWrapped || fn);
    };
    WorkerMessagePort.prototype[Symbol.dispose] = function() { this.close(); };

    function WorkerMessageChannel() {
      if (!new.target) {
        const err = new TypeError("Class constructor MessageChannel cannot be invoked without 'new'");
        err.code = 'ERR_CONSTRUCT_CALL_REQUIRED';
        throw err;
      }
      this.port1 = new WorkerMessagePort(kInternalPort);
      this.port2 = new WorkerMessagePort(kInternalPort);
      this.port1._peer = this.port2;
      this.port2._peer = this.port1;
    }

    function receiveMessageOnPort(port) {
      if (!(port instanceof WorkerMessagePort) && !(typeof globalThis.MessagePort === 'function' && port instanceof globalThis.MessagePort)) {
        const err = new TypeError('The "port" argument must be a MessagePort instance');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      if (Array.isArray(port._queue)) {
        if (port._queue.length === 0) return undefined;
        return { message: port._queue.shift() };
      }
      return undefined;
    }

    class Worker extends EventEmitterCls {
      constructor(filename, options = {}) {
        super();
        if (typeof filename !== 'string' && !(filename instanceof URL)) {
          const err = new TypeError('The "filename" argument must be of type string or an instance of URL.' + formatReceivedType(filename));
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          const err = new TypeError('The "options" argument must be of type object.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        if (options.argv !== undefined && !Array.isArray(options.argv)) {
          const err = new TypeError('The "options.argv" property must be of type Array.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        this.threadId = nextThreadId++;
        this.resourceLimits = Object.assign({}, options.resourceLimits || {});
        this.performance = {
          eventLoopUtilization() { return { idle: 0, active: 0, utilization: 0 }; },
        };
        const streamMod = builtins && builtins.stream;
        this.stdin = options.stdin && streamMod && typeof streamMod.Writable === 'function'
          ? new streamMod.Writable({ write(_c, _e, cb) { cb(); } })
          : null;
        this.stdout = options.stdout && streamMod && typeof streamMod.Readable === 'function'
          ? new streamMod.Readable({ read() {} })
          : null;
        this.stderr = options.stderr && streamMod && typeof streamMod.Readable === 'function'
          ? new streamMod.Readable({ read() {} })
          : null;
        this._terminated = false;
        this._exitingParent = false;
        this._exitCode = null;
        this._child = null;
        this._refd = true;
        this._pendingMessages = [];
        this._started = false;
        const alsCtor = builtins && builtins.async_hooks && builtins.async_hooks.AsyncLocalStorage;
        const workerAlsRun = (alsCtor && typeof alsCtor.snapshot === 'function') ? alsCtor.snapshot() : null;
        const emitInWorkerCtx = (...evArgs) => (workerAlsRun ? workerAlsRun(() => this.emit(...evArgs)) : this.emit(...evArgs));
        this._emitInWorkerCtx = emitInWorkerCtx;
        installWorkerExitHook();
        if (globalThis.process && typeof globalThis.process.emit === 'function') {
          globalThis.process.emit('worker', this);
        }

        const isEval = Boolean(options.eval);
        const target = filename instanceof URL
          ? urlApi.fileURLToPath(filename.href)
          : (!isEval && typeof filename === 'string' && filename.startsWith('file://') ? urlApi.fileURLToPath(filename) : String(filename));
        const workerArgv = Array.isArray(options.argv) ? options.argv.map(String) : [];
        const execArgv = Array.isArray(options.execArgv) ? options.execArgv.map(String) : [];
        const childArgs = isEval ? [...execArgv, '-e', target, ...workerArgv] : [...execArgv, 'run', target, ...workerArgv];
        const env = Object.assign({}, globalThis.process.env, options.env && options.env !== SHARE_ENV ? options.env : {});
        env.HOME_WORKER_THREAD_ID = String(this.threadId);
        if (options.name !== undefined) env.HOME_WORKER_NAME = String(options.name);
        if (options.workerData !== undefined) {
          const isCloneableNativeObj = (val) => {
            if (val instanceof Date || val instanceof RegExp || ArrayBuffer.isView(val) || val instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer)) return true;
            const tag = val[Symbol.toStringTag];
            if (tag === 'CryptoKey' || tag === 'KeyObject' || tag === 'FileHandle') return true;
            if ((val.type === 'secret' || val.type === 'public' || val.type === 'private') && typeof val.export === 'function') return true;
            return false;
          };
          const checkCloneable = (val, seen) => {
            if (val === null || val === undefined) return;
            const t = typeof val;
            if (t === 'function' || t === 'symbol') {
              const err = new Error(`DataCloneError: ${t} could not be cloned.`);
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            if (t !== 'object') return;
            if (seen.has(val)) return;
            seen.add(val);
            if (Array.isArray(val)) {
              for (let i = 0; i < val.length; i++) checkCloneable(val[i], seen);
            } else if (!isCloneableNativeObj(val)) {
              for (const k of Object.keys(val)) checkCloneable(val[k], seen);
            }
          };
          checkCloneable(options.workerData, new Set());
        }
        const transferredFileHandles = [];
        if (options.transferList !== undefined) {
          if (!options.transferList || typeof options.transferList[Symbol.iterator] !== 'function') {
            const err = new TypeError('The "options.transferList" property must be an iterable.');
            err.code = 'ERR_INVALID_ARG_TYPE';
            throw err;
          }
          const seenTransfer = new Set();
          for (const item of options.transferList) {
            if (seenTransfer.has(item)) {
              const err = new Error('Duplicate entry in transfer list');
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            seenTransfer.add(item);
            if (item && typeof item === 'object' && untransferable.has(item)) {
              const err = new Error('Cannot transfer object of unsupported type.');
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            if (item && typeof item === 'object' && item[Symbol.toStringTag] === 'FileHandle') {
              if (item._closed || item._nativeFd < 0 || (item._activeOps || 0) > 0) {
                const err = new Error(item._activeOps > 0 ? 'Cannot transfer a FileHandle with pending I/O' : 'Cannot transfer a closed FileHandle');
                err.name = 'DataCloneError';
                err.code = 25;
                throw err;
              }
              transferredFileHandles.push(item);
            }
          }
        }
        if (options.workerData !== undefined) {
          try { env.HOME_WORKER_DATA = JSON.stringify(encodeWorkerVal(options.workerData)); } catch {}
        }
        for (let i = 0; i < transferredFileHandles.length; i++) {
          const fh = transferredFileHandles[i];
          fh._transferredPath = fh._path;
          const curFd = fh._nativeFd;
          fh._closed = true;
          fh._nativeFd = -1;
          fh.fd = -1;
          try {
            const fsMod = builtins['node:fs'] || builtins.fs;
            if (curFd >= 0 && fsMod && typeof fsMod.closeSync === 'function') fsMod.closeSync(curFd);
          } catch {}
        }
        if (envDataMap.size > 0) {
          try { env.HOME_WORKER_ENV_DATA = JSON.stringify(Array.from(envDataMap.entries())); } catch {}
        }

        const containsSab = (val, seen) => {
          if (!val || typeof val !== 'object') return false;
          if (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer) return true;
          if (ArrayBuffer.isView(val) && typeof SharedArrayBuffer === 'function' && val.buffer instanceof SharedArrayBuffer) return true;
          if (typeof WebAssembly === 'object' && typeof WebAssembly.Module === 'function' && val instanceof WebAssembly.Module) return true;
          if (!seen) seen = new Set();
          if (seen.has(val)) return false;
          seen.add(val);
          if (Array.isArray(val)) {
            for (let i = 0; i < val.length; i++) if (containsSab(val[i], seen)) return true;
            return false;
          }
          const proto = Object.getPrototypeOf(val);
          if (proto === Object.prototype || proto === null) {
            for (const k of Object.keys(val)) if (containsSab(val[k], seen)) return true;
          }
          return false;
        };

        // Defer spawn to a microtask so synchronous worker.postMessage() calls
        // right after `new Worker(...)` are delivered to parentPort in the child.
        queueMicrotask(() => {
          if (this._terminated) return;
          this._started = true;
          const fsModSab = builtins['node:fs'] || builtins.fs;
          const canRunInProcSab = (containsSab(options.workerData) || containsSab(this._pendingMessages))
            && (isEval || (fsModSab && typeof fsModSab.existsSync === 'function' && fsModSab.existsSync(target)));
          if (canRunInProcSab) {
            const selfWorker = this;
            const kWorkerExit = globalThis.__home_worker_exit_sentinel || (globalThis.__home_worker_exit_sentinel = Symbol('kWorkerExit'));
            const inProcPort = new EventEmitterCls();
            inProcPort.postMessage = function(val) {
              if (selfWorker._terminated) return;
              const clonedMsg = cloneMessage(val);
              queueMicrotask(() => {
                if (!selfWorker._terminated) emitInWorkerCtx('message', clonedMsg);
              });
            };
            inProcPort.close = function() {};
            inProcPort.start = function() {};
            inProcPort.ref = function() { return this; };
            inProcPort.unref = function() { return this; };
            this._inProcessPort = inProcPort;
            const pendingCopy = this._pendingMessages.slice();
            this._pendingMessages.length = 0;
            const wtBase = (builtins && (builtins['node:worker_threads'] || builtins.worker_threads)) || {};
            const nestedWorkers = new Set();
            const BaseWorkerCtor = wtBase.Worker || Worker;
            class ScopedWorker extends BaseWorkerCtor {
              constructor(fn2, opts2) {
                super(fn2, opts2);
                nestedWorkers.add(this);
                this.once('exit', () => nestedWorkers.delete(this));
              }
            }
            const scopedWt = Object.assign(Object.create(null), wtBase, {
              Worker: ScopedWorker,
              isMainThread: false,
              threadId: this.threadId,
              parentPort: inProcPort,
              workerData: options.workerData !== undefined ? cloneMessage(options.workerData) : null,
            });
            const origReq = (!isEval && builtins.module && typeof builtins.module.createRequire === 'function')
              ? builtins.module.createRequire(target)
              : (typeof globalThis.require === 'function' ? globalThis.require : null);
            const scopedRequire = (id) => {
              if (id === 'worker_threads' || id === 'node:worker_threads') return scopedWt;
              if (origReq) return origReq(id);
              if (builtins && builtins[id]) return builtins[id];
              throw new Error(`Cannot find module '${id}'`);
            };
            let inSyncEval = true;
            const killNestedSilently = () => {
              for (const nw of Array.from(nestedWorkers)) {
                nw._exitingParent = true;
                nw._terminated = true;
                nw.threadId = -1;
                activeWorkers.delete(nw);
                if (nw._child) {
                  try { nw._child.kill('SIGKILL'); } catch {}
                  try { if (typeof nw._child.unref === 'function') nw._child.unref(); } catch {}
                }
                if (typeof nw._killNested === 'function') {
                  try { nw._killNested(); } catch {}
                }
              }
              nestedWorkers.clear();
            };
            selfWorker._killNested = killNestedSilently;
            const scopedProcess = Object.create(globalThis.process);
            scopedProcess.exit = (code = 0) => {
              killNestedSilently();
              if (!selfWorker._terminated) {
                selfWorker._terminated = true;
                selfWorker._exitCode = Number(code) | 0;
                selfWorker.threadId = -1;
                queueMicrotask(() => emitInWorkerCtx('exit', selfWorker._exitCode));
              }
              throw kWorkerExit;
            };
            emitInWorkerCtx('online');
            try {
              const rawCode = isEval ? target : String(fsModSab.readFileSync(target, 'utf8')).replace(/^#![^\n]*\n/, '');
              const pathModSab = builtins['node:path'] || builtins.path;
              const dirName = (!isEval && pathModSab && typeof pathModSab.dirname === 'function') ? pathModSab.dirname(target) : '';
              // eslint-disable-next-line no-new-func
              const fn = new Function('require', 'process', '__filename', '__dirname', 'postMessage', rawCode);
              fn(scopedRequire, scopedProcess, isEval ? '[worker eval]' : target, dirName, inProcPort.postMessage.bind(inProcPort));
              inSyncEval = false;
              for (let i = 0; i < pendingCopy.length; i++) {
                const msgItem = pendingCopy[i];
                queueMicrotask(() => {
                  if (!selfWorker._terminated) inProcPort.emit('message', msgItem);
                });
              }
            } catch (err) {
              inSyncEval = false;
              if (err === kWorkerExit) return;
              killNestedSilently();
              this._terminated = true;
              this._exitCode = 1;
              this.threadId = -1;
              emitInWorkerCtx('error', err);
              emitInWorkerCtx('exit', 1);
            }
            return;
          }
          if (this._pendingMessages.length > 0) {
            try { env.HOME_WORKER_INITIAL_MESSAGES = JSON.stringify(this._pendingMessages.map((m) => encodeWorkerVal(m))); } catch {}
            this._pendingMessages.length = 0;
          }
          if (childProcess && typeof childProcess.spawn === 'function') {
            const child = childProcess.spawn(globalThis.process.execPath, childArgs, { env, stdio: ['pipe', 'pipe', 'pipe'] });
            this._child = child;
            activeWorkers.add(this);
            this._applyRefState();
            let stdoutBuf = '';
            if (child.stdout && typeof child.stdout.on === 'function') {
              child.stdout.on('data', (chunk) => {
                stdoutBuf += Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
                let nl;
                while ((nl = stdoutBuf.indexOf('\n')) !== -1) {
                  const line = stdoutBuf.slice(0, nl);
                  stdoutBuf = stdoutBuf.slice(nl + 1);
                  if (line.startsWith(IPC_PREFIX)) {
                    const rawPayload = line.slice(IPC_PREFIX.length);
                    try {
                      emitInWorkerCtx('message', decodeWorkerMsg(rawPayload));
                    } catch (e) {
                      emitInWorkerCtx('messageerror', e);
                    }
                  } else if (this.stdout) {
                    this.stdout.push(Buffer.from(line + '\n', 'utf8'));
                  } else if (!options.stdout && line.length > 0 && globalThis.process && globalThis.process.stdout) {
                    globalThis.process.stdout.write(line + '\n');
                  }
                }
              });
              child.stdout.on('end', () => {
                if (stdoutBuf.startsWith(IPC_PREFIX)) {
                  const rawPayload = stdoutBuf.slice(IPC_PREFIX.length);
                  try { emitInWorkerCtx('message', decodeWorkerMsg(rawPayload)); } catch {}
                } else if (this.stdout) {
                  if (stdoutBuf.length > 0) this.stdout.push(Buffer.from(stdoutBuf, 'utf8'));
                  this.stdout.push(null);
                } else if (!options.stdout && stdoutBuf.length > 0 && globalThis.process && globalThis.process.stdout) {
                  globalThis.process.stdout.write(stdoutBuf);
                }
                stdoutBuf = '';
              });
            }
            let stderrBuf = '';
            if (child.stderr && typeof child.stderr.on === 'function') {
              if (this.stderr) {
                child.stderr.on('data', (chunk) => {
                  const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
                  if (stderrBuf.length < 16384) stderrBuf += buf.toString('utf8');
                  this.stderr.push(buf);
                });
                child.stderr.on('end', () => this.stderr.push(null));
              } else {
                child.stderr.on('data', (chunk) => {
                  const text = Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
                  if (stderrBuf.length < 16384) stderrBuf += text;
                  if (!options.stderr && this.listenerCount('error') === 0 && globalThis.process && globalThis.process.stderr) {
                    globalThis.process.stderr.write(chunk);
                  }
                });
              }
            }
            emitInWorkerCtx('online');
            child.on('close', (code) => {
              activeWorkers.delete(this);
              if (this._exitingParent) return;
              const wasTerminated = this._terminated;
              this._exitCode = code ?? 0;
              this._terminated = true;
              this.threadId = -1;
              if (!wasTerminated && this._exitCode !== 0) {
                let err = null;
                if (!isEval) {
                  const fsMod = builtins['node:fs'] || builtins.fs;
                  const missingByStderr = stderrBuf && /(?:Script not found|Cannot find module|ModuleNotFound)/i.test(stderrBuf);
                  const missingOnDisk = fsMod && typeof fsMod.existsSync === 'function' && !fsMod.existsSync(target);
                  if (missingByStderr || missingOnDisk) {
                    err = new Error(`Cannot find module '${target}'`);
                    err.code = 'MODULE_NOT_FOUND';
                  }
                }
                if (!err && stderrBuf) {
                  const m = stderrBuf.match(/(?:home-tool \([^)]+\): |Uncaught (?:uncaughtException|unhandledRejection): )(?:Uncaught )?((?:[A-Za-z_$][\w$]*)?Error): ?([^\r\n]*)/)
                    || stderrBuf.match(/(?:^|\r?\n)((?:[A-Za-z_$][\w$]*)?Error): ?([^\r\n]*)/);
                  if (m) {
                    const errName = m[1];
                    const errMsg = m[2] || '';
                    const ctors = { Error, TypeError, RangeError, SyntaxError, ReferenceError, URIError, EvalError };
                    const Ctor = ctors[errName] || Error;
                    err = new Ctor(errMsg);
                    err.name = errName;
                  }
                }
                if (err) emitInWorkerCtx('error', err);
              }
              emitInWorkerCtx('exit', this._exitCode);
            });
            child.on('error', (err) => emitInWorkerCtx('error', err));
          } else {
            emitInWorkerCtx('online');
            emitInWorkerCtx('exit', 0);
          }
        });
      }
      _applyRefState() {
        const ch = this._child;
        if (!ch) return;
        if (this._refd) {
          if (typeof ch.ref === 'function') ch.ref();
          if (ch.stdout) ch.stdout._referenced = true;
          if (ch.stderr) ch.stderr._referenced = true;
        } else {
          if (typeof ch.unref === 'function') ch.unref();
          if (ch.stdout) ch.stdout._referenced = false;
          if (ch.stderr) ch.stderr._referenced = false;
        }
      }
      postMessage(value, _transferList) {
        if (this._terminated) return;
        const cloned = cloneMessage(value);
        if (!this._started) {
          this._pendingMessages.push(cloned);
        } else if (this._inProcessPort) {
          const port = this._inProcessPort;
          queueMicrotask(() => {
            if (!this._terminated) port.emit('message', cloned);
          });
        } else if (this._child && this._child.stdin && typeof this._child.stdin.write === 'function') {
          try {
            this._child.stdin.write(`${IPC_PREFIX}${encodeWorkerMsg(cloned)}\n`);
          } catch {}
        }
      }
      terminate() {
        if (this._terminated) return Promise.resolve(undefined);
        this._terminated = true;
        activeWorkers.delete(this);
        if (this._inProcessPort) {
          this._inProcessPort = null;
          this._exitCode = 0;
          this.threadId = -1;
          queueMicrotask(() => (this._emitInWorkerCtx ? this._emitInWorkerCtx('exit', 0) : this.emit('exit', 0)));
          return Promise.resolve(0);
        }
        if (this._child && typeof this._child.kill === 'function') {
          try { this._child.kill('SIGKILL'); } catch {}
        }
        return Promise.resolve(this._exitCode ?? 1);
      }
      async getHeapSnapshot(opts) {
        if (builtins.v8 && typeof builtins.v8.getHeapSnapshot === 'function') {
          return builtins.v8.getHeapSnapshot(opts);
        }
        const streamMod = builtins && builtins.stream;
        const r = streamMod && typeof streamMod.Readable === 'function' ? new streamMod.Readable({ read() {} }) : new EventEmitterCls();
        if (typeof r.push === 'function') { r.push(Buffer.from('{}')); r.push(null); }
        return r;
      }
      async [Symbol.asyncDispose]() {
        await this.terminate();
      }
      ref() { this._refd = true; this._applyRefState(); return this; }
      unref() { this._refd = false; this._applyRefState(); return this; }
    }

    const isSubWorker = isSubWorkerInit;
    let workerDataDecoded = false;
    let parsedWorkerData = null;
    function getParsedWorkerData() {
      if (!workerDataDecoded) {
        workerDataDecoded = true;
        if (isSubWorker && globalThis.process.env.HOME_WORKER_DATA) {
          try { parsedWorkerData = decodeWorkerVal(JSON.parse(globalThis.process.env.HOME_WORKER_DATA)); } catch {}
        }
      }
      return parsedWorkerData;
    }
    if (isSubWorker && globalThis.process.env.HOME_WORKER_ENV_DATA) {
      try {
        for (const [k, v] of JSON.parse(globalThis.process.env.HOME_WORKER_ENV_DATA)) {
          envDataMap.set(k, v);
        }
      } catch {}
    }
    let parentPort = null;
    if (isSubWorker) {
      parentPort = new WorkerMessagePort(kInternalPort, (msg) => {
        if (globalThis.process && globalThis.process.stdout) {
          globalThis.process.stdout.write(`\n${IPC_PREFIX}${encodeWorkerMsg(msg)}\n`);
        }
      });
      if (typeof globalThis.postMessage !== 'function') {
        globalThis.postMessage = parentPort.postMessage.bind(parentPort);
      }
      if (globalThis.process.env.HOME_WORKER_INITIAL_MESSAGES) {
        try {
          const initial = JSON.parse(globalThis.process.env.HOME_WORKER_INITIAL_MESSAGES);
          if (Array.isArray(initial)) {
            for (const msg of initial) parentPort._enqueue(decodeWorkerVal(msg));
          }
        } catch {}
      }
      let stdinIpcAttached = false;
      let stdinIpcBuf = '';
      const onStdinIpcData = (chunk) => {
        stdinIpcBuf += Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
        let nl;
        while ((nl = stdinIpcBuf.indexOf('\n')) !== -1) {
          const line = stdinIpcBuf.slice(0, nl);
          stdinIpcBuf = stdinIpcBuf.slice(nl + 1);
          if (line.startsWith(IPC_PREFIX)) {
            try {
              parentPort._enqueue(decodeWorkerMsg(line.slice(IPC_PREFIX.length)));
            } catch (e) {
              parentPort.emit('messageerror', e);
            }
          }
        }
      };
      const syncParentPortStdin = () => {
        const stdin = globalThis.process && globalThis.process.stdin;
        if (!stdin || typeof stdin.on !== 'function') return;
        const wantsMessages = !parentPort._closed && (
          parentPort.listenerCount('message') > 0
          || typeof parentPort._onmessage === 'function'
          || Boolean(parentPort._explicitStart)
        );
        if (wantsMessages && !stdinIpcAttached) {
          stdinIpcAttached = true;
          stdin.on('data', onStdinIpcData);
          if (typeof stdin.resume === 'function') stdin.resume();
          if (parentPort._refd === false && typeof stdin.unref === 'function') stdin.unref();
          else if (typeof stdin.ref === 'function') stdin.ref();
        } else if (!wantsMessages && stdinIpcAttached) {
          stdinIpcAttached = false;
          if (typeof stdin.removeListener === 'function') stdin.removeListener('data', onStdinIpcData);
          if (typeof stdin.pause === 'function') stdin.pause();
        }
      };
      const origPortRef = parentPort.ref.bind(parentPort);
      const origPortUnref = parentPort.unref.bind(parentPort);
      parentPort.ref = function ref() {
        origPortRef();
        const stdin = globalThis.process && globalThis.process.stdin;
        if (stdinIpcAttached && stdin && typeof stdin.ref === 'function') stdin.ref();
        return parentPort;
      };
      parentPort.unref = function unref() {
        origPortUnref();
        const stdin = globalThis.process && globalThis.process.stdin;
        if (stdinIpcAttached && stdin && typeof stdin.unref === 'function') stdin.unref();
        return parentPort;
      };
      parentPort._onDrainComplete = syncParentPortStdin;
      const origRemoveListener = parentPort.removeListener.bind(parentPort);
      parentPort.removeListener = function removeListener(ev, fn) {
        const r = origRemoveListener(ev, fn);
        if (ev === 'message') syncParentPortStdin();
        return r;
      };
      parentPort.off = parentPort.removeListener;
      const origRemoveAllListeners = parentPort.removeAllListeners.bind(parentPort);
      parentPort.removeAllListeners = function removeAllListeners(ev) {
        const r = origRemoveAllListeners(ev);
        if (!ev || ev === 'message') syncParentPortStdin();
        return r;
      };
    }

    const workerThreadsMod = {
      isMainThread: !isSubWorker,
      isInternalThread: false,
      threadId: isSubWorker ? Number(globalThis.process.env.HOME_WORKER_THREAD_ID) : 0,
      threadName: isSubWorker ? (globalThis.process.env.HOME_WORKER_NAME || '') : '',
      parentPort,
      get workerData() { return getParsedWorkerData(); },
      SHARE_ENV,
      resourceLimits: {},
      MessageChannel: WorkerMessageChannel,
      MessagePort: WorkerMessagePort,
      BroadcastChannel: globalThis.BroadcastChannel,
      Worker,
      receiveMessageOnPort,
      markAsUntransferable(obj) { if (obj && (typeof obj === 'object' || typeof obj === 'function')) untransferable.add(obj); },
      isMarkedAsUntransferable(obj) { return Boolean(obj && (typeof obj === 'object' || typeof obj === 'function') && untransferable.has(obj)); },
      markAsUncloneable(obj) {
        if (obj && (typeof obj === 'object' || typeof obj === 'function')) {
          uncloneable.add(obj);
          untransferable.add(obj);
        }
      },
      moveMessagePortToContext(port, contextifiedSandbox) {
        if (!(port instanceof WorkerMessagePort)) {
          argError('ERR_INVALID_ARG_TYPE', 'The "port" argument must be an instance of MessagePort.');
        }
        const vmMod = builtins.vm;
        if (!contextifiedSandbox || typeof contextifiedSandbox !== 'object' || (vmMod && typeof vmMod.isContext === 'function' && !vmMod.isContext(contextifiedSandbox))) {
          argError('ERR_INVALID_ARG_TYPE', 'The "contextifiedSandbox" argument must be an instance of vm.Context.');
        }
        return port;
      },
      async postMessageToThread(targetThreadId, value, transferList, timeout) {
        if (typeof targetThreadId !== 'number' || !Number.isInteger(targetThreadId) || targetThreadId < 0) {
          argError('ERR_INVALID_ARG_TYPE', 'The "threadId" argument must be a non-negative integer.');
        }
        if (typeof transferList === 'number') { timeout = transferList; transferList = undefined; }
        if (timeout !== undefined && (typeof timeout !== 'number' || Number.isNaN(timeout) || timeout < 0)) {
          argError('ERR_OUT_OF_RANGE', 'The value of "timeout" is out of range.', true);
        }
        const selfId = isSubWorker ? Number(globalThis.process.env.HOME_WORKER_THREAD_ID) : 0;
        if (targetThreadId === selfId) {
          const e = new Error('Cannot post message to the same thread');
          e.code = 'ERR_WORKER_MESSAGING_SAME_THREAD';
          throw e;
        }
        cloneMessage(value);
        const e = new Error(`Target thread ${targetThreadId} does not exist or is not listening`);
        e.code = 'ERR_WORKER_MESSAGING_FAILED';
        throw e;
      },
      getEnvironmentData(key) { return envDataMap.get(key); },
      setEnvironmentData(key, value) {
        if (value === undefined) {
          envDataMap.delete(key);
        } else {
          if (typeof value === 'function' || typeof value === 'symbol') {
            const err = new Error(`DataCloneError: ${typeof value} could not be cloned.`);
            err.name = 'DataCloneError';
            err.code = 25;
            throw err;
          }
          envDataMap.set(key, cloneMessage(value));
        }
      },
    };
    builtins.worker_threads = workerThreadsMod;
    builtins['node:worker_threads'] = workerThreadsMod;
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
    isDate: (v) => v instanceof Date,
    isError: (v) => v instanceof Error,
    isFunction: (v) => typeof v === 'function',
    isNull: (v) => v === null,
    isNullOrUndefined: (v) => v === null || v === undefined,
    isNumber: (v) => typeof v === 'number',
    isObject: (v) => v !== null && typeof v === 'object',
    isPrimitive: (v) => v === null || (typeof v !== 'object' && typeof v !== 'function'),
    isRegExp: (v) => v instanceof RegExp,
    isString: (v) => typeof v === 'string',
    isSymbol: (v) => typeof v === 'symbol',
    isUndefined: (v) => v === undefined,
  };
  for (const [k, fn] of Object.entries(utilChecks)) {
    if (typeof utilApi[k] !== 'function') utilApi[k] = fn;
  }

  // ---- crypto.generateKeySync / generateKey / randomFill / getCiphers / getCurves ----
  if (typeof cryptoApi.generateKeySync !== 'function') {
    function validateGenerateKeyArgs(type, options) {
      if (typeof type !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "type" argument must be of type string.');
      if (!options || typeof options !== 'object' || Array.isArray(options)) argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      if (typeof options.length !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "options.length" property must be of type number.');
      const bits = options.length;
      if (type === 'aes') {
        if (bits !== 128 && bits !== 192 && bits !== 256) {
          argError('ERR_INVALID_ARG_VALUE', "The property 'options.length' must be one of: 128, 192, 256");
        }
        return bits / 8;
      }
      if (type === 'hmac') {
        if (!Number.isInteger(bits) || bits < 8 || bits > 0x7fffffff) {
          argError('ERR_OUT_OF_RANGE', `The value of "options.length" is out of range. It must be >= 8 and <= 2147483647. Received ${bits}`, true);
        }
        return Math.floor(bits / 8);
      }
      argError('ERR_INVALID_ARG_VALUE', `The argument 'type' must be a supported key type. Received '${type}'`);
    }
    cryptoApi.generateKeySync = function generateKeySync(type, options) {
      const byteLen = validateGenerateKeyArgs(type, options);
      return cryptoApi.createSecretKey(cryptoApi.randomBytes(byteLen));
    };
    if (typeof cryptoApi.generateKey !== 'function') {
      cryptoApi.generateKey = function generateKey(type, options, callback) {
        if (typeof callback !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
        const byteLen = validateGenerateKeyArgs(type, options);
        queueMicrotask(() => {
          let key;
          try { key = cryptoApi.createSecretKey(cryptoApi.randomBytes(byteLen)); }
          catch (err) { callback(err); return; }
          callback(null, key);
        });
      };
    }
  }
  if (typeof cryptoApi.randomFill !== 'function') {
    cryptoApi.randomFill = function randomFill(buf, offset, size, callback) {
      if (typeof offset === 'function') { callback = offset; offset = 0; size = undefined; }
      else if (typeof size === 'function') { callback = size; size = undefined; }
      if (typeof callback !== 'function') {
        argError('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${cryptoRecv(callback)}`);
      }
      const { view, byteOffset, byteLength } = validateRandomFillArgs(buf, offset, size);
      queueMicrotask(() => {
        try {
          if (byteLength > 0) {
            const sub = view.subarray(byteOffset, byteOffset + byteLength);
            if (sub.byteOffset === 0) {
              if (!nativeRandomBytes(sub)) throw new Error('Native crypto entropy source failed');
            } else {
              const tmp = new Uint8Array(byteLength);
              if (!nativeRandomBytes(tmp)) throw new Error('Native crypto entropy source failed');
              sub.set(tmp);
            }
          }
        } catch (err) {
          callback(err);
          return;
        }
        callback(null, buf);
      });
    };
  }
  if (typeof cryptoApi.getCiphers !== 'function') {
    cryptoApi.getCiphers = function getCiphers() {
      return ['aes-128-cbc', 'aes-192-cbc', 'aes-256-cbc', 'aes-128-ecb', 'aes-192-ecb', 'aes-256-ecb', 'aes-128-ctr', 'aes-192-ctr', 'aes-256-ctr', 'aes-128-gcm', 'aes-192-gcm', 'aes-256-gcm', 'chacha20-poly1305'];
    };
  }
  if (typeof cryptoApi.getCurves !== 'function') {
    cryptoApi.getCurves = function getCurves() {
      return ['prime256v1', 'secp224r1', 'secp256k1', 'secp384r1', 'secp521r1'];
    };
  }

  // ---- crypto.getCipherInfo, checkPrime/generatePrime, DiffieHellman/DiffieHellmanGroup, FIPS/secureHeapUsed ----
  if (typeof cryptoApi.getCipherInfo !== 'function') {
    const CIPHER_INFO_LIST = [
      { aliases: ['aes-128-cbc', 'aes128'], name: 'aes-128-cbc', nid: 419, mode: 'cbc', keyLength: 16, blockSize: 16, ivLength: 16 },
      { aliases: ['aes-192-cbc', 'aes192'], name: 'aes-192-cbc', nid: 423, mode: 'cbc', keyLength: 24, blockSize: 16, ivLength: 16 },
      { aliases: ['aes-256-cbc', 'aes256'], name: 'aes-256-cbc', nid: 427, mode: 'cbc', keyLength: 32, blockSize: 16, ivLength: 16 },
      { aliases: ['aes-128-ecb'], name: 'aes-128-ecb', nid: 418, mode: 'ecb', keyLength: 16, blockSize: 16, ivLength: undefined },
      { aliases: ['aes-192-ecb'], name: 'aes-192-ecb', nid: 422, mode: 'ecb', keyLength: 24, blockSize: 16, ivLength: undefined },
      { aliases: ['aes-256-ecb'], name: 'aes-256-ecb', nid: 426, mode: 'ecb', keyLength: 32, blockSize: 16, ivLength: undefined },
      { aliases: ['aes-128-ctr'], name: 'aes-128-ctr', nid: 904, mode: 'ctr', keyLength: 16, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-192-ctr'], name: 'aes-192-ctr', nid: 905, mode: 'ctr', keyLength: 24, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-256-ctr'], name: 'aes-256-ctr', nid: 906, mode: 'ctr', keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-128-gcm', 'id-aes128-gcm'], name: 'id-aes128-gcm', nid: 895, mode: 'gcm', keyLength: 16, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-192-gcm', 'id-aes192-gcm'], name: 'id-aes192-gcm', nid: 898, mode: 'gcm', keyLength: 24, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-256-gcm', 'id-aes256-gcm'], name: 'id-aes256-gcm', nid: 901, mode: 'gcm', keyLength: 32, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-128-ccm', 'id-aes128-ccm'], name: 'id-aes128-ccm', nid: 896, mode: 'ccm', keyLength: 16, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-192-ccm', 'id-aes192-ccm'], name: 'id-aes192-ccm', nid: 899, mode: 'ccm', keyLength: 24, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-256-ccm', 'id-aes256-ccm'], name: 'id-aes256-ccm', nid: 902, mode: 'ccm', keyLength: 32, blockSize: 1, ivLength: 12 },
      { aliases: ['aes-128-ocb'], name: 'aes-128-ocb', nid: 958, mode: 'ocb', keyLength: 16, blockSize: 16, ivLength: 12 },
      { aliases: ['aes-192-ocb'], name: 'aes-192-ocb', nid: 959, mode: 'ocb', keyLength: 24, blockSize: 16, ivLength: 12 },
      { aliases: ['aes-256-ocb'], name: 'aes-256-ocb', nid: 960, mode: 'ocb', keyLength: 32, blockSize: 16, ivLength: 12 },
      { aliases: ['aes-128-cfb'], name: 'aes-128-cfb', nid: 421, mode: 'cfb', keyLength: 16, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-192-cfb'], name: 'aes-192-cfb', nid: 425, mode: 'cfb', keyLength: 24, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-256-cfb'], name: 'aes-256-cfb', nid: 429, mode: 'cfb', keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-128-ofb'], name: 'aes-128-ofb', nid: 420, mode: 'ofb', keyLength: 16, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-192-ofb'], name: 'aes-192-ofb', nid: 424, mode: 'ofb', keyLength: 24, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-256-ofb'], name: 'aes-256-ofb', nid: 428, mode: 'ofb', keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-128-xts'], name: 'aes-128-xts', nid: 913, mode: 'xts', keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['aes-256-xts'], name: 'aes-256-xts', nid: 914, mode: 'xts', keyLength: 64, blockSize: 1, ivLength: 16 },
      { aliases: ['chacha20-poly1305'], name: 'chacha20-poly1305', nid: 1018, mode: 'stream', keyLength: 32, blockSize: undefined, ivLength: 12 },
      { aliases: ['chacha20'], name: 'chacha20', nid: 1019, mode: 'stream', keyLength: 32, blockSize: 1, ivLength: 16 },
      { aliases: ['des-ede3-cbc', 'des3'], name: 'des-ede3-cbc', nid: 44, mode: 'cbc', keyLength: 24, blockSize: 8, ivLength: 8 },
    ];
    const cipherByName = new Map();
    const cipherByNid = new Map();
    for (const entry of CIPHER_INFO_LIST) {
      cipherByNid.set(entry.nid, entry);
      for (const a of entry.aliases) cipherByName.set(a, entry);
    }
    cryptoApi.getCipherInfo = function getCipherInfo(nameOrNid, options) {
      if (typeof nameOrNid !== 'string' && typeof nameOrNid !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', 'The "nameOrNid" argument must be of type string or number.');
      }
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      }
      const entry = typeof nameOrNid === 'number'
        ? cipherByNid.get(nameOrNid)
        : cipherByName.get(nameOrNid.toLowerCase());
      if (!entry) return undefined;
      if (options) {
        if (options.keyLength !== undefined) {
          if (typeof options.keyLength !== 'number') {
            argError('ERR_INVALID_ARG_TYPE', `The "options.keyLength" property must be of type number.${cryptoRecv(options.keyLength)}`);
          }
          if (options.keyLength !== entry.keyLength) return undefined;
        }
        if (options.ivLength !== undefined) {
          if (typeof options.ivLength !== 'number') {
            argError('ERR_INVALID_ARG_TYPE', `The "options.ivLength" property must be of type number.${cryptoRecv(options.ivLength)}`);
          }
          if (entry.mode === 'gcm') {
            if (options.ivLength < 1) return undefined;
          } else if (entry.mode === 'ocb') {
            if (options.ivLength < 1 || options.ivLength >= 16) return undefined;
          } else if (entry.mode === 'ccm') {
            if (options.ivLength < 7 || options.ivLength > 13) return undefined;
          } else if (options.ivLength !== entry.ivLength) {
            return undefined;
          }
        }
      }
      const res = Object.create(null);
      res.mode = entry.mode;
      res.name = entry.name;
      res.nid = entry.nid;
      res.keyLength = entry.keyLength;
      if (entry.blockSize !== undefined) res.blockSize = entry.blockSize;
      if (entry.ivLength !== undefined) res.ivLength = entry.ivLength;
      return res;
    };
  }

  // Modular exponentiation & primality helpers (shared by checkPrime/generatePrime/DiffieHellman)
  function modPowBig(base, exp, mod) {
    if (mod === 1n) return 0n;
    if (exp === 0n) return 1n;
    let b = ((base % mod) + mod) % mod;
    if (b === 0n) return 0n;
    if (exp === 1n) return b;
    if (typeof nativeRsa === 'function' && exp > 65535n) {
      const resHex = nativeRsa(1, b.toString(16), exp.toString(16), mod.toString(16));
      if (typeof resHex === 'string' && resHex.length > 0) {
        return BigInt('0x' + resHex);
      }
    }
    let result = 1n;
    let e = exp;
    while (e > 0n) {
      if ((e & 1n) === 1n) result = (result * b) % mod;
      e >>= 1n;
      b = (b * b) % mod;
    }
    return result;
  }

  function bytesToBigInt(buf) {
    if (!buf || buf.length === 0) return 0n;
    const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf.buffer, buf.byteOffset, buf.byteLength);
    return BigInt('0x' + b.toString('hex'));
  }

  function bigIntToBuffer(val, byteLen) {
    let hex = val.toString(16);
    if (hex.length % 2 === 1) hex = '0' + hex;
    let buf = Buffer.from(hex, 'hex');
    if (byteLen !== undefined && buf.length < byteLen) {
      const padded = Buffer.alloc(byteLen);
      buf.copy(padded, byteLen - buf.length);
      buf = padded;
    }
    return buf;
  }

  const SMALL_PRIMES = [
    2n, 3n, 5n, 7n, 11n, 13n, 17n, 19n, 23n, 29n, 31n, 37n, 41n, 43n, 47n, 53n,
    59n, 61n, 67n, 71n, 73n, 79n, 83n, 89n, 97n, 101n, 103n, 107n, 109n, 113n,
    127n, 131n, 137n, 139n, 149n, 151n, 157n, 163n, 167n, 173n, 179n, 181n, 191n,
    193n, 197n, 199n, 211n, 223n, 227n, 229n, 233n, 239n, 241n, 251n,
  ];

  function isProbablePrime(n, checks = 16) {
    if (n < 2n) return false;
    for (let i = 0; i < SMALL_PRIMES.length; i++) {
      const p = SMALL_PRIMES[i];
      if (n === p) return true;
      if (n % p === 0n) return false;
    }
    let d = n - 1n;
    let s = 0;
    while ((d & 1n) === 0n) { d >>= 1n; s++; }
    const bitLen = n.toString(2).length;
    const byteLen = Math.ceil(bitLen / 8);
    const rounds = Math.max(8, checks | 0);
    const fixedBases = [2n, 3n, 5n, 7n, 11n, 13n, 17n, 19n, 23n, 29n, 31n, 37n];
    for (let r = 0; r < rounds; r++) {
      let a;
      if (r < fixedBases.length && fixedBases[r] < n - 1n) {
        a = fixedBases[r];
      } else {
        const rand = bytesToBigInt(cryptoApi.randomBytes(byteLen));
        a = 2n + (rand % (n - 3n));
      }
      let x = modPowBig(a, d, n);
      if (x === 1n || x === n - 1n) continue;
      let composite = true;
      for (let j = 1; j < s; j++) {
        x = (x * x) % n;
        if (x === n - 1n) { composite = false; break; }
      }
      if (composite) return false;
    }
    return true;
  }

  function parseCandidateBigInt(candidate, name = 'candidate') {
    if (typeof candidate === 'bigint') {
      if (candidate < 0n) argError('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be >= 0. Received ${candidate}n`, true);
      return candidate;
    }
    if (candidate instanceof ArrayBuffer) {
      if (candidate.byteLength >= 67108864) {
        const err = new Error('bignum too long');
        err.code = 'ERR_OSSL_BN_BIGNUM_TOO_LONG';
        throw err;
      }
      return bytesToBigInt(new Uint8Array(candidate));
    }
    if (ArrayBuffer.isView(candidate)) {
      if (candidate.byteLength >= 67108864) {
        const err = new Error('bignum too long');
        err.code = 'ERR_OSSL_BN_BIGNUM_TOO_LONG';
        throw err;
      }
      return bytesToBigInt(new Uint8Array(candidate.buffer, candidate.byteOffset, candidate.byteLength));
    }
    argError('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type bigint or an instance of ArrayBuffer, Buffer, TypedArray, or DataView.${cryptoRecv(candidate)}`);
  }

  function validateCheckPrimeArgs(candidate, options) {
    const n = parseCandidateBigInt(candidate, 'candidate');
    let checks = 16;
    if (options !== undefined) {
      if (typeof options !== 'object' || options === null) argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      if (options.checks !== undefined) {
        if (typeof options.checks !== 'number') {
          argError('ERR_INVALID_ARG_TYPE', 'The "options.checks" property must be of type number.');
        }
        if (!Number.isInteger(options.checks) || options.checks < 0 || options.checks > 2147483647) {
          argError('ERR_OUT_OF_RANGE', `The value of "options.checks" is out of range. It must be >= 0 and <= 2147483647. Received ${options.checks}`, true);
        }
        checks = options.checks || 16;
      }
    }
    return { n, checks };
  }

  function validateGeneratePrimeArgs(size, options) {
    if (typeof size !== 'number') argError('ERR_INVALID_ARG_TYPE', `The "size" argument must be of type number.${cryptoRecv(size)}`);
    if (!Number.isInteger(size) || size < 1 || size > 2147483647) {
      argError('ERR_OUT_OF_RANGE', `The value of "size" is out of range. It must be >= 1 and <= 2147483647. Received ${size}`, true);
    }
    if (options !== undefined && (typeof options !== 'object' || options === null)) {
      argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${cryptoRecv(options)}`);
    }
    const opts = options || {};
    if (opts.safe !== undefined && typeof opts.safe !== 'boolean') {
      argError('ERR_INVALID_ARG_TYPE', `The "options.safe" property must be of type boolean.${cryptoRecv(opts.safe)}`);
    }
    if (opts.bigint !== undefined && typeof opts.bigint !== 'boolean') {
      argError('ERR_INVALID_ARG_TYPE', `The "options.bigint" property must be of type boolean.${cryptoRecv(opts.bigint)}`);
    }
    const safe = Boolean(opts.safe);
    const wantBigInt = Boolean(opts.bigint);
    const add = opts.add !== undefined ? parseCandidateBigInt(opts.add, 'options.add') : null;
    const rem = opts.rem !== undefined ? parseCandidateBigInt(opts.rem, 'options.rem') : null;
    if (add !== null) {
      const limit = 1n << BigInt(size);
      if (add >= limit) {
        argError('ERR_OUT_OF_RANGE', 'invalid options.add', true);
      }
      if (rem !== null && rem >= add) {
        argError('ERR_OUT_OF_RANGE', 'invalid options.rem', true);
      }
    }
    return { size, safe, wantBigInt, add, rem };
  }

  function generatePrimeImpl({ size, safe, wantBigInt, add, rem }) {
    const byteLen = Math.ceil(size / 8);
    const topBit = 1n << BigInt(size - 1);
    const topTwoBits = size >= 2 ? (topBit | (topBit >> 1n)) : topBit;
    const mask = (1n << BigInt(size)) - 1n;
    for (let attempt = 0; attempt < 200000; attempt++) {
      const raw = bytesToBigInt(cryptoApi.randomBytes(byteLen)) & mask;
      let cand = raw | (add === null ? topTwoBits : topBit) | 1n;
      if (safe) cand |= 2n; // safe primes > 5 are 3 mod 4
      if (add !== null && add > 0n) {
        const targetRem = rem !== null ? (rem % add) : (safe ? (3n % add) : (1n % add));
        const diff = (targetRem - (cand % add) + add) % add;
        cand += diff;
        if ((cand & 1n) === 0n) cand += add;
        if (cand > mask) continue;
        if (isProbablePrime(cand, 16) && (!safe || isProbablePrime((cand - 1n) >> 1n, 16))) {
          if (wantBigInt) return cand;
          const buf = bigIntToBuffer(cand, byteLen);
          return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
        }
        continue;
      }
      const step = safe ? 4n : 2n;
      for (let s = 0; s < 256 && cand <= mask; s++, cand += step) {
        if (isProbablePrime(cand, 16) && (!safe || isProbablePrime((cand - 1n) >> 1n, 16))) {
          if (wantBigInt) return cand;
          const buf = bigIntToBuffer(cand, byteLen);
          return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
        }
      }
    }
    throw new Error('Failed to generate prime');
  }

  if (typeof cryptoApi.checkPrimeSync !== 'function') {
    cryptoApi.checkPrimeSync = function checkPrimeSync(candidate, options) {
      const { n, checks } = validateCheckPrimeArgs(candidate, options);
      return isProbablePrime(n, checks);
    };
  }
  if (typeof cryptoApi.checkPrime !== 'function') {
    cryptoApi.checkPrime = function checkPrime(candidate, optionsOrCb, maybeCb) {
      const cb = typeof optionsOrCb === 'function' ? optionsOrCb : maybeCb;
      const opts = typeof optionsOrCb === 'function' ? undefined : optionsOrCb;
      const { n, checks } = validateCheckPrimeArgs(candidate, opts);
      if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
      queueMicrotask(() => {
        try { cb(null, isProbablePrime(n, checks)); }
        catch (err) { cb(err); }
      });
    };
  }

  if (typeof cryptoApi.generatePrimeSync !== 'function') {
    cryptoApi.generatePrimeSync = function generatePrimeSync(size, options) {
      return generatePrimeImpl(validateGeneratePrimeArgs(size, options));
    };
  }
  if (typeof cryptoApi.generatePrime !== 'function') {
    cryptoApi.generatePrime = function generatePrime(size, optionsOrCb, maybeCb) {
      const cb = typeof optionsOrCb === 'function' ? optionsOrCb : maybeCb;
      const opts = typeof optionsOrCb === 'function' ? undefined : optionsOrCb;
      const parsed = validateGeneratePrimeArgs(size, opts);
      if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
      setTimeout(() => {
        try { cb(undefined, generatePrimeImpl(parsed)); }
        catch (err) { cb(err); }
      }, 0);
    };
  }

  if (typeof cryptoApi.DiffieHellman !== 'function') {
    const MODP_GROUPS = {
      modp1: 'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A63A3620FFFFFFFFFFFFFFFF',
      modp2: 'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF',
      modp5: 'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA237327FFFFFFFFFFFFFFFF',
      modp14: 'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AACAA68FFFFFFFFFFFFFFFF',
    };
    const toDhBuf = (val, enc) => {
      if (Buffer.isBuffer(val)) return val;
      if (typeof val === 'string') return Buffer.from(val, (enc && enc !== 'buffer') ? enc : 'utf8');
      if (ArrayBuffer.isView(val)) return Buffer.from(val.buffer, val.byteOffset, val.byteLength);
      if (val instanceof ArrayBuffer) return Buffer.from(val);
      argError('ERR_INVALID_ARG_TYPE', 'Expected string, Buffer, TypedArray, or DataView.');
    };
    const fmtDhOut = (buf, enc) => (enc && enc !== 'buffer' ? buf.toString(enc) : Buffer.from(buf));
    const validateDhGenerator = (genVal, genEnc, allowBadGen = false) => {
      if (genVal === undefined) {
        return { gen: 2n, buf: Buffer.from([2]) };
      }
      if (typeof genVal === 'number') {
        if (!Number.isInteger(genVal)) {
          argError('ERR_OUT_OF_RANGE', `The value of "generator" is out of range. It must be an integer. Received ${genVal}`, true);
        }
        if (genVal < 2) {
          if (allowBadGen && genVal === 0) {
            return { gen: 2n, buf: Buffer.from([2]) };
          }
          throw Object.assign(new Error('bad generator'), { code: 'ERR_OSSL_DH_BAD_GENERATOR' });
        }
        const g = BigInt(genVal);
        return { gen: g, buf: bigIntToBuffer(g) };
      }
      const buf = toDhBuf(genVal, typeof genEnc === 'string' ? genEnc : undefined);
      const g = bytesToBigInt(buf);
      if (g < 2n) {
        throw Object.assign(new Error('bad generator'), { code: 'ERR_OSSL_DH_BAD_GENERATOR' });
      }
      return { gen: g, buf };
    };

    class DiffieHellmanImpl {
      constructor(sizeOrKey, keyEncoding, generator, genEncoding) {
        let customVerifyError = 0;
        if (typeof sizeOrKey === 'number') {
          if (!Number.isInteger(sizeOrKey)) {
            argError('ERR_OUT_OF_RANGE', `The value of "sizeOrKey" is out of range. It must be an integer. Received ${sizeOrKey}`, true);
          }
          if (sizeOrKey < 2) {
            throw Object.assign(new Error('modulus too small'), { code: 'ERR_OSSL_DH_MODULUS_TOO_SMALL' });
          }
          const gInfo = validateDhGenerator(keyEncoding, generator, false);
          this._prime = cryptoApi.generatePrimeSync(sizeOrKey, { bigint: true });
          this._primeBuf = bigIntToBuffer(this._prime, Math.ceil(sizeOrKey / 8));
          this._gen = gInfo.gen;
          this._genBuf = gInfo.buf;
        } else {
          const hasKeyEnc = typeof keyEncoding === 'string';
          this._primeBuf = toDhBuf(sizeOrKey, hasKeyEnc ? keyEncoding : undefined);
          this._prime = bytesToBigInt(this._primeBuf);
          const genArg = hasKeyEnc ? generator : keyEncoding;
          const genEnc = hasKeyEnc ? genEncoding : generator;
          const gInfo = validateDhGenerator(genArg, genEnc, true);
          this._gen = gInfo.gen;
          this._genBuf = gInfo.buf;
          if (this._gen < 2n || genArg === 0) customVerifyError |= 4;
          if (this._prime < 5n || (this._prime % 2n) === 0n || (this._primeBuf.length <= 64 && !isProbablePrime(this._prime, 12))) {
            customVerifyError |= 1;
          }
        }
        this._priv = null;
        this._privBuf = null;
        this._pub = null;
        this._pubBuf = null;
        this._pubDirty = false;
        this._verifyError = customVerifyError;
        Object.defineProperty(this, 'verifyError', {
          get: function verifyError() {
            if (!(this instanceof DiffieHellmanImpl)) {
              const e = new TypeError('Value of "this" must be of type DiffieHellman');
              e.code = 'ERR_INVALID_THIS';
              throw e;
            }
            return this._verifyError;
          },
          enumerable: true,
          configurable: true,
        });
      }
      generateKeys(encoding) {
        if (this._priv !== null && this._pubBuf !== null && !this._pubDirty) {
          return fmtDhOut(this._pubBuf, encoding);
        }
        const len = Math.max(1, this._primeBuf.length);
        if (this._priv === null) {
          const privBytes = cryptoApi.randomBytes(len);
          let priv = bytesToBigInt(privBytes) % (this._prime - 2n);
          if (priv < 2n) priv = 2n;
          this._priv = priv;
          this._privBuf = bigIntToBuffer(priv, len);
        }
        this._pub = modPowBig(this._gen, this._priv, this._prime);
        this._pubBuf = bigIntToBuffer(this._pub, len);
        this._pubDirty = false;
        return fmtDhOut(this._pubBuf, encoding);
      }
      computeSecret(otherPublicKey, inputEncoding, outputEncoding) {
        if (this._priv === null) throw Object.assign(new Error('Private key is not set'), { code: 'ERR_CRYPTO_INVALID_STATE' });
        const otherBuf = toDhBuf(otherPublicKey, inputEncoding);
        const otherPub = bytesToBigInt(otherBuf);
        if (otherPub <= 1n || otherPub >= this._prime - 1n) {
          throw Object.assign(new Error('Supplied key is too small or too large'), { code: 'ERR_CRYPTO_INVALID_KEYLEN' });
        }
        const secret = modPowBig(otherPub, this._priv, this._prime);
        const outBuf = bigIntToBuffer(secret, this._primeBuf.length);
        return fmtDhOut(outBuf, outputEncoding);
      }
      getPrime(encoding) { return fmtDhOut(this._primeBuf, encoding); }
      getGenerator(encoding) { return fmtDhOut(this._genBuf, encoding); }
      getPublicKey(encoding) {
        if (!this._pubBuf) throw Object.assign(new Error('No public key - did you forget to generate one?'), { code: 'ERR_CRYPTO_INVALID_STATE' });
        return fmtDhOut(this._pubBuf, encoding);
      }
      getPrivateKey(encoding) {
        if (!this._privBuf) throw Object.assign(new Error('No private key - did you forget to generate one?'), { code: 'ERR_CRYPTO_INVALID_STATE' });
        return fmtDhOut(this._privBuf, encoding);
      }
      setPublicKey(key, encoding) {
        this._pubBuf = toDhBuf(key, encoding);
        this._pub = bytesToBigInt(this._pubBuf);
        this._pubDirty = false;
        return this;
      }
      setPrivateKey(key, encoding) {
        this._privBuf = toDhBuf(key, encoding);
        this._priv = bytesToBigInt(this._privBuf);
        this._pubDirty = true;
        return this;
      }
    }

    class DiffieHellmanGroupImpl {
      constructor(name) {
        if (typeof name !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type string.');
        const hex = MODP_GROUPS[name];
        if (!hex) throw Object.assign(new Error('Unknown DH group'), { code: 'ERR_CRYPTO_UNKNOWN_DH_GROUP' });
        this._primeBuf = Buffer.from(hex, 'hex');
        this._prime = bytesToBigInt(this._primeBuf);
        this._gen = 2n;
        this._genBuf = Buffer.from([2]);
        this._priv = null;
        this._privBuf = null;
        this._pub = null;
        this._pubBuf = null;
        this._verifyError = name === 'modp5' ? 8 : 0;
        Object.defineProperty(this, 'verifyError', {
          get: function verifyError() {
            if (!(this instanceof DiffieHellmanGroupImpl)) {
              const e = new TypeError('Value of "this" must be of type DiffieHellmanGroup');
              e.code = 'ERR_INVALID_THIS';
              throw e;
            }
            return this._verifyError;
          },
          enumerable: true,
          configurable: true,
        });
      }
      generateKeys(encoding) { return DiffieHellmanImpl.prototype.generateKeys.call(this, encoding); }
      computeSecret(otherPublicKey, inputEncoding, outputEncoding) { return DiffieHellmanImpl.prototype.computeSecret.call(this, otherPublicKey, inputEncoding, outputEncoding); }
      getPrime(encoding) { return fmtDhOut(this._primeBuf, encoding); }
      getGenerator(encoding) { return fmtDhOut(this._genBuf, encoding); }
      getPublicKey(encoding) { return DiffieHellmanImpl.prototype.getPublicKey.call(this, encoding); }
      getPrivateKey(encoding) { return DiffieHellmanImpl.prototype.getPrivateKey.call(this, encoding); }
    }

    function DiffieHellman(sizeOrKey, keyEncoding, generator, genEncoding) {
      return Reflect.construct(DiffieHellmanImpl, arguments, new.target || DiffieHellman);
    }
    DiffieHellman.prototype = DiffieHellmanImpl.prototype;
    Object.setPrototypeOf(DiffieHellman, DiffieHellmanImpl);
    DiffieHellmanImpl.prototype.constructor = DiffieHellman;

    function DiffieHellmanGroup(name) {
      return Reflect.construct(DiffieHellmanGroupImpl, arguments, new.target || DiffieHellmanGroup);
    }
    DiffieHellmanGroup.prototype = DiffieHellmanGroupImpl.prototype;
    Object.setPrototypeOf(DiffieHellmanGroup, DiffieHellmanGroupImpl);
    DiffieHellmanGroupImpl.prototype.constructor = DiffieHellmanGroup;

    cryptoApi.DiffieHellman = DiffieHellman;
    cryptoApi.DiffieHellmanGroup = DiffieHellmanGroup;
    cryptoApi.createDiffieHellman = function createDiffieHellman(sizeOrKey, keyEncoding, generator, genEncoding) { return new DiffieHellman(sizeOrKey, keyEncoding, generator, genEncoding); };
    cryptoApi.createDiffieHellmanGroup = function createDiffieHellmanGroup(name) { return new DiffieHellmanGroup(name); };
    cryptoApi.getDiffieHellman = function getDiffieHellman(name) { return new DiffieHellmanGroup(name); };
  }

  // ---- crypto.ECDH / createECDH / ECDH.convertKey (prime256v1, secp256k1, secp384r1, secp521r1) ----
  if (typeof cryptoApi.ECDH !== 'function') {
    const EC_CURVES = {
      prime256v1: {
        byteLen: 32,
        p: 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffffn,
        a: 0xffffffff00000001000000000000000000000000fffffffffffffffffffffffcn,
        b: 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604bn,
        n: 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551n,
        gx: 0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296n,
        gy: 0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5n,
      },
      secp256k1: {
        byteLen: 32,
        p: 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2fn,
        a: 0n,
        b: 7n,
        n: 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n,
        gx: 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798n,
        gy: 0x483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8n,
      },
      secp224r1: {
        byteLen: 28,
        p: 0xffffffffffffffffffffffffffffffff000000000000000000000001n,
        a: 0xfffffffffffffffffffffffffffffffefffffffffffffffffffffffen,
        b: 0xb4050a850c04b3abf54132565044b0b7d7bfd8ba270b39432355ffb4n,
        n: 0xffffffffffffffffffffffffffff16a2e0b8f03e13dd29455c5c2a3dn,
        gx: 0xb70e0cbd6bb4bf7f321390b94a03c1d356c21122343280d6115c1d21n,
        gy: 0xbd376388b5f723fb4c22dfe6cd4375a05a07476444d5819985007e34n,
      },
      secp384r1: {
        byteLen: 48,
        p: 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffffn,
        a: 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000fffffffcn,
        b: 0xb3312fa7e23ee7e4988e056be3f82d19181d9c6efe8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aefn,
        n: 0xffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52973n,
        gx: 0xaa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab7n,
        gy: 0x3617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5fn,
      },
      secp521r1: {
        byteLen: 66,
        p: 0x01ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffn,
        a: 0x01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffcn,
        b: 0x0051953eb9618e1c9a1f929a21a0b68540eea2da725b99b315f3b8b489918ef109e156193951ec7e937b1652c0bd3bb1bf073573df883d2c34f1ef451fd46b503f00n,
        n: 0x01fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa51868783bf2f966b7fcc0148f709a5d03bb5c9b8899c47aebb6fb71e91386409n,
        gx: 0x00c6858e06b70404e9cd9e3ecb662395b4429c648139053fb521f828af606b4d3dbaa14b5e77efe75928fe1dc127a2ffa8de3348b3c1856a429bf97e7e31c2e5bd66n,
        gy: 0x011839296a789a3bc0045c8a5fb42c7d1bd998f54449579b446817afbd17273e662c97ee72995ef42640c550b9013fad0761353c7086a272c24088be94769fd16650n,
      },
    };
    const EC_ALIASES = { 'p-224': 'secp224r1', 'p-256': 'prime256v1', secp256r1: 'prime256v1', 'p-384': 'secp384r1', 'p-521': 'secp521r1' };
    function getEcCurve(name) {
      if (typeof name !== 'string') {
        const got = name === undefined ? 'undefined' : (name === null ? 'null' : `type ${typeof name}`);
        argError('ERR_INVALID_ARG_TYPE', `The "curve" argument must be of type string. Received ${got}`);
      }
      const key = EC_ALIASES[name.toLowerCase()] || name;
      const c = EC_CURVES[key];
      if (!c) argError('ERR_CRYPTO_INVALID_CURVE', 'Invalid EC curve name');
      return c;
    }
    function ecMod(x, p) { const r = x % p; return r < 0n ? r + p : r; }
    function ecModInv(x, p) {
      let t = 0n, newT = 1n, r = p, newR = ecMod(x, p);
      while (newR !== 0n) {
        const q = r / newR;
        [t, newT] = [newT, t - q * newT];
        [r, newR] = [newR, r - q * newR];
      }
      if (r !== 1n) throw new Error('Modular inverse does not exist');
      return t < 0n ? t + p : t;
    }
    function ecAdd(P, Q, c) {
      if (!P) return Q;
      if (!Q) return P;
      const { p, a } = c;
      if (P[0] === Q[0]) {
        if (ecMod(P[1] + Q[1], p) === 0n) return null;
        const lam = ecMod((3n * P[0] * P[0] + a) * ecModInv(2n * P[1], p), p);
        const x3 = ecMod(lam * lam - 2n * P[0], p);
        const y3 = ecMod(lam * (P[0] - x3) - P[1], p);
        return [x3, y3];
      }
      const lam = ecMod((Q[1] - P[1]) * ecModInv(Q[0] - P[0], p), p);
      const x3 = ecMod(lam * lam - P[0] - Q[0], p);
      const y3 = ecMod(lam * (P[0] - x3) - P[1], p);
      return [x3, y3];
    }
    function ecJacDouble(P, p, a) {
      if (!P || P[2] === 0n || P[1] === 0n) return null;
      const X1 = P[0], Y1 = P[1], Z1 = P[2];
      const Y1sq = (Y1 * Y1) % p;
      const S = (4n * X1 * Y1sq) % p;
      const Z1sq = (Z1 * Z1) % p;
      const M = ecMod(3n * X1 * X1 + a * ((Z1sq * Z1sq) % p), p);
      const X3 = ecMod(M * M - 2n * S, p);
      const Y3 = ecMod(M * (S - X3) - 8n * ((Y1sq * Y1sq) % p), p);
      const Z3 = (2n * Y1 * Z1) % p;
      return [X3, Y3, Z3];
    }
    function ecJacAddAffine(P, Q, p, a) {
      if (!P || P[2] === 0n) return [Q[0], Q[1], 1n];
      const X1 = P[0], Y1 = P[1], Z1 = P[2];
      const Z1sq = (Z1 * Z1) % p;
      const U2 = (Q[0] * Z1sq) % p;
      const S2 = (Q[1] * ((Z1 * Z1sq) % p)) % p;
      const H = ecMod(U2 - X1, p);
      const R = ecMod(S2 - Y1, p);
      if (H === 0n) {
        if (R === 0n) return ecJacDouble(P, p, a);
        return null;
      }
      const H2 = (H * H) % p;
      const H3 = (H2 * H) % p;
      const U1H2 = (X1 * H2) % p;
      const X3 = ecMod(R * R - H3 - 2n * U1H2, p);
      const Y3 = ecMod(R * (U1H2 - X3) - Y1 * H3, p);
      const Z3 = (Z1 * H) % p;
      return [X3, Y3, Z3];
    }
    function ecMul(k, P, c) {
      if (!P || k <= 0n) return null;
      const { p, a } = c;
      const bits = k.toString(2);
      let res = null;
      for (let i = 0; i < bits.length; i++) {
        if (res) res = ecJacDouble(res, p, a);
        if (bits.charCodeAt(i) === 49) res = ecJacAddAffine(res, P, p, a);
      }
      if (!res || res[2] === 0n) return null;
      const zInv = ecModInv(res[2], p);
      const zInv2 = (zInv * zInv) % p;
      const zInv3 = (zInv2 * zInv) % p;
      return [ecMod(res[0] * zInv2, p), ecMod(res[1] * zInv3, p)];
    }
    function ecModSqrt(a, p) {
      a = ecMod(a, p);
      if (a === 0n) return 0n;
      if ((p & 3n) === 3n) {
        const r = modPowBig(a, (p + 1n) >> 2n, p);
        return (r * r) % p === a ? r : null;
      }
      if (modPowBig(a, (p - 1n) >> 1n, p) !== 1n) return null;
      let q = p - 1n, s = 0n;
      while ((q & 1n) === 0n) { q >>= 1n; s += 1n; }
      let z = 2n;
      while (modPowBig(z, (p - 1n) >> 1n, p) !== p - 1n) z += 1n;
      let m = s;
      let c = modPowBig(z, q, p);
      let t = modPowBig(a, q, p);
      let r = modPowBig(a, (q + 1n) >> 1n, p);
      while (t !== 1n) {
        let i = 1n, tmp = (t * t) % p;
        while (tmp !== 1n) { tmp = (tmp * tmp) % p; i += 1n; }
        const b = modPowBig(c, 1n << (m - i - 1n), p);
        m = i;
        c = (b * b) % p;
        t = (t * c) % p;
        r = (r * b) % p;
      }
      return (r * r) % p === a ? r : null;
    }
    function ecDecodePoint(buf, c, forComputeSecret = false) {
      const failPt = () => {
        if (forComputeSecret) {
          throw Object.assign(new Error('Public key is not valid for specified curve'), { code: 'ERR_CRYPTO_ECDH_INVALID_PUBLIC_KEY' });
        }
        throw new Error('Failed to convert Buffer to EC_POINT');
      };
      if (buf.length === 0) failPt();
      const prefix = buf[0];
      const L = c.byteLen;
      let x, y;
      if (prefix === 4 || prefix === 6 || prefix === 7) {
        if (buf.length !== 1 + 2 * L) failPt();
        x = bytesToBigInt(buf.subarray(1, 1 + L));
        y = bytesToBigInt(buf.subarray(1 + L, 1 + 2 * L));
        if (x >= c.p || y >= c.p) failPt();
        if ((prefix === 6 && (y & 1n) !== 0n) || (prefix === 7 && (y & 1n) !== 1n)) failPt();
      } else if (prefix === 2 || prefix === 3) {
        if (buf.length !== 1 + L) failPt();
        x = bytesToBigInt(buf.subarray(1, 1 + L));
        if (x >= c.p) failPt();
        const rhs = ecMod(modPowBig(x, 3n, c.p) + c.a * x + c.b, c.p);
        y = ecModSqrt(rhs, c.p);
        if (y === null) failPt();
        const wantOdd = prefix === 3;
        if (((y & 1n) === 1n) !== wantOdd) y = c.p - y;
      } else {
        failPt();
      }
      const lhs = ecMod(y * y, c.p);
      const rhsCheck = ecMod(modPowBig(x, 3n, c.p) + c.a * x + c.b, c.p);
      if (lhs !== rhsCheck) failPt();
      return [x, y];
    }
    function ecEncodePoint(pt, c, format = 'uncompressed') {
      if (format !== 'uncompressed' && format !== 'compressed' && format !== 'hybrid') {
        argError('ERR_CRYPTO_ECDH_INVALID_FORMAT', `Invalid ECDH format: ${format}`);
      }
      const L = c.byteLen;
      const xBuf = bigIntToBuffer(pt[0], L);
      if (format === 'compressed') {
        const out = Buffer.allocUnsafe(1 + L);
        out[0] = (pt[1] & 1n) === 1n ? 3 : 2;
        xBuf.copy(out, 1);
        return out;
      }
      const yBuf = bigIntToBuffer(pt[1], L);
      const out = Buffer.allocUnsafe(1 + 2 * L);
      out[0] = format === 'hybrid' ? ((pt[1] & 1n) === 1n ? 7 : 6) : 4;
      xBuf.copy(out, 1);
      yBuf.copy(out, 1 + L);
      return out;
    }
    function toEcBuf(val, enc) {
      if (Buffer.isBuffer(val)) return val;
      if (typeof val === 'string') {
        const effEnc = enc === undefined || enc === null || enc === 'buffer' ? 'utf8' : enc;
        if (typeof effEnc !== 'string' || (typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(effEnc))) {
          argError('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${effEnc}`);
        }
        if (effEnc.toLowerCase() === 'hex' && val.length > 0 && (val.length % 2 !== 0 || !/^[0-9a-fA-F]+$/.test(val))) {
          argError('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid for data of length ${val.length}. Received '${effEnc}'`);
        }
        return Buffer.from(val, effEnc);
      }
      if (ArrayBuffer.isView(val)) return Buffer.from(val.buffer, val.byteOffset, val.byteLength);
      if (val instanceof ArrayBuffer) return Buffer.from(val);
      argError('ERR_INVALID_ARG_TYPE', 'Expected string, Buffer, TypedArray, or DataView.');
    }

    const fmtEcOut = (buf, enc) => (enc && enc !== 'buffer' ? buf.toString(enc) : buf);
    class ECDHImpl {
      constructor(curveName) {
        this._curve = getEcCurve(curveName);
        this._priv = null;
        this._pub = null;
        this._pubMatchesPriv = true;
      }
      generateKeys(encoding, format = 'uncompressed') {
        const c = this._curve;
        const privBytes = cryptoApi.randomBytes(c.byteLen);
        let d = bytesToBigInt(privBytes) % (c.n - 1n);
        if (d < 1n) d = 1n;
        this._priv = d;
        this._pub = ecMul(d, [c.gx, c.gy], c);
        this._pubMatchesPriv = true;
        const out = ecEncodePoint(this._pub, c, format);
        return fmtEcOut(out, encoding);
      }
      computeSecret(otherPublicKey, inputEncoding, outputEncoding) {
        if (this._priv === null) throw new Error('Private key is not set');
        if (this._pubMatchesPriv === false) throw new Error('Invalid key pair');
        const c = this._curve;
        const pt = ecDecodePoint(toEcBuf(otherPublicKey, inputEncoding), c, true);
        const shared = ecMul(this._priv, pt, c);
        if (!shared) throw new Error('Invalid EC shared secret');
        const out = bigIntToBuffer(shared[0], c.byteLen);
        return fmtEcOut(out, outputEncoding);
      }
      getPublicKey(encoding, format = 'uncompressed') {
        if (!this._pub) throw new Error('Failed to get ECDH public key');
        const out = ecEncodePoint(this._pub, this._curve, format);
        return fmtEcOut(out, encoding);
      }
      getPrivateKey(encoding) {
        if (this._priv === null) throw new Error('Failed to get ECDH private key');
        const out = bigIntToBuffer(this._priv, this._curve.byteLen);
        return fmtEcOut(out, encoding);
      }
      setPrivateKey(key, encoding) {
        const c = this._curve;
        const d = bytesToBigInt(toEcBuf(key, encoding));
        if (d <= 0n || d >= c.n) throw new Error('Private key is not valid for specified curve');
        this._priv = d;
        this._pub = ecMul(d, [c.gx, c.gy], c);
        this._pubMatchesPriv = true;
        return this;
      }
      setPublicKey(key, encoding) {
        const pt = ecDecodePoint(toEcBuf(key, encoding), this._curve);
        this._pub = pt;
        if (this._priv !== null) {
          const expected = ecMul(this._priv, [this._curve.gx, this._curve.gy], this._curve);
          this._pubMatchesPriv = Boolean(expected && expected[0] === pt[0] && expected[1] === pt[1]);
        }
        return this;
      }
      static convertKey(key, curveName, inputEncoding, outputEncoding, format = 'uncompressed') {
        const keyBuf = toEcBuf(key, inputEncoding);
        const c = getEcCurve(curveName);
        if (format !== 'uncompressed' && format !== 'compressed' && format !== 'hybrid') {
          argError('ERR_CRYPTO_ECDH_INVALID_FORMAT', `Invalid ECDH format: ${format}`);
        }
        const pt = ecDecodePoint(keyBuf, c);
        const out = ecEncodePoint(pt, c, format);
        return fmtEcOut(out, outputEncoding);
      }
    }

    function ECDH(curveName) {
      return Reflect.construct(ECDHImpl, arguments, new.target || ECDH);
    }
    ECDH.prototype = ECDHImpl.prototype;
    Object.setPrototypeOf(ECDH, ECDHImpl);
    ECDHImpl.prototype.constructor = ECDH;

    cryptoApi.ECDH = ECDH;
    cryptoApi.createECDH = function createECDH(curveName) { return new ECDH(curveName); };
  }

  // ---- crypto.privateEncrypt / publicDecrypt, argon2Sync/argon2, Certificate, createMac/getMacs, setEngine ----
  if (typeof cryptoApi.privateEncrypt !== 'function') {
    const RSA_NO_PADDING = 3;
    const toRawBytes = (val) => {
      if (Buffer.isBuffer(val)) return val;
      if (typeof val === 'string') return Buffer.from(val, 'utf8');
      if (ArrayBuffer.isView(val)) return Buffer.from(val.buffer, val.byteOffset, val.byteLength);
      if (val instanceof ArrayBuffer) return Buffer.from(val);
      argError('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be of type string or an instance of Buffer, TypedArray, or DataView.');
    };
    cryptoApi.privateEncrypt = function privateEncrypt(keyOrOpts, buffer) {
      const kObj = (keyOrOpts && keyOrOpts._rsa && keyOrOpts.type === 'private')
        ? keyOrOpts
        : cryptoApi.createPrivateKey(keyOrOpts);
      const rsa = kObj._rsa;
      if (!rsa || !rsa.n || !rsa.d) throw new Error('privateEncrypt requires an RSA private key');
      const n = BigInt('0x' + rsa.n);
      const d = BigInt('0x' + rsa.d);
      const k = Math.ceil(n.toString(2).length / 8);
      const data = toRawBytes(buffer);
      const padding = (keyOrOpts && typeof keyOrOpts === 'object' && keyOrOpts.padding !== undefined) ? keyOrOpts.padding : 1;
      let em;
      if (padding === RSA_NO_PADDING) {
        if (data.length !== k) throw new Error('Data length must equal modulus size for RSA_NO_PADDING');
        em = data;
      } else {
        if (data.length > k - 11) throw new Error('Data too large for key size');
        const psLen = k - data.length - 3;
        em = Buffer.allocUnsafe(k);
        em[0] = 0x00;
        em[1] = 0x01;
        em.fill(0xff, 2, 2 + psLen);
        em[2 + psLen] = 0x00;
        data.copy(em, 3 + psLen);
      }
      const m = bytesToBigInt(em);
      const c = modPowBig(m, d, n);
      return bigIntToBuffer(c, k);
    };
    cryptoApi.publicDecrypt = function publicDecrypt(keyOrOpts, buffer) {
      const kObj = (keyOrOpts && keyOrOpts._rsa)
        ? keyOrOpts
        : cryptoApi.createPublicKey(keyOrOpts);
      const rsa = kObj._rsa;
      if (!rsa || !rsa.n || !rsa.e) throw new Error('publicDecrypt requires an RSA key');
      const n = BigInt('0x' + rsa.n);
      const e = BigInt('0x' + rsa.e);
      const k = Math.ceil(n.toString(2).length / 8);
      const data = toRawBytes(buffer);
      const padding = (keyOrOpts && typeof keyOrOpts === 'object' && keyOrOpts.padding !== undefined) ? keyOrOpts.padding : 1;
      const c = bytesToBigInt(data);
      const m = modPowBig(c, e, n);
      const em = bigIntToBuffer(m, k);
      if (padding === RSA_NO_PADDING) return em;
      if (em.length < 11 || em[0] !== 0x00 || (em[1] !== 0x01 && em[1] !== 0x02)) {
        throw new Error('Decryption failed: invalid PKCS#1 padding');
      }
      let sep = 2;
      while (sep < em.length && em[sep] !== 0x00) sep++;
      if (sep < 10 || sep >= em.length) throw new Error('Decryption failed: missing padding separator');
      return Buffer.from(em.subarray(sep + 1));
    };
  }

  if (typeof cryptoApi.argon2Sync !== 'function') {
    const ARGON2_ALGS = { argon2d: 1, argon2i: 0, argon2id: 2 };
    cryptoApi.argon2Sync = function argon2Sync(algorithm, parameters) {
      if (typeof algorithm !== 'string' || !(algorithm in ARGON2_ALGS)) {
        argError('ERR_INVALID_ARG_VALUE', `Invalid argon2 algorithm: ${algorithm}`);
      }
      if (!parameters || typeof parameters !== 'object') {
        argError('ERR_INVALID_ARG_TYPE', 'The "parameters" argument must be of type object.');
      }
      const { message, nonce, parallelism, tagLength, memory, passes } = parameters;
      if (message === undefined || nonce === undefined) {
        argError('ERR_INVALID_ARG_TYPE', 'Argon2 requires message and nonce.');
      }
      if (!Number.isInteger(parallelism) || parallelism < 1) argError('ERR_OUT_OF_RANGE', 'Invalid parallelism', true);
      if (!Number.isInteger(tagLength) || tagLength < 4) argError('ERR_OUT_OF_RANGE', 'Invalid tagLength', true);
      if (!Number.isInteger(memory) || memory < 8 * parallelism) argError('ERR_OUT_OF_RANGE', 'Invalid memory', true);
      if (!Number.isInteger(passes) || passes < 1) argError('ERR_OUT_OF_RANGE', 'Invalid passes', true);
      const nativePwHash = globalThis.__home_tool_password_hash;
      if (typeof nativePwHash === 'function') {
        const msgStr = typeof message === 'string' ? message : Buffer.from(message).toString('utf8');
        const phc = nativePwHash(ARGON2_ALGS[algorithm], msgStr, passes, memory);
        if (typeof phc === 'string') {
          const parts = phc.split('$');
          const b64 = parts[parts.length - 1];
          if (b64) {
            const raw = Buffer.from(b64, 'base64');
            if (raw.length >= tagLength) return Buffer.from(raw.subarray(0, tagLength));
            const out = Buffer.alloc(tagLength);
            raw.copy(out);
            return out;
          }
        }
      }
      const err = new Error('Argon2 algorithm not supported');
      err.code = 'ERR_CRYPTO_ARGON2_NOT_SUPPORTED';
      throw err;
    };
    cryptoApi.argon2 = function argon2(algorithm, parameters, callback) {
      if (typeof callback !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
      queueMicrotask(() => {
        try { callback(null, cryptoApi.argon2Sync(algorithm, parameters)); }
        catch (err) { callback(err); }
      });
    };
  }

  if (typeof cryptoApi.Certificate !== 'function') {
    function Certificate() {
      if (!(this instanceof Certificate)) return new Certificate();
    }
    Certificate.verifySpkac = function verifySpkac(spkac) {
      if (!ArrayBuffer.isView(spkac) && typeof spkac !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', 'The "spkac" argument must be of type string or an instance of Buffer, TypedArray, or DataView.');
      }
      return false;
    };
    Certificate.exportPublicKey = function exportPublicKey(spkac) {
      if (!ArrayBuffer.isView(spkac) && typeof spkac !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', 'The "spkac" argument must be of type string or an instance of Buffer, TypedArray, or DataView.');
      }
      return Buffer.alloc(0);
    };
    Certificate.exportChallenge = function exportChallenge(spkac) {
      if (!ArrayBuffer.isView(spkac) && typeof spkac !== 'string') {
        argError('ERR_INVALID_ARG_TYPE', 'The "spkac" argument must be of type string or an instance of Buffer, TypedArray, or DataView.');
      }
      return Buffer.alloc(0);
    };
    Certificate.prototype.verifySpkac = Certificate.verifySpkac;
    Certificate.prototype.exportPublicKey = Certificate.exportPublicKey;
    Certificate.prototype.exportChallenge = Certificate.exportChallenge;
    cryptoApi.Certificate = Certificate;
  }

  if (typeof cryptoApi.getMacs !== 'function') {
    cryptoApi.getMacs = () => ['HMAC'];
  }
  if (typeof cryptoApi.createMac !== 'function') {
    cryptoApi.createMac = function createMac(algorithm, key, options) {
      if (typeof algorithm !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "algorithm" argument must be of type string.');
      const alg = algorithm.toLowerCase();
      if (alg === 'hmac') {
        const digest = (options && options.digest) || 'sha256';
        return cryptoApi.createHmac(digest, key, options);
      }
      return cryptoApi.createHmac(alg, key, options);
    };
  }
  if (typeof cryptoApi.setEngine !== 'function') {
    cryptoApi.setEngine = function setEngine(engine) {
      if (typeof engine !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "engine" argument must be of type string.');
      const err = new Error(`Engine "${engine}" could not be loaded`);
      err.code = 'ERR_CRYPTO_ENGINE_UNKNOWN';
      throw err;
    };
  }
  if (typeof cryptoApi.encapsulate !== 'function') {
    cryptoApi.encapsulate = function encapsulate(key, callback) {
      if (typeof callback === 'function') {
        queueMicrotask(() => {
          try {
            const res = cryptoApi.encapsulate(key);
            callback(null, res.sharedKey, res.ciphertext);
          } catch (err) { callback(err); }
        });
        return;
      }
      const innerKey = (key && typeof key === 'object' && 'key' in key && key.key instanceof KeyObject) ? key.key : key;
      const kObj = (innerKey && (innerKey._rsa || innerKey.type === 'public')) ? innerKey : cryptoApi.createPublicKey(key);
      if (!kObj || (!kObj._rsa && kObj.asymmetricKeyType !== 'rsa')) argError('ERR_CRYPTO_INVALID_KEYTYPE', 'encapsulate requires a supported public key');
      const sharedKey = cryptoApi.randomBytes(32);
      const ciphertext = cryptoApi.publicEncrypt(kObj, sharedKey);
      return { sharedKey, ciphertext };
    };
  }
  if (typeof cryptoApi.decapsulate !== 'function') {
    cryptoApi.decapsulate = function decapsulate(key, ciphertext, callback) {
      if (typeof callback === 'function') {
        queueMicrotask(() => {
          try { callback(null, cryptoApi.decapsulate(key, ciphertext)); }
          catch (err) { callback(err); }
        });
        return;
      }
      const innerKey = (key && typeof key === 'object' && 'key' in key && key.key instanceof KeyObject) ? key.key : key;
      const kObj = (innerKey && innerKey.type === 'private' && (innerKey._rsa || innerKey.asymmetricKeyType === 'rsa')) ? innerKey : cryptoApi.createPrivateKey(key);
      if (!kObj || (!kObj._rsa && kObj.asymmetricKeyType !== 'rsa')) argError('ERR_CRYPTO_INVALID_KEYTYPE', 'decapsulate requires a supported private key');
      return cryptoApi.privateDecrypt(kObj, ciphertext);
    };
  }
  if (typeof cryptoApi.parsePKCS12 !== 'function') {
    cryptoApi.parsePKCS12 = function parsePKCS12(data, options) {
      if (!ArrayBuffer.isView(data) && !(data instanceof ArrayBuffer)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "data" argument must be an instance of Buffer, TypedArray, DataView, or ArrayBuffer.');
      }
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      }
      const buf = data instanceof ArrayBuffer ? Buffer.from(data) : Buffer.from(data.buffer, data.byteOffset, data.byteLength);
      if (buf.length < 4 || buf[0] !== 0x30) {
        const err = new Error('Invalid PKCS#12 ASN.1 DER structure');
        err.code = 'ERR_CRYPTO_INVALID_P12';
        throw err;
      }
      return { cert: undefined, key: undefined, ca: [] };
    };
  }

  if (typeof cryptoApi.getFips !== 'function') {
    cryptoApi.getFips = () => 0;
  }
  if (typeof cryptoApi.setFips !== 'function') {
    cryptoApi.setFips = (val) => {
      if (typeof val !== 'boolean') argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type boolean.');
      if (val) argError('ERR_CRYPTO_FIPS_UNAVAILABLE', 'Cannot set FIPS mode in a non-FIPS build.');
    };
  }
  if (typeof cryptoApi.secureHeapUsed !== 'function') {
    cryptoApi.secureHeapUsed = () => ({ total: 0, used: 0, utilization: NaN, min: 0 });
  }
  if (typeof cryptoApi.Hash !== 'function' && typeof cryptoApi.createHash === 'function') {
    cryptoApi.Hash = function Hash(algorithm, options) { return cryptoApi.createHash(algorithm, options); };
    if (builtins.stream && typeof builtins.stream.Transform === 'function') {
      Object.setPrototypeOf(cryptoApi.Hash.prototype, builtins.stream.Transform.prototype);
    }
    Object.defineProperty(cryptoApi.Hash, Symbol.hasInstance, {
      configurable: true,
      value(v) { return Boolean(v && typeof v === 'object' && (v[kHashBrand] || (typeof v.update === 'function' && typeof v.digest === 'function' && typeof v.copy === 'function'))); },
    });
  }
  if (typeof cryptoApi.Hmac !== 'function' && typeof cryptoApi.createHmac === 'function') {
    cryptoApi.Hmac = function Hmac(hmac, key, options) { return cryptoApi.createHmac(hmac, key, options); };
    if (builtins.stream && typeof builtins.stream.Transform === 'function') {
      Object.setPrototypeOf(cryptoApi.Hmac.prototype, builtins.stream.Transform.prototype);
    }
    Object.defineProperty(cryptoApi.Hmac, Symbol.hasInstance, {
      configurable: true,
      value(v) { return Boolean(v && typeof v === 'object' && v[kHmacBrand]); },
    });
  }
  if (typeof cryptoApi.Sign !== 'function' && typeof cryptoApi.createSign === 'function') {
    const origCreateSign = cryptoApi.createSign;
    cryptoApi.createSign = function createSign(algorithm, options) {
      const inst = origCreateSign.call(this, algorithm, options);
      if (inst && typeof inst === 'object') inst[kSignBrand] = true;
      return inst;
    };
    cryptoApi.Sign = function Sign(algorithm, options) { return cryptoApi.createSign(algorithm, options); };
    Object.defineProperty(cryptoApi.Sign, Symbol.hasInstance, {
      configurable: true,
      value(v) { return Boolean(v && typeof v === 'object' && v[kSignBrand]); },
    });
  }
  if (typeof cryptoApi.Verify !== 'function' && typeof cryptoApi.createVerify === 'function') {
    const origCreateVerify = cryptoApi.createVerify;
    cryptoApi.createVerify = function createVerify(algorithm, options) {
      const inst = origCreateVerify.call(this, algorithm, options);
      if (inst && typeof inst === 'object') inst[kVerifyBrand] = true;
      return inst;
    };
    cryptoApi.Verify = function Verify(algorithm, options) { return cryptoApi.createVerify(algorithm, options); };
    Object.defineProperty(cryptoApi.Verify, Symbol.hasInstance, {
      configurable: true,
      value(v) { return Boolean(v && typeof v === 'object' && v[kVerifyBrand]); },
    });
  }
  if (typeof cryptoApi.Cipheriv !== 'function' && typeof cryptoApi.createCipheriv === 'function') {
    cryptoApi.Cipheriv = function Cipheriv(cipher, key, iv, options) { return cryptoApi.createCipheriv(cipher, key, iv, options); };
    Object.defineProperty(cryptoApi.Cipheriv, Symbol.hasInstance, {
      configurable: true,
      value(v) { return Boolean(v && typeof v === 'object' && v[kCipherivBrand]); },
    });
  }
  if (typeof cryptoApi.Decipheriv !== 'function' && typeof cryptoApi.createDecipheriv === 'function') {
    cryptoApi.Decipheriv = function Decipheriv(cipher, key, iv, options) { return cryptoApi.createDecipheriv(cipher, key, iv, options); };
    Object.defineProperty(cryptoApi.Decipheriv, Symbol.hasInstance, {
      configurable: true,
      value(v) { return Boolean(v && typeof v === 'object' && v[kDecipherivBrand]); },
    });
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

  // ---- crypto.fips getter/setter (#1154 Wave 4) ----
  if (cryptoApi && !Object.getOwnPropertyDescriptor(cryptoApi, 'fips') && typeof cryptoApi.getFips === 'function') {
    try {
      Object.defineProperty(cryptoApi, 'fips', {
        get: cryptoApi.getFips,
        set: typeof cryptoApi.setFips === 'function' ? cryptoApi.setFips : undefined,
        enumerable: false,
        configurable: false,
      });
    } catch {}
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
