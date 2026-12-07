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
    Buffer, assert, strict, AssertionError, utilApi, cryptoApi, urlApi,
    posixPath, win32Path, builtins, nativeRandomBytes,
    nativeHash, nativeHmac, nativePbkdf2, nativeHkdf, nativeTimingSafeEqual,
  } = deps;

  function argError(code, message, isRange) {
    const err = isRange ? new RangeError(message) : new TypeError(message);
    err.code = code;
    throw err;
  }

  // ---- Deep Equality Engine (Node.js util.isDeepStrictEqual / assert.deepEqual) ----
  function isBoxedPrimitive(val) {
    return val instanceof Boolean || val instanceof Number || val instanceof String ||
      (typeof Symbol === 'function' && Object.prototype.toString.call(val) === '[object Symbol]') ||
      (typeof BigInt === 'function' && Object.prototype.toString.call(val) === '[object BigInt]');
  }

  function ownComparableKeys(obj, strictMode) {
    const keys = Object.keys(obj);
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

    const tagA = Object.prototype.toString.call(a);
    const tagB = Object.prototype.toString.call(b);
    if (tagA !== tagB) return false;

    if (a instanceof Date) {
      const ta = a.getTime(), tb = b.getTime();
      return strictMode ? Object.is(ta, tb) : (ta === tb || (Number.isNaN(ta) && Number.isNaN(tb)));
    }
    if (a instanceof RegExp) {
      return a.source === b.source && a.flags === b.flags && (!strictMode || a.lastIndex === b.lastIndex);
    }
    if (isBoxedPrimitive(a)) {
      if (a instanceof Number) return strictMode ? Object.is(a.valueOf(), b.valueOf()) : a.valueOf() === b.valueOf();
      return a.valueOf() === b.valueOf();
    }
    if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) {
      if (a.byteLength !== b.byteLength) return false;
      const ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
      const ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
      for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
      return true;
    }
    if (a instanceof ArrayBuffer && b instanceof ArrayBuffer) {
      if (a.byteLength !== b.byteLength) return false;
      const ua = new Uint8Array(a), ub = new Uint8Array(b);
      for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
      return true;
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
      } else if (a instanceof Error) {
        if (a.name !== b.name || a.message !== b.message) return false;
      } else if (a instanceof Set) {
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
      } else if (a instanceof Map) {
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

      const keysA = ownComparableKeys(a, strictMode);
      const keysB = ownComparableKeys(b, strictMode);
      if (keysA.length !== keysB.length) return false;
      for (let i = 0; i < keysA.length; i++) {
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
    const maxDepth = opts && typeof opts.depth === 'number' ? opts.depth : 2;
    if (val === null) return 'null';
    if (val === undefined) return 'undefined';
    const t = typeof val;
    if (t === 'boolean') return val ? 'true' : 'false';
    if (t === 'number') return Object.is(val, -0) ? '-0' : String(val);
    if (t === 'bigint') return val.toString() + 'n';
    if (t === 'symbol') return val.toString();
    if (t === 'string') return JSON.stringify(val);
    if (t === 'function') return val.name ? `[Function: ${val.name}]` : '[Function (anonymous)]';
    if (val instanceof Date) return Number.isNaN(val.getTime()) ? 'Invalid Date' : val.toISOString();
    if (val instanceof RegExp) return val.toString();
    if (val instanceof Error) return val.stack || `${val.name}: ${val.message}`;
    if (Buffer && Buffer.isBuffer && Buffer.isBuffer(val)) {
      const hex = Array.from(val.subarray(0, 50)).map(b => b.toString(16).padStart(2, '0')).join(' ');
      return `<Buffer ${hex}${val.length > 50 ? ' ...' : ''}>`;
    }
    if (!seen) seen = new Set();
    if (seen.has(val)) return '[Circular]';
    if (depth > maxDepth) return Array.isArray(val) ? '[Array]' : '[Object]';
    seen.add(val);
    try {
      if (Array.isArray(val)) {
        if (val.length === 0) return '[]';
        const items = val.map(x => inspectValue(x, opts, depth + 1, seen));
        return `[ ${items.join(', ')} ]`;
      }
      if (val instanceof Set) {
        const items = Array.from(val).map(x => inspectValue(x, opts, depth + 1, seen));
        return `Set(${val.size}) { ${items.join(', ')} }`;
      }
      if (val instanceof Map) {
        const items = Array.from(val.entries()).map(([k, v]) => `${inspectValue(k, opts, depth + 1, seen)} => ${inspectValue(v, opts, depth + 1, seen)}`);
        return `Map(${val.size}) { ${items.join(', ')} }`;
      }
      const keys = Object.keys(val);
      if (keys.length === 0) return '{}';
      const pairs = keys.map(k => `${/^[A-Za-z_$][A-Za-z0-9_$]*$/.test(k) ? k : JSON.stringify(k)}: ${inspectValue(val[k], opts, depth + 1, seen)}`);
      return `{ ${pairs.join(', ')} }`;
    } finally {
      seen.delete(val);
    }
  }

  function formatWithOptions(inspectOptions, first, ...rest) {
    if (typeof first !== 'string') {
      const all = arguments.length >= 2 ? [first, ...rest] : [];
      return all.map(x => typeof x === 'string' ? x : inspectValue(x, inspectOptions, 0, null)).join(' ');
    }
    if (rest.length === 0) return first;
    let idx = 0;
    let out = '';
    for (let i = 0; i < first.length; i++) {
      if (first[i] === '%' && i + 1 < first.length) {
        const next = first[i + 1];
        if (next === '%') { out += '%'; i++; continue; }
        if (idx < rest.length) {
          if (next === 's') { out += String(rest[idx++]); i++; continue; }
          if (next === 'd') { const v = rest[idx++]; out += typeof v === 'bigint' ? v.toString() + 'n' : String(Number(v)); i++; continue; }
          if (next === 'i') { const v = rest[idx++]; out += typeof v === 'bigint' ? v.toString() + 'n' : String(parseInt(v, 10)); i++; continue; }
          if (next === 'f') { out += String(parseFloat(rest[idx++])); i++; continue; }
          if (next === 'j') {
            try { out += JSON.stringify(rest[idx++]); } catch { out += '[Circular]'; }
            i++; continue;
          }
          if (next === 'o' || next === 'O') { out += inspectValue(rest[idx++], inspectOptions, 0, null); i++; continue; }
        }
      }
      out += first[i];
    }
    while (idx < rest.length) {
      const arg = rest[idx++];
      out += ' ' + (typeof arg === 'string' ? arg : inspectValue(arg, inspectOptions, 0, null));
    }
    return out;
  }

  function format(...args) {
    if (args.length === 0) return '';
    return formatWithOptions({}, ...args);
  }

  function callbackify(original) {
    if (typeof original !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "original" argument must be of type function');
    return function callbackified(...args) {
      const cb = args.pop();
      if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The last argument must be of type function');
      Promise.resolve(original.apply(this, args)).then(
        val => queueMicrotask(() => cb(null, val)),
        err => queueMicrotask(() => cb(err || new Error('Promise rejected with falsy reason'))),
      );
    };
  }

  utilApi.isDeepStrictEqual = isDeepStrictEqual;
  utilApi.inspect = function(val, opts) { return inspectValue(val, opts, 0, null); };
  utilApi.format = format;
  utilApi.formatWithOptions = formatWithOptions;
  utilApi.callbackify = callbackify;
  if (typeof globalThis.TextEncoder === 'function') utilApi.TextEncoder = globalThis.TextEncoder;
  if (typeof globalThis.TextDecoder === 'function') utilApi.TextDecoder = globalThis.TextDecoder;

  // ---- Expanded node:assert & node:assert/strict ----
  function failAssert(actual, expected, operator, message) {
    if (message instanceof Error) throw message;
    const msg = typeof message === 'string' ? message : `Assertion failed (${operator})`;
    const err = new AssertionError({ actual, expected, operator, message: msg });
    if (typeof message !== 'string') err.generatedMessage = true;
    throw err;
  }

  function matchesErrorSpec(actual, expected) {
    if (expected === undefined || expected === null) return true;
    if (expected instanceof RegExp) return expected.test(String(actual && actual.message !== undefined ? actual.message : actual));
    if (typeof expected === 'function') {
      if (expected.prototype !== undefined && actual instanceof expected) return true;
      if (Error.isPrototypeOf(expected)) return false;
      return expected(actual) === true;
    }
    if (typeof expected === 'object') {
      if (actual === null || (typeof actual !== 'object' && typeof actual !== 'function')) return false;
      for (const key of Object.keys(expected)) {
        const expVal = expected[key];
        const actVal = actual[key];
        if (expVal instanceof RegExp) {
          if (typeof actVal !== 'string' || !expVal.test(actVal)) return false;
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
    if (typeof error === 'string') { message = error; error = undefined; }
    let caught = false, thrown;
    try { fn(); } catch (e) { caught = true; thrown = e; }
    if (!caught) failAssert(undefined, error, 'throws', message || 'Missing expected exception');
    if (error !== undefined && !matchesErrorSpec(thrown, error)) {
      if (message instanceof Error) throw message;
      failAssert(thrown, error, 'throws', message || `Thrown error did not match expected specification`);
    }
  };
  assert.doesNotThrow = function doesNotThrow(fn, error, message) {
    if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
    if (typeof error === 'string') { message = error; error = undefined; }
    try { fn(); } catch (e) {
      if (error === undefined || matchesErrorSpec(e, error)) {
        failAssert(e, undefined, 'doesNotThrow', message || `Got unwanted exception: ${e && e.message ? e.message : String(e)}`);
      }
      throw e;
    }
  };
  assert.rejects = async function rejects(asyncFn, error, message) {
    if (typeof error === 'string') { message = error; error = undefined; }
    let promise = typeof asyncFn === 'function' ? asyncFn() : asyncFn;
    let caught = false, thrown;
    try { await promise; } catch (e) { caught = true; thrown = e; }
    if (!caught) failAssert(undefined, error, 'rejects', message || 'Missing expected rejection');
    if (error !== undefined && !matchesErrorSpec(thrown, error)) {
      if (message instanceof Error) throw message;
      failAssert(thrown, error, 'rejects', message || 'Rejected error did not match expected specification');
    }
  };
  assert.doesNotReject = async function doesNotReject(asyncFn, error, message) {
    if (typeof error === 'string') { message = error; error = undefined; }
    let promise = typeof asyncFn === 'function' ? asyncFn() : asyncFn;
    try { await promise; } catch (e) {
      if (error === undefined || matchesErrorSpec(e, error)) {
        failAssert(e, undefined, 'doesNotReject', message || `Got unwanted rejection: ${e && e.message ? e.message : String(e)}`);
      }
      throw e;
    }
  };
  assert.match = function match(string, regexp, message) {
    if (typeof string !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "string" argument must be of type string');
    if (!(regexp instanceof RegExp)) argError('ERR_INVALID_ARG_TYPE', 'The "regexp" argument must be an instance of RegExp');
    if (!regexp.test(string)) failAssert(string, regexp, 'match', message || `The input did not match ${regexp}`);
  };
  assert.doesNotMatch = function doesNotMatch(string, regexp, message) {
    if (typeof string !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "string" argument must be of type string');
    if (!(regexp instanceof RegExp)) argError('ERR_INVALID_ARG_TYPE', 'The "regexp" argument must be an instance of RegExp');
    if (regexp.test(string)) failAssert(string, regexp, 'doesNotMatch', message || `The input was expected to not match ${regexp}`);
  };
  assert.ifError = function ifError(err) {
    if (err !== null && err !== undefined) {
      if (err instanceof Error) throw err;
      failAssert(err, null, 'ifError', `ifError got unwanted exception: ${String(err)}`);
    }
  };
  assert.fail = function fail(message) {
    if (message instanceof Error) throw message;
    const msg = typeof message === 'string' ? message : 'Failed';
    const err = new AssertionError({ actual: undefined, expected: undefined, operator: 'fail', message: msg });
    if (typeof message !== 'string') err.generatedMessage = true;
    throw err;
  };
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
    'sha1': 1, 'sha-1': 1,
    'sha256': 2, 'sha-256': 2,
    'sha384': 3, 'sha-384': 3,
    'sha512': 4, 'sha-512': 4,
    'md5': 5,
  };

  function toBytes(data, encoding) {
    if (typeof data === 'string') return Buffer.from(data, encoding);
    if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    argError('ERR_INVALID_ARG_TYPE', 'Data must be a string or ArrayBuffer view');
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

  const origCreateHash = cryptoApi.createHash;
  cryptoApi.createHash = function createHash(algorithm, options) {
    if (typeof algorithm !== 'string') argError('ERR_INVALID_ARG_TYPE', 'Hash algorithm must be a string');
    const norm = algorithm.toLowerCase();
    if (norm === 'sha256' || norm === 'sha-256') return origCreateHash('sha256', options);
    const algId = ALG_MAP[norm];
    if (!algId) {
      const err = new Error(`Digest method not supported: ${algorithm}`);
      err.code = 'ERR_CRYPTO_HASH_UNKNOWN';
      throw err;
    }
    let chunks = [];
    let finalized = false;
    const hashObj = {
      update(data, inputEncoding) {
        if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
        const bytes = toBytes(data, inputEncoding);
        chunks.push(new Uint8Array(bytes));
        return hashObj;
      },
      digest(encoding) {
        if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
        finalized = true;
        const raw = nativeHash(algId, concatChunks(chunks));
        chunks = null;
        if (!(raw instanceof Uint8Array)) throw new Error('Native hash digest failed');
        const buf = Buffer.from(raw);
        if (typeof encoding !== 'string' || encoding === '' || encoding === 'buffer') return buf;
        return buf.toString(encoding);
      },
      copy() {
        if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
        const forked = cryptoApi.createHash(algorithm);
        for (const c of chunks) forked.update(c);
        return forked;
      },
    };
    return hashObj;
  };

  cryptoApi.createHmac = function createHmac(algorithm, key) {
    if (typeof algorithm !== 'string') argError('ERR_INVALID_ARG_TYPE', 'HMAC algorithm must be a string');
    const algId = ALG_MAP[algorithm.toLowerCase()];
    if (!algId) { const e = new Error(`Unsupported HMAC algorithm: ${algorithm}`); e.code = 'ERR_CRYPTO_HASH_UNKNOWN'; throw e; }
    const keyBytes = new Uint8Array(toBytes(key));
    let chunks = [];
    let finalized = false;
    const hmacObj = {
      update(data, inputEncoding) {
        if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
        chunks.push(new Uint8Array(toBytes(data, inputEncoding)));
        return hmacObj;
      },
      digest(encoding) {
        if (finalized) { const e = new Error('Digest already called'); e.code = 'ERR_CRYPTO_HASH_FINALIZED'; throw e; }
        finalized = true;
        const raw = nativeHmac(algId, keyBytes, concatChunks(chunks));
        chunks = null;
        if (!(raw instanceof Uint8Array)) throw new Error('Native HMAC digest failed');
        const buf = Buffer.from(raw);
        if (typeof encoding !== 'string' || encoding === '' || encoding === 'buffer') return buf;
        return buf.toString(encoding);
      },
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

  cryptoApi.pbkdf2Sync = function pbkdf2Sync(password, salt, iterations, keylen, digest) {
    const algId = ALG_MAP[String(digest || 'sha256').toLowerCase()];
    if (!algId || algId === 5) argError('ERR_CRYPTO_INVALID_DIGEST', `Invalid digest: ${digest}`);
    const p = toBytes(password);
    const s = toBytes(salt);
    const raw = nativePbkdf2(algId, p, s, iterations, keylen);
    if (!(raw instanceof Uint8Array)) throw new Error('Native PBKDF2 failed');
    return Buffer.from(raw);
  };

  cryptoApi.hkdfSync = function hkdfSync(digest, ikm, salt, info, keylen) {
    const algId = ALG_MAP[String(digest || 'sha256').toLowerCase()];
    if (algId !== 2 && algId !== 4) argError('ERR_CRYPTO_INVALID_DIGEST', `Invalid HKDF digest: ${digest}`);
    const raw = nativeHkdf(algId, toBytes(ikm), toBytes(salt), toBytes(info), keylen);
    if (!(raw instanceof Uint8Array)) throw new Error('Native HKDF failed');
    return raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength);
  };

  cryptoApi.randomFillSync = function randomFillSync(buffer, offset = 0, size) {
    if (!ArrayBuffer.isView(buffer)) argError('ERR_INVALID_ARG_TYPE', 'buffer must be an ArrayBufferView');
    const view = new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength);
    const len = size === undefined ? view.byteLength - offset : size;
    if (offset < 0 || len < 0 || offset + len > view.byteLength) argError('ERR_OUT_OF_RANGE', 'offset/size out of range', true);
    const sub = view.subarray(offset, offset + len);
    if (len > 0 && !nativeRandomBytes(sub)) throw new Error('Native crypto entropy source failed');
    return buffer;
  };

  cryptoApi.randomInt = function randomInt(min, max) {
    if (arguments.length === 1) { max = min; min = 0; }
    if (!Number.isSafeInteger(min) || !Number.isSafeInteger(max) || max <= min) argError('ERR_OUT_OF_RANGE', 'Invalid randomInt bounds', true);
    const range = max - min;
    const buf = new Uint8Array(8);
    if (!nativeRandomBytes(buf)) throw new Error('Native crypto entropy source failed');
    let val = 0;
    for (let i = 0; i < 6; i++) val = val * 256 + buf[i];
    return min + (val % range);
  };

  cryptoApi.getHashes = function getHashes() {
    return ['md5', 'sha1', 'sha256', 'sha384', 'sha512'];
  };

  // ---- node:querystring ----
  function qsEscape(str) {
    return encodeURIComponent(String(str)).replace(/[!'()*]/g, c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
  }
  function qsUnescape(str) {
    const s = String(str).replace(/\+/g, ' ');
    try { return decodeURIComponent(s); } catch { return s; }
  }
  function qsParse(str, sep = '&', eq = '=', options = {}) {
    const obj = Object.create(null);
    if (typeof str !== 'string' || str.length === 0) return obj;
    const maxKeys = typeof options.maxKeys === 'number' ? options.maxKeys : 1000;
    const decode = typeof options.decodeURIComponent === 'function' ? options.decodeURIComponent : qsUnescape;
    const parts = str.split(sep || '&');
    const limit = maxKeys > 0 ? Math.min(parts.length, maxKeys) : parts.length;
    for (let i = 0; i < limit; i++) {
      const part = parts[i];
      if (!part) continue;
      const eqIdx = part.indexOf(eq || '=');
      const rawK = eqIdx >= 0 ? part.slice(0, eqIdx) : part;
      const rawV = eqIdx >= 0 ? part.slice(eqIdx + (eq || '=').length) : '';
      const k = decode(rawK);
      const v = decode(rawV);
      if (!(k in obj)) obj[k] = v;
      else if (Array.isArray(obj[k])) obj[k].push(v);
      else obj[k] = [obj[k], v];
    }
    return obj;
  }
  function qsStringify(obj, sep = '&', eq = '=', options = {}) {
    if (obj === null || typeof obj !== 'object') return '';
    const encode = typeof options.encodeURIComponent === 'function' ? options.encodeURIComponent : qsEscape;
    const s = sep === undefined || sep === null ? '&' : String(sep);
    const e = eq === undefined || eq === null ? '=' : String(eq);
    const pairs = [];
    for (const key of Object.keys(obj)) {
      const val = obj[key];
      const ks = encode(key) + e;
      if (Array.isArray(val)) {
        for (let i = 0; i < val.length; i++) {
          const item = val[i];
          const vs = (typeof item === 'string' || typeof item === 'boolean' || (typeof item === 'number' && Number.isFinite(item))) ? encode(String(item)) : '';
          pairs.push(ks + vs);
        }
      } else {
        const vs = (typeof val === 'string' || typeof val === 'boolean' || (typeof val === 'number' && Number.isFinite(val))) ? encode(String(val)) : '';
        pairs.push(ks + vs);
      }
    }
    return pairs.join(s);
  }
  const querystringApi = { parse: qsParse, stringify: qsStringify, escape: qsEscape, unescape: qsUnescape, decode: qsParse, encode: qsStringify };
  builtins.querystring = querystringApi;
  builtins['node:querystring'] = querystringApi;

  // ---- node:diagnostics_channel ----
  const channels = new Map();
  class Channel {
    constructor(name) {
      this.name = name;
      this._subscribers = [];
    }
    get hasSubscribers() { return this._subscribers.length > 0; }
    subscribe(onMessage) {
      if (typeof onMessage !== 'function') argError('ERR_INVALID_ARG_TYPE', 'subscriber must be a function');
      this._subscribers.push(onMessage);
    }
    unsubscribe(onMessage) {
      const idx = this._subscribers.indexOf(onMessage);
      if (idx === -1) return false;
      this._subscribers.splice(idx, 1);
      return true;
    }
    publish(message) {
      const snap = this._subscribers.slice();
      for (let i = 0; i < snap.length; i++) snap[i](message, this.name);
    }
  }
  function getChannel(name) {
    let ch = channels.get(name);
    if (!ch) { ch = new Channel(name); channels.set(name, ch); }
    return ch;
  }
  const diagnosticsChannelApi = {
    Channel,
    channel: getChannel,
    hasSubscribers(name) { const ch = channels.get(name); return ch ? ch.hasSubscribers : false; },
    subscribe(name, onMessage) { getChannel(name).subscribe(onMessage); },
    unsubscribe(name, onMessage) { const ch = channels.get(name); return ch ? ch.unsubscribe(onMessage) : false; },
    tracingChannel(nameOrChannels) {
      const base = typeof nameOrChannels === 'string' ? nameOrChannels : null;
      const start = base ? getChannel(`tracing:${base}:start`) : nameOrChannels.start;
      const end = base ? getChannel(`tracing:${base}:end`) : nameOrChannels.end;
      const asyncStart = base ? getChannel(`tracing:${base}:asyncStart`) : nameOrChannels.asyncStart;
      const asyncEnd = base ? getChannel(`tracing:${base}:asyncEnd`) : nameOrChannels.asyncEnd;
      const error = base ? getChannel(`tracing:${base}:error`) : nameOrChannels.error;
      return {
        start, end, asyncStart, asyncEnd, error,
        get hasSubscribers() { return start.hasSubscribers || end.hasSubscribers || asyncStart.hasSubscribers || asyncEnd.hasSubscribers || error.hasSubscribers; },
        subscribe(subs) {
          if (subs.start) start.subscribe(subs.start);
          if (subs.end) end.subscribe(subs.end);
          if (subs.asyncStart) asyncStart.subscribe(subs.asyncStart);
          if (subs.asyncEnd) asyncEnd.subscribe(subs.asyncEnd);
          if (subs.error) error.subscribe(subs.error);
        },
        unsubscribe(subs) {
          let ok = true;
          if (subs.start) ok = start.unsubscribe(subs.start) && ok;
          if (subs.end) ok = end.unsubscribe(subs.end) && ok;
          if (subs.asyncStart) ok = asyncStart.unsubscribe(subs.asyncStart) && ok;
          if (subs.asyncEnd) ok = asyncEnd.unsubscribe(subs.asyncEnd) && ok;
          if (subs.error) ok = error.unsubscribe(subs.error) && ok;
          return ok;
        },
        traceSync(fn, context = {}, thisArg, ...args) {
          start.publish(context);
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
        },
        tracePromise(fn, context = {}, thisArg, ...args) {
          start.publish(context);
          let p;
          try { p = fn.apply(thisArg, args); }
          catch (err) { context.error = err; error.publish(context); end.publish(context); throw err; }
          end.publish(context);
          return Promise.resolve(p).then(
            res => { context.result = res; asyncStart.publish(context); asyncEnd.publish(context); return res; },
            err => { context.error = err; error.publish(context); asyncStart.publish(context); asyncEnd.publish(context); throw err; },
          );
        },
      };
    },
  };
  builtins.diagnostics_channel = diagnosticsChannelApi;
  builtins['node:diagnostics_channel'] = diagnosticsChannelApi;

  // ---- node:console ----
  builtins.console = globalThis.console;
  builtins['node:console'] = globalThis.console;

  // ---- node:url legacy helpers ----
  urlApi.parse = function parseUrl(urlStr, parseQueryString = false) {
    if (typeof urlStr !== 'string') argError('ERR_INVALID_ARG_TYPE', 'url must be a string');
    const URLCtor = urlApi.URL || globalThis.URL;
    let parsed;
    try {
      parsed = new URLCtor(urlStr);
    } catch {
      const qIdx = urlStr.indexOf('?');
      const hIdx = urlStr.indexOf('#');
      const endPath = qIdx >= 0 ? qIdx : (hIdx >= 0 ? hIdx : urlStr.length);
      const pathname = urlStr.slice(0, endPath) || null;
      const hash = hIdx >= 0 ? urlStr.slice(hIdx) : null;
      const search = qIdx >= 0 ? urlStr.slice(qIdx, hIdx >= 0 ? hIdx : urlStr.length) : null;
      const queryRaw = search ? search.slice(1) : null;
      return {
        protocol: null, slashes: null, auth: null, host: null, port: null, hostname: null,
        hash, search, query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
        pathname, path: (pathname || '') + (search || ''), href: urlStr,
      };
    }
    const queryRaw = parsed.search ? parsed.search.slice(1) : null;
    const auth = parsed.username ? (parsed.password ? `${parsed.username}:${parsed.password}` : parsed.username) : null;
    return {
      protocol: parsed.protocol,
      slashes: urlStr.includes('://'),
      auth,
      host: parsed.host || null,
      port: parsed.port || null,
      hostname: parsed.hostname || null,
      hash: parsed.hash || null,
      search: parsed.search || null,
      query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
      pathname: parsed.pathname,
      path: parsed.pathname + parsed.search,
      href: parsed.href,
    };
  };
  urlApi.format = function formatUrl(urlObj) {
    if (typeof urlObj === 'string') return urlObj;
    if (urlObj && typeof urlObj.href === 'string' && urlObj instanceof (urlApi.URL || globalThis.URL)) return urlObj.href;
    const proto = urlObj.protocol ? (urlObj.protocol.endsWith(':') ? urlObj.protocol : urlObj.protocol + ':') : '';
    const slashes = urlObj.slashes || (proto && urlObj.host !== undefined && urlObj.host !== null) ? '//' : '';
    const auth = urlObj.auth ? urlObj.auth + '@' : '';
    const host = urlObj.host || (urlObj.hostname ? urlObj.hostname + (urlObj.port ? ':' + urlObj.port : '') : '');
    const pathname = urlObj.pathname || '';
    const search = urlObj.search ? (urlObj.search.startsWith('?') ? urlObj.search : '?' + urlObj.search)
      : (urlObj.query && typeof urlObj.query === 'object' ? '?' + qsStringify(urlObj.query) : (typeof urlObj.query === 'string' ? '?' + urlObj.query : ''));
    const hash = urlObj.hash ? (urlObj.hash.startsWith('#') ? urlObj.hash : '#' + urlObj.hash) : '';
    return proto + slashes + auth + host + pathname + search + hash;
  };
  urlApi.resolve = function resolveUrl(from, to) {
    const URLCtor = urlApi.URL || globalThis.URL;
    return new URLCtor(to, from).href;
  };
  urlApi.urlToHttpOptions = function urlToHttpOptions(u) {
    const opts = {
      protocol: u.protocol,
      hostname: u.hostname && u.hostname.startsWith('[') ? u.hostname.slice(1, -1) : u.hostname,
      hash: u.hash,
      search: u.search,
      pathname: u.pathname,
      path: `${u.pathname || ''}${u.search || ''}`,
      href: u.href,
    };
    if (u.port !== '') opts.port = Number(u.port);
    if (u.username || u.password) opts.auth = `${decodeURIComponent(u.username)}:${decodeURIComponent(u.password)}`;
    return opts;
  };

  // ---- node:path matchesGlob ----
  function globToRegExp(pattern) {
    let re = '^';
    for (let i = 0; i < pattern.length; i++) {
      const ch = pattern[i];
      if (ch === '*') {
        if (pattern[i + 1] === '*') {
          if (pattern[i + 2] === '/') { re += '(?:.*/)?'; i += 2; }
          else { re += '.*'; i++; }
        } else {
          re += '[^/]*';
        }
      } else if (ch === '?') {
        re += '[^/]';
      } else if (ch === '{') {
        const close = pattern.indexOf('}', i + 1);
        if (close !== -1) {
          re += '(?:' + pattern.slice(i + 1, close).split(',').map(s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|') + ')';
          i = close;
        } else re += '\\{';
      } else if ('[.+^$()|\\]'.includes(ch)) {
        re += '\\' + ch;
      } else {
        re += ch;
      }
    }
    return new RegExp(re + '$');
  }
  posixPath.matchesGlob = function matchesGlob(pathStr, pattern) {
    if (typeof pathStr !== 'string' || typeof pattern !== 'string') argError('ERR_INVALID_ARG_TYPE', 'path and pattern must be strings');
    return globToRegExp(pattern).test(pathStr);
  };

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
      Object.defineProperty(targetObject, 'stack', {
        value: stack,
        writable: true,
        enumerable: false,
        configurable: true,
      });
    };
  }

  class CallTracker {
    constructor() { this._calls = []; }
    calls(fn, exact) {
      if (typeof fn === 'number') { exact = fn; fn = undefined; }
      const expected = exact === undefined ? 1 : exact;
      const target = typeof fn === 'function' ? fn : function() {};
      const entry = { expected, actual: 0, argsList: [], stack: new Error().stack };
      this._calls.push(entry);
      return function tracked(...args) {
        entry.actual++;
        entry.argsList.push(args);
        return target.apply(this, args);
      };
    }
    report() {
      return this._calls.filter(c => c.actual !== c.expected).map(c => ({
        message: `Expected function to be executed ${c.expected} time(s) but was executed ${c.actual} time(s).`,
        actual: c.actual,
        expected: c.expected,
        operator: 'CallTracker',
      }));
    }
    verify() {
      const errors = this.report();
      if (errors.length > 0) throw new AssertionError({ message: errors[0].message, operator: 'CallTracker' });
    }
    reset() {
      for (const c of this._calls) { c.actual = 0; c.argsList.length = 0; }
    }
  }
  assert.CallTracker = CallTracker;
  strict.CallTracker = CallTracker;

  if (typeof utilApi.getCallSites !== 'function') {
    utilApi.getCallSites = function getCallSites() { return []; };
  }
  if (typeof Buffer.compare !== 'function') {
    Buffer.compare = function compare(buf1, buf2) {
      if (!(buf1 instanceof Uint8Array) || !(buf2 instanceof Uint8Array)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "buf1" and "buf2" arguments must be an instance of Buffer or Uint8Array');
      }
      if (buf1 === buf2) return 0;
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
      const ts = targetStart === undefined ? 0 : targetStart;
      const te = targetEnd === undefined ? target.length : targetEnd;
      const ss = sourceStart === undefined ? 0 : sourceStart;
      const se = sourceEnd === undefined ? this.length : sourceEnd;
      return Buffer.compare(this.subarray(ss, se), target.subarray(ts, te));
    };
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

  return { isDeepStrictEqual, isDeepEqual, inspectValue, format, formatWithOptions };
};
