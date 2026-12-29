// Lazy-loaded node:querystring, node:diagnostics_channel, and node:punycode.
globalThis.__home_tool_init_qs_puny_dc = function(deps) {
  'use strict';
  const { builtins, Buffer, argError } = deps;
  const urlApi = builtins.url;
  const nodeErr = (code, msg, Ctor = Error) => {
    const e = new Ctor(msg);
    e.code = code;
    return e;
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


  if (builtins.querystring) {
    const qsMod = builtins.querystring;
    let hexTable = null;
    const isSafeQs = (c) =>
      (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39) ||
      c === 0x21 || c === 0x27 || c === 0x28 || c === 0x29 || c === 0x2a || c === 0x2d || c === 0x2e || c === 0x5f || c === 0x7e;
    qsMod.escape = function escape(str) {
      if (!hexTable) {
        hexTable = new Array(256);
        for (let i = 0; i < 256; i++) hexTable[i] = '%' + (i < 16 ? '0' : '') + i.toString(16).toUpperCase();
      }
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
        if (c >= 0xdc00) {
          const err = new URIError('URI malformed');
          err.code = 'ERR_INVALID_URI';
          throw err;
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

};
