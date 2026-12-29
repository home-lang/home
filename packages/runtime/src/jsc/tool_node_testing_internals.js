// Lazy-loaded bun:internal-for-testing.exposedInternals.
globalThis.__home_tool_init_testing_internals = function(deps) {
  'use strict';
  const { builtins, Buffer, nodeErr, exposedVal } = deps;
      const exposed = exposedVal || Object.create(null);
      const kSocketSym = Symbol.for('::bunhttp2socket::');
      const h2 = builtins.http2 || {};
    if (h2.Http2Session && h2.Http2Session.prototype && !Object.getOwnPropertyDescriptor(h2.Http2Session.prototype, kSocketSym)) {
      Object.defineProperty(h2.Http2Session.prototype, kSocketSym, {
        configurable: true,
        get() { return this._rawSocket || this.socket; },
        set(v) { this._rawSocket = v; this._socketProxy = null; },
      });
    }
    const h2Native = h2[Symbol.for('::homeH2Native::')] || null;
    const NghttpError = (h2Native && h2Native.NghttpError) || class NghttpError extends Error {
      constructor(message, code) {
        super(message || 'HTTP/2 error');
        this.code = code || 'ERR_HTTP2_ERROR';
      }
    };
    const h2OptionsBuffer = new Uint32Array(14);
    const h2Util = {
      kSocket: kSocketSym,
      kAuthority: Symbol.for('nodejs.http2.authority'),
      kSensitiveHeaders: h2.sensitiveHeaders || Symbol.for('nodejs.http2.sensitiveHeaders'),
      kMaxFrameSize: 16384,
      kMaxInt: 0x7fffffff,
      NghttpError,
      updateOptionsBuffer(options) {
        let flags = 0;
        if (options && typeof options === 'object') {
          const fields = [
            ['maxDeflateDynamicTableSize', 0],
            ['maxReservedRemoteStreams', 1],
            ['maxSendHeaderBlockLength', 2],
            ['peerMaxConcurrentStreams', 3],
            ['paddingStrategy', 4],
            ['maxHeaderListPairs', 5],
            ['maxOutstandingPings', 6],
            ['maxOutstandingSettings', 7],
            ['maxSessionMemory', 8],
            ['maxSettings', 9],
            ['streamResetRate', 10],
            ['streamResetBurst', 11],
          ];
          for (let i = 0; i < fields.length; i++) {
            const [key, idx] = fields[i];
            if (typeof options[key] === 'number') {
              flags |= (1 << idx);
              h2OptionsBuffer[idx] = options[key] >>> 0;
            }
          }
          if (typeof options.strictFieldWhitespaceValidation === 'boolean') {
            flags |= (1 << 12);
            h2OptionsBuffer[12] = options.strictFieldWhitespaceValidation ? 0 : 1;
          }
        }
        h2OptionsBuffer[13] = flags >>> 0;
      },
      assertValidPseudoHeader(key) {
        if (key !== ':status' && key !== ':path' && key !== ':authority' && key !== ':scheme' && key !== ':method' && key !== ':protocol') {
          throw nodeErr('ERR_HTTP2_INVALID_PSEUDOHEADER', `"${key}" is an invalid pseudoheader or is used incorrectly`, TypeError);
        }
      },
      getAuthority(headers) {
        if (!headers || typeof headers !== 'object') return undefined;
        if (headers[':authority'] !== undefined) return headers[':authority'];
        return headers.host;
      },
      buildNgHeaderString(headers, assertValueFn, strictSingleValueFields = true) {
        const singleValSet = new Set([
          ':status', ':method', ':authority', ':scheme', ':path',
          'access-control-allow-credentials', 'access-control-max-age', 'access-control-request-method',
          'age', 'authorization', 'content-encoding', 'content-language', 'content-length',
          'content-location', 'content-md5', 'content-range', 'content-type', 'date', 'dnt',
          'etag', 'expires', 'from', 'host', 'if-match', 'if-modified-since', 'if-none-match',
          'if-range', 'if-unmodified-since', 'last-modified', 'location', 'max-forwards',
          'proxy-authorization', 'range', 'referer', 'retry-after', 'tk',
          'upgrade-insecure-requests', 'user-agent', 'x-content-type-options',
        ]);
        const forbiddenConnSet = new Set([
          'connection', 'upgrade', 'http2-settings', 'transfer-encoding', 'proxy-connection', 'keep-alive',
        ]);
        const sensSet = new Set();
        const sensSym = h2 && h2.sensitiveHeaders;
        if (sensSym && Array.isArray(headers[sensSym])) {
          for (let i = 0; i < headers[sensSym].length; i++) {
            sensSet.add(String(headers[sensSym][i]).toLowerCase());
          }
        }
        const seenPseudo = new Set();
        let pseudoStr = '';
        let regularStr = '';
        let count = 0;
        const keys = Object.keys(headers || {});
        for (let i = 0; i < keys.length; i++) {
          const rawKey = keys[i];
          if (!rawKey) continue;
          const key = rawKey.toLowerCase();
          const val = headers[rawKey];
          if (val === undefined) continue;
          if (forbiddenConnSet.has(key)) {
            throw nodeErr('ERR_HTTP2_INVALID_CONNECTION_HEADERS', `HTTP/1 Connection specific headers are forbidden: "${key}"`, TypeError);
          }
          if (key === 'te') {
            const vals = Array.isArray(val) ? val : [val];
            const ok = vals.length > 0 && vals.every((v) => String(v).toLowerCase() === 'trailers');
            if (!ok) {
              throw nodeErr('ERR_HTTP2_INVALID_CONNECTION_HEADERS', 'HTTP/1 Connection specific headers are forbidden: "te"', TypeError);
            }
          }
          const isPseudo = key[0] === ':';
          if (isPseudo) {
            if (typeof assertValueFn === 'function') assertValueFn(key);
            if (seenPseudo.has(key)) {
              throw nodeErr('ERR_HTTP2_HEADER_SINGLE_VALUE', `Header field "${key}" must only have a single value`, TypeError);
            }
            seenPseudo.add(key);
          }
          const isSens = sensSet.has(key);
          const flagSuffix = isSens ? '\x01' : '\x00';
          if (Array.isArray(val)) {
            if (val.length === 0) continue;
            if (val.length > 1 && strictSingleValueFields && singleValSet.has(key)) {
              throw nodeErr('ERR_HTTP2_HEADER_SINGLE_VALUE', `Header field "${key}" must only have a single value`, TypeError);
            }
            for (let j = 0; j < val.length; j++) {
              const entry = `${key}\x00${String(val[j])}\x00${flagSuffix}`;
              if (isPseudo) pseudoStr += entry;
              else regularStr += entry;
              count++;
            }
          } else {
            const entry = `${key}\x00${String(val)}\x00${flagSuffix}`;
            if (isPseudo) pseudoStr += entry;
            else regularStr += entry;
            count++;
          }
        }
        return [pseudoStr + regularStr, count];
      },
      toHeaderObject(rawHeaders) {
        const singleValSet = new Set([
          ':status', ':method', ':authority', ':scheme', ':path',
          'access-control-allow-credentials', 'access-control-max-age', 'access-control-request-method',
          'age', 'authorization', 'content-encoding', 'content-language', 'content-length',
          'content-location', 'content-md5', 'content-range', 'content-type', 'date', 'dnt',
          'etag', 'expires', 'from', 'host', 'if-match', 'if-modified-since', 'if-none-match',
          'if-range', 'if-unmodified-since', 'last-modified', 'location', 'max-forwards',
          'proxy-authorization', 'range', 'referer', 'retry-after', 'tk',
          'upgrade-insecure-requests', 'user-agent', 'x-content-type-options',
        ]);
        const obj = Object.create(null);
        if (!Array.isArray(rawHeaders)) return obj;
        for (let i = 0; i + 1 < rawHeaders.length; i += 2) {
          const key = String(rawHeaders[i]).toLowerCase();
          const val = rawHeaders[i + 1];
          if (key === ':status') {
            if (obj[key] === undefined) obj[key] = Number(val) | 0;
          } else if (key === 'set-cookie') {
            if (obj[key] === undefined) obj[key] = [val];
            else obj[key].push(val);
          } else if (key === 'cookie') {
            if (obj[key] === undefined) obj[key] = val;
            else obj[key] += '; ' + val;
          } else if (singleValSet.has(key)) {
            if (obj[key] === undefined) obj[key] = val;
          } else {
            if (obj[key] === undefined) obj[key] = val;
            else obj[key] += ', ' + val;
          }
        }
        return obj;
      },
      assertIsObject(value, name, types) {
        if (value !== undefined && (value === null || typeof value !== 'object' || Array.isArray(value))) {
          const fmtVal = (v) => v === null ? 'null' : (typeof v === 'string' ? `type string ('${v}')` : (typeof v === 'number' || typeof v === 'boolean' ? `type ${typeof v} (${v})` : (typeof v === 'function' ? `function ${v.name}` : `an instance of ${(v && v.constructor && v.constructor.name) || 'Object'}`)));
          let expectedStr = 'of type object';
          if (Array.isArray(types) && types.length > 0) {
            expectedStr = types.length === 1 ? (types[0] === 'Object' ? 'of type object' : `an instance of ${types[0]}`) : `one of type ${types.join(' or ')}`;
          } else if (typeof types === 'string' && types.length > 0 && types !== 'Object') {
            expectedStr = `an instance of ${types}`;
          }
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be ${expectedStr}. Received ${fmtVal(value)}`, TypeError);
        }
      },
      assertIsArray(value, name) {
        if (value !== undefined && !Array.isArray(value)) {
          const fmtVal = (v) => v === null ? 'null' : (typeof v === 'string' ? `type string ('${v}')` : (typeof v === 'number' || typeof v === 'boolean' ? `type ${typeof v} (${v})` : (typeof v === 'function' ? `function ${v.name}` : `an instance of ${(v && v.constructor && v.constructor.name) || 'Object'}`)));
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be an instance of Array. Received ${fmtVal(value)}`, TypeError);
        }
      },
      assertWithinRange(name, value, min = 0, max = 2 ** 32 - 1) {
        if (typeof value !== 'number' || value < min || value > max) {
          throw nodeErr('ERR_HTTP2_INVALID_SETTING_VALUE', `Invalid value for setting "${name}": ${value}`, RangeError);
        }
      },
      getDefaultSettings: h2.getDefaultSettings,
      getPackedSettings: h2.getPackedSettings,
      getUnpackedSettings: h2.getUnpackedSettings,
      isPayloadMeaningless(status) {
        return status === 204 || status === 205 || status === 304;
      },
      sessionName(type) {
        return type === 0 ? 'server' : (type === 1 ? 'client' : '<invalid>');
      },
      mapToHeaders(map, assertValueFn) {
        const out = [];
        if (map && typeof map === 'object') {
          for (const [k, v] of Object.entries(map)) {
            if (typeof assertValueFn === 'function') assertValueFn(k, v);
            if (Array.isArray(v)) {
              for (const item of v) out.push(k, String(item));
            } else if (v !== undefined) {
              out.push(k, String(v));
            }
          }
        }
        return out;
      },
    };
    const h2Core = {
      Http2Session: h2.Http2Session,
      ServerHttp2Session: h2.ServerHttp2Session || h2.Http2Session,
      ClientHttp2Session: h2.ClientHttp2Session || h2.Http2Session,
      Http2Stream: h2.Http2Stream,
      ClientHttp2Stream: h2.ClientHttp2Stream,
      ServerHttp2Stream: h2.ServerHttp2Stream,
      constants: h2.constants || {},
      kSocket: kSocketSym,
    };
    if (h2 && typeof h2 === 'object') {
      h2[Symbol.for('::bunhttp2internals::')] = { util: h2Util, core: h2Core };
    }
    exposed['internal/http2/util'] = h2Util;
    exposed['internal/http2/core'] = h2Core;
    exposed['internal/test/binding'] = {
      internalBinding(name) {
        if (name === 'http2') {
          const allConsts = Object.assign({}, h2.constants || {}, (h2Native && h2Native.errConstants) || {});
          return {
            constants: allConsts,
            optionsBuffer: h2OptionsBuffer,
            getDefaultSettings: h2.getDefaultSettings,
            packSettings: h2.getPackedSettings,
            unpackSettings: h2.getUnpackedSettings,
            nghttp2ErrorString: (h2Native && h2Native.nghttp2ErrorString) || ((code) => `Unknown error (${code})`),
            Http2Session: (h2Native && h2Native.NativeHttp2SessionHandle) || h2.Http2Session,
            Http2Stream: (h2Native && h2Native.NativeHttp2StreamHandle) || class NativeHttp2StreamHandle {},
          };
        }
        if (name === 'util') {
          let baseUtil = {};
          if (globalThis.process && typeof globalThis.process.binding === 'function') {
            try { baseUtil = globalThis.process.binding('util') || {}; } catch {}
          }
          return Object.assign({}, baseUtil, {
            arrayBufferViewHasBuffer(v) { return ArrayBuffer.isView(v); },
          });
        }
        if (name === 'options') {
          const map = new Map();
          const execArgv = (globalThis.process && Array.isArray(globalThis.process.execArgv)) ? globalThis.process.execArgv : [];
          for (const a of execArgv) {
            const eq = a.indexOf('=');
            if (eq !== -1) map.set(a.slice(0, eq), a.slice(eq + 1));
            else map.set(a, true);
          }
          return { getCLIOptionsValues: () => map, getCLIOptionsInfo: () => new Map() };
        }
        if (globalThis.process && typeof globalThis.process.binding === 'function') {
          try { return globalThis.process.binding(name); } catch {}
        }
        return {};
      },
      primordials: Object.freeze({
        ObjectAssign: Object.assign,
        ObjectCreate: Object.create,
        ObjectKeys: Object.keys,
        ArrayIsArray: Array.isArray,
        Promise,
        Map,
        Set,
        Symbol,
      }),
    };
    if (builtins.async_hooks) {
      const ah = builtins.async_hooks;
      exposed['internal/async_hooks'] = {
        executionAsyncId: ah.executionAsyncId,
        triggerAsyncId: ah.triggerAsyncId,
        executionAsyncResource: ah.executionAsyncResource,
        AsyncResource: ah.AsyncResource,
        AsyncLocalStorage: ah.AsyncLocalStorage,
        createHook: ah.createHook,
        enabledHooksExist: () => Boolean(globalThis.__home_async_hooks_internal && typeof globalThis.__home_async_hooks_internal.enabledHooksExist === 'function' && globalThis.__home_async_hooks_internal.enabledHooksExist()),
        newAsyncId: () => (globalThis.__home_async_hooks_internal ? globalThis.__home_async_hooks_internal.allocId() : 2),
        defaultTriggerAsyncIdScope(_id, fn, ...args) { return fn(...args); },
        registerDestroyHook() {},
        symbols: {
          async_id_symbol: Symbol('asyncId'),
          trigger_async_id_symbol: Symbol('triggerAsyncId'),
          owner_symbol: Symbol('owner'),
        },
      };
    }
    if (builtins['internal/async_context_frame']) {
      exposed['internal/async_context_frame'] = builtins['internal/async_context_frame'];
    }
    exposed['internal/timers'] = {
      kTimeout: Symbol.for('::buntimeout::'),
      getLibuvNow() {
        return Math.floor(typeof globalThis.performance === 'object' && typeof globalThis.performance.now === 'function' ? globalThis.performance.now() : Date.now());
      },
    };
    if (builtins.stream) {
      exposed['internal/streams/add-abort-signal'] = {
        addAbortSignal: builtins.stream.addAbortSignal,
        addAbortSignalNoValidate(signal, s) {
          if (!signal || typeof signal !== 'object' || typeof signal.addEventListener !== 'function') return s;
          return builtins.stream.addAbortSignal(signal, s);
        },
      };
    }
    exposed['internal/util/inspector'] = {
      isInspectorMessage: () => false,
      sendInspectorCommand: (cb, onError) => {
        if (!globalThis.process || !globalThis.process.features || !globalThis.process.features.inspector) {
          if (typeof onError === 'function') return onError();
          return;
        }
        if (typeof cb === 'function') return cb();
      },
    };
    if (builtins.net && builtins.net.Socket) {
      class JSStreamSocket extends builtins.net.Socket {
        constructor(stream) {
          super();
          this.stream = stream;
          this._handleClosed = false;
          Object.defineProperty(this, 'writableHighWaterMark', {
            configurable: true,
            enumerable: true,
            get() {
              return (stream && typeof stream.writableHighWaterMark === 'number') ? stream.writableHighWaterMark : 16384;
            },
          });
          const self = this;
          this._handle = {
            shutdown(req) {
              if (self.destroyed || self._handleClosed) {
                queueMicrotask(() => {
                  if (req && typeof req.oncomplete === 'function') req.oncomplete(-1);
                });
                return 0;
              }
              const finishShutdown = () => {
                if (stream && typeof stream.end === 'function' && !stream.writableEnded) {
                  try { stream.end(); } catch {}
                }
                if (req && typeof req.oncomplete === 'function') req.oncomplete(0);
              };
              if (stream && stream.writableNeedDrain) {
                stream.once('drain', finishShutdown);
              } else {
                queueMicrotask(finishShutdown);
              }
              return 0;
            },
            close(cb) {
              self._handleClosed = true;
              if (typeof cb === 'function') queueMicrotask(cb);
            },
          };
          if (stream && typeof stream.on === 'function') {
            stream.on('data', (chunk) => {
              if (!(chunk instanceof Uint8Array)) {
                self.emit('error', nodeErr('ERR_STREAM_WRAP', 'Stream has StringDecoder set or is in objectMode'));
                return;
              }
              self.push(chunk);
            });
            stream.on('end', () => { self.push(null); });
            stream.on('error', (err) => { self.emit('error', err); });
          }
        }
        write(chunk, encoding, cb) {
          if (this.stream && typeof this.stream.write === 'function') {
            return this.stream.write(chunk, encoding, cb);
          }
          return super.write(chunk, encoding, cb);
        }
        destroy(err) {
          this._handleClosed = true;
          return super.destroy(err);
        }
      }
      JSStreamSocket.StreamWrap = JSStreamSocket;
      exposed['internal/js_stream_socket'] = JSStreamSocket;
    }
    exposed['internal/deps/undici/undici'] = {
      fetch: globalThis.fetch,
      Headers: globalThis.Headers,
      Request: globalThis.Request,
      Response: globalThis.Response,
      FormData: globalThis.FormData,
      WebSocket: globalThis.WebSocket,
      CloseEvent: globalThis.CloseEvent,
      MessageEvent: globalThis.MessageEvent,
    };
    exposed['internal/util'] = builtins.util || {};
    exposed['internal/util/types'] = (builtins.util && builtins.util.types) || {};
    exposed['internal/buffer'] = builtins.buffer || {};

  return exposed;
};
