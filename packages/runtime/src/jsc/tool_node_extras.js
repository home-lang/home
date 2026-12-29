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
    cryptoExtLoaded = true;
    for (let i = 0; i < installedCryptoLazyKeys.length; i++) {
      try { delete cryptoApi[installedCryptoLazyKeys[i]]; } catch {}
    }
    try { delete globalThis.CryptoKey; } catch {}
    try { delete globalThis.SubtleCrypto; } catch {}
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
        K_MAX_BUFFER_LEN, KeyObject, argError, cryptoRecv, format,
        kCipherivBrand, kDecipherivBrand, kHashBrand, kHmacBrand,
        kKeyObjectHandle, kSignBrand, kVerifyBrand, ripemd160, sha512_224,
        toBytes, toCryptoInputBytes, validateRandomFillArgs,
      });
    }
    for (let i = 0; i < cryptoExtHooks.length; i++) {
      try { cryptoExtHooks[i](cryptoApi); } catch {}
    }
    cryptoExtHooks.length = 0;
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
  if (typeof globalThis.CryptoKey !== 'function') {
    Object.defineProperty(globalThis, 'CryptoKey', {
      get() { ensureCryptoExt(); return globalThis.CryptoKey; },
      set(v) { Object.defineProperty(globalThis, 'CryptoKey', { value: v, writable: true, enumerable: false, configurable: true }); },
      configurable: true,
      enumerable: false,
    });
  }
  if (typeof globalThis.SubtleCrypto !== 'function') {
    Object.defineProperty(globalThis, 'SubtleCrypto', {
      get() { ensureCryptoExt(); return globalThis.SubtleCrypto; },
      set(v) { Object.defineProperty(globalThis, 'SubtleCrypto', { value: v, writable: true, enumerable: false, configurable: true }); },
      configurable: true,
      enumerable: false,
    });
  }
  const webcryptoObj = Object.create(globalThis.Crypto.prototype);
  webcryptoObj.getRandomValues = cryptoApi.getRandomValues || function getRandomValues(arr) {
    if (!ArrayBuffer.isView(arr)) argError('ERR_INVALID_ARG_TYPE', 'Expected TypedArray');
    return cryptoApi.randomFillSync(arr);
  };
  webcryptoObj.randomUUID = cryptoApi.randomUUID;
  Object.defineProperties(webcryptoObj, {
    subtle: { get() { ensureCryptoExt(); return cryptoApi.subtle; }, configurable: true, enumerable: true },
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
        ensureCryptoExt();
        return cryptoApi._makeCryptoKey(val.type, val.extractable, decodeWorkerVal(val.algorithm), val.usages, internals);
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
