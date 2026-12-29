// Lazy-loaded process.binding('http_parser' | 'constants' | 'uv' | 'buffer' | 'util').
globalThis.__home_tool_init_binding = function(deps) {
  'use strict';
  const { builtins, Buffer, stream, nodeErr, lazyHooks } = deps;
  // 24a. process.binding('constants' | 'uv' | 'buffer' | 'util')
  if (globalThis.process && typeof globalThis.process.binding === 'function') {
    const origBinding = globalThis.process.binding.bind(globalThis.process);
    const httpMethodsList = [
      'ACL', 'BIND', 'CHECKOUT', 'CONNECT', 'COPY', 'DELETE', 'GET', 'HEAD',
      'LINK', 'LOCK', 'M-SEARCH', 'MERGE', 'MKACTIVITY', 'MKCALENDAR', 'MKCOL',
      'MOVE', 'NOTIFY', 'OPTIONS', 'PATCH', 'POST', 'PROPFIND', 'PROPPATCH',
      'PURGE', 'PUT', 'QUERY', 'REBIND', 'REPORT', 'SEARCH', 'SOURCE',
      'SUBSCRIBE', 'TRACE', 'UNBIND', 'UNLINK', 'UNLOCK', 'UNSUBSCRIBE',
    ];
    class NativeConnectionsList {
      constructor() {
        this._items = [];
        this._active = new Set();
      }
      _add(p) {
        if (!this._items.includes(p)) this._items.push(p);
        this._active.add(p);
      }
      _remove(p) {
        const idx = this._items.indexOf(p);
        if (idx >= 0) this._items.splice(idx, 1);
        this._active.delete(p);
      }
      _touch(p) {
        const idx = this._items.indexOf(p);
        if (idx >= 0) {
          this._items.splice(idx, 1);
          this._items.push(p);
        }
      }
      all() { return this._items.slice(); }
      active() { return this._items.filter((p) => this._active.has(p)); }
      idle() { return this._items.filter((p) => !this._active.has(p)); }
      expired() { return []; }
    }
    class NativeHTTPParser {
      constructor() {
        this._type = 0;
        this._buf = Buffer.alloc(0);
        this._headersDone = false;
        this._bodyRemaining = -1;
        this._chunked = false;
        this._chunkState = 'size';
        this._chunkRemaining = 0;
        this._complete = false;
        this._closed = false;
        this._executing = false;
        this._paused = false;
        this._inMessage = false;
        this._currentBuf = Buffer.alloc(0);
        this._startTime = 0;
        this._connList = null;
      }
      initialize(type, _resource, _maxHeaderSize, _flags, connList) {
        if (!(this instanceof NativeHTTPParser)) throw new TypeError('Illegal invocation');
        if (this._closed) return undefined;
        this._type = type;
        this._buf = Buffer.alloc(0);
        this._headersDone = false;
        this._bodyRemaining = -1;
        this._chunked = false;
        this._chunkState = 'size';
        this._chunkRemaining = 0;
        this._complete = false;
        this._paused = false;
        this._inMessage = false;
        this._currentBuf = Buffer.alloc(0);
        this._startTime = globalThis.performance ? globalThis.performance.now() : Date.now();
        if (connList && typeof connList._add === 'function') {
          this._connList = connList;
          connList._add(this);
        }
      }
      execute(buf, start = 0, len) {
        if (!(this instanceof NativeHTTPParser)) throw new TypeError('Illegal invocation');
        if (this._closed) return undefined;
        if (this._executing) {
          throw new Error('HTTPParser.execute is not reentrant');
        }
        const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf.buffer, buf.byteOffset, buf.byteLength);
        const end = len !== undefined ? Math.min(b.length, start + len) : b.length;
        const slice = b.subarray(start, end);
        const prevBuf = this._currentBuf;
        this._currentBuf = slice;
        this._executing = true;
        this._inMessage = true;
        this._startTime = globalThis.performance ? globalThis.performance.now() : Date.now();
        const ab = b.buffer;
        let origTransferDesc = null;
        let patchedTransfer = false;
        if (ab && typeof ab.transfer === 'function') {
          try {
            origTransferDesc = Object.getOwnPropertyDescriptor(ab, 'transfer') || null;
            Object.defineProperty(ab, 'transfer', {
              value() { return new ArrayBuffer(0); },
              configurable: true,
              writable: true,
            });
            patchedTransfer = true;
          } catch {}
        }
        try {
          if (this._complete) {
            this._headersDone = false;
            this._bodyRemaining = -1;
            this._chunked = false;
            this._chunkState = 'size';
            this._chunkRemaining = 0;
            this._complete = false;
            this._buf = Buffer.alloc(0);
          }
          if (slice.length > 0) {
            this._buf = this._buf.length > 0 ? Buffer.concat([this._buf, slice]) : Buffer.from(slice);
          }
          if (!this._headersDone) {
            const idx = this._buf.indexOf('\r\n\r\n');
            if (idx === -1) return slice.length;
            const headStr = this._buf.subarray(0, idx).toString('latin1');
            const lines = headStr.split('\r\n');
            const first = lines[0] || '';
            const headers = [];
            let contentLength = -1;
            let isChunked = false;
            for (let i = 1; i < lines.length; i++) {
              const colon = lines[i].indexOf(':');
              if (colon > 0) {
                const k = lines[i].slice(0, colon).trim();
                const v = lines[i].slice(colon + 1).trim();
                headers.push(k, v);
                const kl = k.toLowerCase();
                if (kl === 'content-length') contentLength = Number(v);
                else if (kl === 'transfer-encoding' && v.toLowerCase().includes('chunked')) isChunked = true;
              }
            }
            let versionMajor = 1;
            let versionMinor = 1;
            let method = undefined;
            let url = undefined;
            let statusCode = undefined;
            let statusMessage = undefined;
            if (this._type === NativeHTTPParser.RESPONSE) {
              const m = /^HTTP\/(\d+)\.(\d+)\s+(\d+)(?:\s+(.*))?$/.exec(first);
              versionMajor = m ? Number(m[1]) : 1;
              versionMinor = m ? Number(m[2]) : 1;
              statusCode = m ? Number(m[3]) : 200;
              statusMessage = m && m[4] ? m[4] : '';
            } else {
              const m = /^([A-Z-]+)\s+(\S+)\s+HTTP\/(\d+)\.(\d+)$/.exec(first);
              const methodStr = m ? m[1] : 'GET';
              const methodIdx = httpMethodsList.indexOf(methodStr);
              versionMajor = m ? Number(m[3]) : 1;
              versionMinor = m ? Number(m[4]) : 1;
              url = m ? m[2] : '/';
              method = methodIdx >= 0 ? methodIdx : 0;
            }
            this._headersDone = true;
            this._chunked = isChunked;
            this._chunkState = 'size';
            this._chunkRemaining = 0;
            this._bodyRemaining = isChunked ? -1 : (contentLength >= 0 ? contentLength : (this._type === NativeHTTPParser.REQUEST ? 0 : -1));
            this._buf = this._buf.subarray(idx + 4);
            if (typeof this[NativeHTTPParser.kOnHeaders] === 'function' && typeof this[NativeHTTPParser.kOnHeadersComplete] !== 'function') {
              this[NativeHTTPParser.kOnHeaders](headers, url || '');
            }
            if (typeof this[NativeHTTPParser.kOnHeadersComplete] === 'function') {
              const hcRes = this[NativeHTTPParser.kOnHeadersComplete](
                versionMajor,
                versionMinor,
                headers,
                method,
                url,
                statusCode,
                statusMessage,
                false,
                true,
              );
              if (hcRes === 21) {
                this._paused = true;
                const pe = new Error('Parse Error: PAUSED');
                pe.code = 'HPE_PAUSED';
                pe.bytesParsed = idx + 4;
                return pe;
              }
            }
          }
          if (this._headersDone && !this._complete) {
            if (this._chunked) {
              while (!this._complete) {
                if (this._chunkState === 'size') {
                  const crlf = this._buf.indexOf('\r\n');
                  if (crlf === -1) break;
                  const sizeLine = this._buf.subarray(0, crlf).toString('latin1').split(';')[0].trim();
                  const chunkSize = parseInt(sizeLine, 16);
                  this._buf = this._buf.subarray(crlf + 2);
                  if (!Number.isFinite(chunkSize) || chunkSize < 0) break;
                  if (chunkSize === 0) {
                    this._chunkState = 'trailers';
                  } else {
                    this._chunkRemaining = chunkSize;
                    this._chunkState = 'data';
                  }
                } else if (this._chunkState === 'data') {
                  if (this._buf.length === 0) break;
                  const take = Math.min(this._buf.length, this._chunkRemaining);
                  const bodyChunk = this._buf.subarray(0, take);
                  this._buf = this._buf.subarray(take);
                  this._chunkRemaining -= take;
                  if (typeof this[NativeHTTPParser.kOnBody] === 'function') {
                    this[NativeHTTPParser.kOnBody](bodyChunk, 0, bodyChunk.length);
                  }
                  if (this._chunkRemaining === 0) this._chunkState = 'crlf';
                } else if (this._chunkState === 'crlf') {
                  if (this._buf.length < 2) break;
                  this._buf = this._buf.subarray(2);
                  this._chunkState = 'size';
                } else if (this._chunkState === 'trailers') {
                  if (this._buf.length >= 2 && this._buf[0] === 0x0d && this._buf[1] === 0x0a) {
                    this._buf = this._buf.subarray(2);
                    this._complete = true;
                    this._inMessage = false;
                    if (typeof this[NativeHTTPParser.kOnMessageComplete] === 'function') {
                      this[NativeHTTPParser.kOnMessageComplete]();
                    }
                    break;
                  }
                  const endIdx = this._buf.indexOf('\r\n\r\n');
                  if (endIdx === -1) break;
                  const tLines = this._buf.subarray(0, endIdx).toString('latin1').split('\r\n');
                  const trailers = [];
                  for (let ti = 0; ti < tLines.length; ti++) {
                    const colon = tLines[ti].indexOf(':');
                    if (colon > 0) {
                      trailers.push(tLines[ti].slice(0, colon).trim(), tLines[ti].slice(colon + 1).trim());
                    }
                  }
                  this._buf = this._buf.subarray(endIdx + 4);
                  if (trailers.length > 0 && typeof this[NativeHTTPParser.kOnHeaders] === 'function') {
                    this[NativeHTTPParser.kOnHeaders](trailers, '');
                  }
                  this._complete = true;
                  this._inMessage = false;
                  if (typeof this[NativeHTTPParser.kOnMessageComplete] === 'function') {
                    this[NativeHTTPParser.kOnMessageComplete]();
                  }
                  break;
                } else {
                  break;
                }
              }
            } else if (this._bodyRemaining === 0) {
              this._complete = true;
              this._inMessage = false;
              if (typeof this[NativeHTTPParser.kOnMessageComplete] === 'function') {
                this[NativeHTTPParser.kOnMessageComplete]();
              }
            } else if (this._bodyRemaining > 0 && this._buf.length > 0) {
              const take = Math.min(this._buf.length, this._bodyRemaining);
              const bodyChunk = this._buf.subarray(0, take);
              this._buf = this._buf.subarray(take);
              this._bodyRemaining -= take;
              if (typeof this[NativeHTTPParser.kOnBody] === 'function') {
                this[NativeHTTPParser.kOnBody](bodyChunk, 0, bodyChunk.length);
              }
              if (this._bodyRemaining === 0) {
                this._complete = true;
                this._inMessage = false;
                if (typeof this[NativeHTTPParser.kOnMessageComplete] === 'function') {
                  this[NativeHTTPParser.kOnMessageComplete]();
                }
              }
            } else if (this._bodyRemaining < 0 && this._buf.length > 0) {
              const bodyChunk = this._buf;
              this._buf = Buffer.alloc(0);
              if (typeof this[NativeHTTPParser.kOnBody] === 'function') {
                this[NativeHTTPParser.kOnBody](bodyChunk, 0, bodyChunk.length);
              }
            }
          }
          if (this._connList) this._connList._touch(this);
          return slice.length;
        } finally {
          if (patchedTransfer) {
            try {
              if (origTransferDesc) Object.defineProperty(ab, 'transfer', origTransferDesc);
              else delete ab.transfer;
            } catch {}
          }
          this._executing = false;
          this._currentBuf = prevBuf;
        }
      }
      finish() {
        if (this._closed) return undefined;
        if (this._executing || this._paused || (this._inMessage && !this._complete)) {
          const err = new Error('Parse Error: Invalid EOF state');
          err.code = 'HPE_INVALID_EOF_STATE';
          err.reason = 'Invalid EOF state';
          err.bytesParsed = 0;
          return err;
        }
        return undefined;
      }
      close() {
        if (this._closed) return undefined;
        this._closed = true;
        this._connList = null;
        return undefined;
      }
      free() { return undefined; }
      remove() {
        if (this._closed) return undefined;
        if (this._connList) {
          this._connList._remove(this);
          this._connList = null;
        }
        return undefined;
      }
      pause() {
        if (this._closed) return undefined;
        this._paused = true;
        return undefined;
      }
      resume() {
        if (this._closed) return undefined;
        this._paused = false;
        return undefined;
      }
      consume() { return undefined; }
      unconsume() { return undefined; }
      getCurrentBuffer() {
        if (this._closed) return undefined;
        return this._executing ? this._currentBuf : Buffer.alloc(0);
      }
      duration() {
        if (this._closed) return undefined;
        const now = globalThis.performance ? globalThis.performance.now() : Date.now();
        return Math.max(1, (now - this._startTime) * 1e6);
      }
      headersCompleted() {
        if (this._closed) return undefined;
        return Boolean(this._headersDone);
      }
      reinitialize(type, resource, maxHeaderSize, flags, connList) {
        return this.initialize(type, resource, maxHeaderSize, flags, connList);
      }
    }
    NativeHTTPParser.REQUEST = 1;
    NativeHTTPParser.RESPONSE = 2;
    NativeHTTPParser.kOnHeaders = 0;
    NativeHTTPParser.kOnHeadersComplete = 1;
    NativeHTTPParser.kOnBody = 2;
    NativeHTTPParser.kOnMessageComplete = 3;
    NativeHTTPParser.kOnExecute = 4;
    const httpParserBindingObj = {
      HTTPParser: NativeHTTPParser,
      ConnectionsList: NativeConnectionsList,
      methods: httpMethodsList,
    };
    const defaultParserOnHeaders = function parserOnHeaders(headers, url) {
      if (this._url !== undefined && url) this._url += url;
      if (!Array.isArray(this._headers)) this._headers = [];
      if (Array.isArray(headers) && headers.length > 0) {
        const max = typeof this.maxHeaderPairs === 'number' ? this.maxHeaderPairs : 2000;
        if (max > 0) {
          const remaining = max - this._headers.length;
          if (remaining > 0) {
            const limit = Math.min(headers.length, remaining);
            for (let i = 0; i < limit; i++) this._headers.push(headers[i]);
          }
        } else {
          for (let i = 0; i < headers.length; i++) this._headers.push(headers[i]);
        }
      }
    };
    const attachDefaultParserHooks = (p) => {
      if (p && typeof p === 'object') {
        if (p[NativeHTTPParser.kOnHeaders] === undefined) {
          p[NativeHTTPParser.kOnHeaders] = defaultParserOnHeaders;
        }
        if (typeof p.close !== 'function') p.close = () => undefined;
      }
      return p;
    };
    lazyHooks.onHttpWire((b) => {
      const hcs = [b._http_common, b['node:_http_common']];
      for (let i = 0; i < hcs.length; i++) {
        const hc = hcs[i];
        if (hc && typeof hc === 'object') {
          Object.defineProperty(hc, 'HTTPParser', {
            enumerable: true,
            configurable: true,
            get() { return httpParserBindingObj.HTTPParser; },
            set(v) { httpParserBindingObj.HTTPParser = v; },
          });
          if (hc.parsers && typeof hc.parsers === 'object') {
            const origAlloc = typeof hc.parsers.alloc === 'function' ? hc.parsers.alloc.bind(hc.parsers) : null;
            hc.parsers.alloc = function alloc() {
              const P = httpParserBindingObj.HTTPParser;
              if (P !== NativeHTTPParser) return attachDefaultParserHooks(new P());
              return attachDefaultParserHooks(origAlloc ? origAlloc() : new P());
            };
          } else {
            hc.parsers = {
              alloc() {
                const P = httpParserBindingObj.HTTPParser;
                return attachDefaultParserHooks(new P());
              },
              free() {},
            };
          }
        }
      }
    });
    globalThis.process.binding = function binding(name) {
      if (name === 'constants') {
        const toNullProto = (obj) => {
          const out = Object.create(null);
          if (obj && typeof obj === 'object') {
            for (const k of Object.keys(obj)) out[k] = obj[k];
          }
          return out;
        };
        let baseConsts = {};
        try { baseConsts = origBinding('constants') || {}; } catch {}
        const osSrc = Object.assign({}, baseConsts.os || {}, (builtins.os && builtins.os.constants) || {});
        const osOut = Object.create(null);
        osOut.UV_UDP_REUSEADDR = typeof osSrc.UV_UDP_REUSEADDR === 'number' ? osSrc.UV_UDP_REUSEADDR : 4;
        osOut.dlopen = toNullProto(osSrc.dlopen);
        osOut.errno = toNullProto(osSrc.errno);
        osOut.priority = toNullProto(osSrc.priority);
        osOut.signals = toNullProto(osSrc.signals);
        const out = Object.create(null);
        out.crypto = toNullProto((builtins.crypto && builtins.crypto.constants) || {});
        out.fs = toNullProto((builtins.fs && builtins.fs.constants) || baseConsts.fs || {});
        out.os = osOut;
        out.trace = Object.create(null);
        out.zlib = toNullProto((builtins.zlib && builtins.zlib.constants) || {});
        return out;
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
      if (name === 'crypto/x509') {
        return {
          isX509Certificate(v) {
            return Boolean(v && builtins.crypto && typeof builtins.crypto.X509Certificate === 'function' && v instanceof builtins.crypto.X509Certificate);
          },
        };
      }
      if (name === 'stream_wrap') {
        class ShutdownWrap {
          constructor() {
            this.handle = null;
            this.oncomplete = null;
          }
        }
        class WriteWrap {
          constructor() {
            this.handle = null;
            this.oncomplete = null;
            this.bytes = 0;
          }
        }
        return { ShutdownWrap, WriteWrap };
      }
      if (name === 'http_parser') {
        return httpParserBindingObj;
      }
      if (name === 'buffer') {
        return { kMaxLength: 0x7fffffff, kStringMaxLength: 0x7fffffff };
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
          } else if (delim === 0) {
            i = 1;
          }
          let n = INITIAL_N, bias = INITIAL_BIAS, idx = 0;
          let decodedNonBasic = false;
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
            if (n > 0x10ffff) throw new RangeError('Invalid Punycode code point');
            idx %= nextLen;
            out.splice(idx++, 0, n);
            decodedNonBasic = true;
          }
          if (!decodedNonBasic) throw new RangeError('Empty Punycode input');
          return String.fromCodePoint(...out);
        };
        const isVirama = (cp) => cp === 0x094d || cp === 0x09cd || cp === 0x0a4d || cp === 0x0acd ||
          cp === 0x0b4d || cp === 0x0bcd || cp === 0x0c4d || cp === 0x0ccd || cp === 0x0d4d ||
          cp === 0x0dca || cp === 0x0e3a || cp === 0x0f84 || cp === 0x1039 || cp === 0x103a ||
          cp === 0x1714 || cp === 0x1734 || cp === 0x17d2 || cp === 0x1a60 || cp === 0x1b44 ||
          cp === 0x1baa || cp === 0x1bab || cp === 0xa806 || cp === 0xa8c4 || cp === 0xa953 || cp === 0xa9c0;
        const isTransparent = (cp) => (cp >= 0x0300 && cp <= 0x036f) || (cp >= 0x0610 && cp <= 0x061a) ||
          (cp >= 0x064b && cp <= 0x065f) || cp === 0x0670 || (cp >= 0x06d6 && cp <= 0x06ed);
        const isArabicJoining = (cp) => (cp >= 0x0620 && cp <= 0x064a) || (cp >= 0x066e && cp <= 0x06d5) ||
          (cp >= 0x0710 && cp <= 0x072f) || (cp >= 0x0750 && cp <= 0x077f) || (cp >= 0x08a0 && cp <= 0x08ff);
        const isRtlCp = (cp) => (cp >= 0x0590 && cp <= 0x05ff) || (cp >= 0x0600 && cp <= 0x06ff) ||
          (cp >= 0x0700 && cp <= 0x07bf) || (cp >= 0x07c0 && cp <= 0x07ff) || (cp >= 0x08a0 && cp <= 0x08ff) ||
          (cp >= 0xfb1d && cp <= 0xfdff) || (cp >= 0xfe70 && cp <= 0xfefe);
        const isLtrCp = (cp) => (cp >= 0x41 && cp <= 0x5a) || (cp >= 0x61 && cp <= 0x7a) ||
          (cp >= 0xc0 && cp <= 0x2af) || (cp >= 0x370 && cp <= 0x52f);
        const validateIdnaLabel = (label) => {
          const cps = Array.from(label, ch => ch.codePointAt(0));
          let hasRtl = false, hasLtr = false;
          for (let j = 0; j < cps.length; j++) {
            const cp = cps[j];
            if (cp === 0xfffd || cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f) || (cp >= 0xd800 && cp <= 0xdfff)) return false;
            if (cp === 0x200d) {
              if (j === 0 || !isVirama(cps[j - 1])) return false;
            } else if (cp === 0x200c) {
              if (j === 0) return false;
              if (!isVirama(cps[j - 1])) {
                let l = j - 1;
                while (l >= 0 && isTransparent(cps[l])) l--;
                let r = j + 1;
                while (r < cps.length && isTransparent(cps[r])) r++;
                if (l < 0 || r >= cps.length || !isArabicJoining(cps[l]) || !isArabicJoining(cps[r])) return false;
              }
            }
            if (isRtlCp(cp)) hasRtl = true;
            else if (isLtrCp(cp)) hasLtr = true;
          }
          if (hasRtl && hasLtr) return false;
          return true;
        };
        const toASCII = (domain, lenient) => {
          if (typeof domain !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "domain" argument must be of type string.', TypeError);
          if (domain.length === 0) return '';
          const failIdna = () => {
            throw nodeErr('ERR_INVALID_ARG_VALUE', 'Cannot convert name to ASCII', TypeError);
          };
          return domain.split(/[\.\u3002\uff0e\uff61]/).map((label) => {
            if (label.length === 0) return '';
            const lower = label.toLowerCase();
            if (lower.startsWith('xn--')) {
              try {
                const decoded = punycodeDecode(lower.slice(4));
                if (!validateIdnaLabel(decoded)) {
                  if (!lenient) failIdna();
                }
                return lower;
              } catch (e) {
                if (e && e.code === 'ERR_INVALID_ARG_VALUE') throw e;
                if (!lenient) failIdna();
                return lower;
              }
            }
            if (/^[\x00-\x7f]*$/.test(label)) return lower;
            const norm = lower.normalize('NFC');
            if (!validateIdnaLabel(norm)) {
              if (!lenient) failIdna();
            }
            return 'xn--' + punycodeEncode(norm);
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
        const KNOWN_CONVERTERS = new Set([
          'utf-8', 'utf8', 'utf-16', 'utf16', 'utf-16le', 'utf16le', 'utf-16be', 'utf16be',
          'ucs-2', 'ucs2', 'utf-32', 'utf32', 'utf-32le', 'utf32le', 'utf-32be', 'utf32be',
          'ascii', 'us-ascii', 'latin1', 'latin-1', 'binary', 'iso-8859-1', 'iso8859-1', 'iso88591',
          'iso-8859-2', 'iso-8859-3', 'iso-8859-4', 'iso-8859-5', 'iso-8859-6', 'iso-8859-7',
          'iso-8859-8', 'iso-8859-9', 'iso-8859-10', 'iso-8859-13', 'iso-8859-14', 'iso-8859-15', 'iso-8859-16',
          'windows-1250', 'windows-1251', 'windows-1252', 'windows-1253', 'windows-1254',
          'windows-1255', 'windows-1256', 'windows-1257', 'windows-1258',
          'shift_jis', 'shift-jis', 'sjis', 'euc-jp', 'euc-kr', 'gbk', 'gb18030', 'gb2312',
          'big5', 'koi8-r', 'koi8-u', 'ibm866', 'macintosh',
        ]);
        const hasConverter = (enc) => {
          if (typeof enc !== 'string') return false;
          return KNOWN_CONVERTERS.has(enc.trim().toLowerCase());
        };
        return {
          getVersion() { return '76.1'; },
          getStringLength(str) { return String(str).length; },
          getUnicodeWidth,
          hasConverter,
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
      try {
        return origBinding(name);
      } catch {
        throw new Error(`No such module: ${name}`);
      }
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

};
