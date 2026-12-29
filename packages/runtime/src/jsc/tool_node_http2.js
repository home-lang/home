// Lazy-loaded RFC 7540 node:http2 compatibility module.
globalThis.__home_tool_init_http2 = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr } = deps;
    const netMod = builtins.net;
    const HTTP2_PREFACE = Buffer.from('PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n', 'ascii');
    class NghttpError extends Error {
      constructor(message, code) {
        const isNum = typeof message === 'number';
        const msg = isNum ? (NGHTTP2_ERR_STRINGS[message] || 'Unknown error code') : (message || 'HTTP/2 error');
        super(msg);
        this.code = code || 'ERR_HTTP2_ERROR';
        if (isNum) this.errno = message;
      }
      toString() {
        return `Error [${this.code}]: ${this.message}`;
      }
    }
    class NativeHttp2StreamHandle {}
    class NativeHttp2SessionHandle {}
    const NGHTTP2_ERR_CONSTANTS = Object.freeze({
      NGHTTP2_ERR_DEFERRED: -508,
      NGHTTP2_ERR_NOMEM: -901,
      NGHTTP2_ERR_STREAM_ID_NOT_AVAILABLE: -509,
      NGHTTP2_ERR_INVALID_ARGUMENT: -501,
      NGHTTP2_ERR_STREAM_CLOSED: -510,
      NGHTTP2_ERR_FRAME_SIZE_ERROR: -522,
    });
    const NGHTTP2_ERR_STRINGS = {
      [-501]: 'Invalid argument',
      [-502]: 'Buffer is too small',
      [-503]: 'The user callback function failed',
      [-504]: 'The user callback function failed due to the temporal error',
      [-505]: 'Protocol error',
      [-506]: 'Invalid frame size',
      [-507]: 'EOF',
      [-508]: 'Deferred',
      [-509]: 'Stream ID is not available',
      [-510]: 'Stream was already closed or invalid',
      [-511]: 'Stream is closing',
      [-512]: 'The stream is already closed',
      [-513]: 'Invalid stream ID',
      [-514]: 'Invalid stream state',
      [-515]: 'Deferred data exist',
      [-516]: 'Start stream not allowed',
      [-517]: 'GOAWAY has already been sent',
      [-518]: 'The received frame contains the invalid header block',
      [-519]: 'Invalid state',
      [-521]: 'Temporal callback failure',
      [-522]: 'Frame size error',
      [-523]: 'Header block inflation failed',
      [-524]: 'Flow control error',
      [-525]: 'Insufficient buffer size',
      [-526]: 'Pause',
      [-527]: 'Too many inflight settings',
      [-528]: 'Push disabled',
      [-529]: 'Data exist',
      [-530]: 'Session closing',
      [-531]: 'Invalid HTTP header field was received',
      [-532]: 'Violation in HTTP messaging rule',
      [-533]: 'Refused stream',
      [-534]: 'Internal error',
      [-535]: 'Cancel',
      [-536]: 'Settings expected',
      [-901]: 'Out of memory',
      [-902]: 'The user callback function failed',
    };
    const nghttp2ErrorStringImpl = (code) => NGHTTP2_ERR_STRINGS[Number(code)] || `Unknown error (${code})`;
    const failWithNghttpHook = (stream, methodName) => {
      const fn = NativeHttp2StreamHandle.prototype[methodName];
      if (typeof fn !== 'function') return false;
      const ret = fn.call(stream);
      if (typeof ret === 'number' && ret < 0) {
        const err = new NghttpError(nghttp2ErrorStringImpl(ret), 'ERR_HTTP2_ERROR');
        if (stream.session && !stream.session.destroyed) {
          const rstPayload = Buffer.alloc(4);
          rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR >>> 0, 0);
          stream.session._sendFrame(FRAME_RST_STREAM, 0, stream.id, rstPayload);
        }
        stream.rstCode = HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR;
        queueMicrotask(() => {
          stream.emit('error', err);
          if (!stream.closed && !stream.destroyed) {
            stream.closed = true;
            stream.destroyed = true;
            stream.emit('close');
          }
        });
        return true;
      }
      return false;
    };
    const FRAME_DATA = 0x0;
    const FRAME_HEADERS = 0x1;
    const FRAME_PRIORITY = 0x2;
    const FRAME_RST_STREAM = 0x3;
    const FRAME_SETTINGS = 0x4;
    const FRAME_PUSH_PROMISE = 0x5;
    const FRAME_PING = 0x6;
    const FRAME_GOAWAY = 0x7;
    const FRAME_WINDOW_UPDATE = 0x8;
    const FRAME_CONTINUATION = 0x9;
    const FLAG_END_STREAM = 0x1;
    const FLAG_ACK = 0x1;
    const FLAG_END_HEADERS = 0x4;

    const HTTP2_CONSTANTS = Object.freeze({
      NGHTTP2_SESSION_SERVER: 0,
      NGHTTP2_SESSION_CLIENT: 1,
      NGHTTP2_STREAM_STATE_IDLE: 1,
      NGHTTP2_STREAM_STATE_OPEN: 2,
      NGHTTP2_STREAM_STATE_RESERVED_LOCAL: 3,
      NGHTTP2_STREAM_STATE_RESERVED_REMOTE: 4,
      NGHTTP2_STREAM_STATE_HALF_CLOSED_LOCAL: 5,
      NGHTTP2_STREAM_STATE_HALF_CLOSED_REMOTE: 6,
      NGHTTP2_STREAM_STATE_CLOSED: 7,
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
      HTTP2_HEADER_ACCEPT_RANGES: 'accept-ranges',
      HTTP2_HEADER_ACCESS_CONTROL_ALLOW_CREDENTIALS: 'access-control-allow-credentials',
      HTTP2_HEADER_ACCESS_CONTROL_ALLOW_HEADERS: 'access-control-allow-headers',
      HTTP2_HEADER_ACCESS_CONTROL_ALLOW_METHODS: 'access-control-allow-methods',
      HTTP2_HEADER_ACCESS_CONTROL_ALLOW_ORIGIN: 'access-control-allow-origin',
      HTTP2_HEADER_ACCESS_CONTROL_EXPOSE_HEADERS: 'access-control-expose-headers',
      HTTP2_HEADER_ACCESS_CONTROL_MAX_AGE: 'access-control-max-age',
      HTTP2_HEADER_ACCESS_CONTROL_REQUEST_HEADERS: 'access-control-request-headers',
      HTTP2_HEADER_ACCESS_CONTROL_REQUEST_METHOD: 'access-control-request-method',
      HTTP2_HEADER_AGE: 'age',
      HTTP2_HEADER_ALLOW: 'allow',
      HTTP2_HEADER_AUTHORIZATION: 'authorization',
      HTTP2_HEADER_CACHE_CONTROL: 'cache-control',
      HTTP2_HEADER_CONNECTION: 'connection',
      HTTP2_HEADER_CONTENT_DISPOSITION: 'content-disposition',
      HTTP2_HEADER_CONTENT_ENCODING: 'content-encoding',
      HTTP2_HEADER_CONTENT_LANGUAGE: 'content-language',
      HTTP2_HEADER_CONTENT_LENGTH: 'content-length',
      HTTP2_HEADER_CONTENT_LOCATION: 'content-location',
      HTTP2_HEADER_CONTENT_MD5: 'content-md5',
      HTTP2_HEADER_CONTENT_RANGE: 'content-range',
      HTTP2_HEADER_CONTENT_TYPE: 'content-type',
      HTTP2_HEADER_COOKIE: 'cookie',
      HTTP2_HEADER_DATE: 'date',
      HTTP2_HEADER_DNT: 'dnt',
      HTTP2_HEADER_ETAG: 'etag',
      HTTP2_HEADER_EXPECT: 'expect',
      HTTP2_HEADER_EXPIRES: 'expires',
      HTTP2_HEADER_FORWARDED: 'forwarded',
      HTTP2_HEADER_FROM: 'from',
      HTTP2_HEADER_HOST: 'host',
      HTTP2_HEADER_HTTP2_SETTINGS: 'http2-settings',
      HTTP2_HEADER_IF_MATCH: 'if-match',
      HTTP2_HEADER_IF_MODIFIED_SINCE: 'if-modified-since',
      HTTP2_HEADER_IF_NONE_MATCH: 'if-none-match',
      HTTP2_HEADER_IF_RANGE: 'if-range',
      HTTP2_HEADER_IF_UNMODIFIED_SINCE: 'if-unmodified-since',
      HTTP2_HEADER_KEEP_ALIVE: 'keep-alive',
      HTTP2_HEADER_LAST_MODIFIED: 'last-modified',
      HTTP2_HEADER_LINK: 'link',
      HTTP2_HEADER_LOCATION: 'location',
      HTTP2_HEADER_MAX_FORWARDS: 'max-forwards',
      HTTP2_HEADER_ORIGIN: 'origin',
      HTTP2_HEADER_PREFER: 'prefer',
      HTTP2_HEADER_PROXY_AUTHENTICATE: 'proxy-authenticate',
      HTTP2_HEADER_PROXY_AUTHORIZATION: 'proxy-authorization',
      HTTP2_HEADER_PROXY_CONNECTION: 'proxy-connection',
      HTTP2_HEADER_RANGE: 'range',
      HTTP2_HEADER_REFERER: 'referer',
      HTTP2_HEADER_REFRESH: 'refresh',
      HTTP2_HEADER_RETRY_AFTER: 'retry-after',
      HTTP2_HEADER_SERVER: 'server',
      HTTP2_HEADER_SET_COOKIE: 'set-cookie',
      HTTP2_HEADER_STRICT_TRANSPORT_SECURITY: 'strict-transport-security',
      HTTP2_HEADER_TE: 'te',
      HTTP2_HEADER_TK: 'tk',
      HTTP2_HEADER_TRAILER: 'trailer',
      HTTP2_HEADER_TRANSFER_ENCODING: 'transfer-encoding',
      HTTP2_HEADER_UPGRADE: 'upgrade',
      HTTP2_HEADER_UPGRADE_INSECURE_REQUESTS: 'upgrade-insecure-requests',
      HTTP2_HEADER_USER_AGENT: 'user-agent',
      HTTP2_HEADER_VARY: 'vary',
      HTTP2_HEADER_VIA: 'via',
      HTTP2_HEADER_WARNING: 'warning',
      HTTP2_HEADER_WWW_AUTHENTICATE: 'www-authenticate',
      HTTP2_HEADER_X_CONTENT_TYPE_OPTIONS: 'x-content-type-options',
      HTTP2_HEADER_X_FRAME_OPTIONS: 'x-frame-options',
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
      checkU32('initialWindowSize', settings.initialWindowSize, 0, 0x7fffffff);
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

    function getUnpackedSettings(buf, opts) {
      if (!Buffer.isBuffer(buf) && !(ArrayBuffer.isView(buf) && !(buf instanceof DataView))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buf" argument must be an instance of Buffer or TypedArray.${h2FmtReceived(buf)}`, TypeError);
      }
      const b = Buffer.isBuffer(buf)
        ? buf
        : (buf instanceof Uint8Array
          ? Buffer.from(buf.buffer, buf.byteOffset, buf.byteLength)
          : Buffer.from(buf));
      if (b.length % 6 !== 0) throw nodeErr('ERR_HTTP2_INVALID_PACKED_SETTINGS_LENGTH', 'Packed settings length must be a multiple of six', RangeError);
      const out = getDefaultSettings();
      let custom = null;
      for (let i = 0; i < b.length; i += 6) {
        const id = b.readUInt16BE(i);
        const val = b.readUInt32BE(i + 2);
        if (id === 1) out.headerTableSize = val;
        else if (id === 2) out.enablePush = val !== 0;
        else if (id === 3) out.maxConcurrentStreams = val;
        else if (id === 4) out.initialWindowSize = val;
        else if (id === 5) out.maxFrameSize = val;
        else if (id === 6) { out.maxHeaderListSize = val; out.maxHeaderSize = val; }
        else if (id === 8) out.enableConnectProtocol = val !== 0;
        else {
          if (!custom) custom = {};
          custom[String(id)] = val;
        }
      }
      if (custom) out.customSettings = custom;
      if (opts && typeof opts === 'object' && opts.validate) {
        validateH2Settings(out);
      }
      return out;
    }

    const REQUEST_PSEUDO_HEADERS = new Set([':method', ':path', ':scheme', ':authority', ':protocol']);
    const SINGLE_VALUE_H2_HEADERS = new Set([
      'content-length', 'age', 'authorization', 'content-type', 'etag', 'expires',
      'from', 'host', 'if-modified-since', 'if-unmodified-since', 'last-modified',
      'location', 'max-forwards', 'proxy-authorization', 'referer', 'retry-after',
      'server', 'user-agent',
    ]);
    const H2_WS_EDGE_RE = /^[ \t]|[ \t]$/;
    const H2_BAD_PATH_RE = /[\x00-\x20\x7f]/;

    function hasBadH2HeaderVal(s) {
      for (let j = 0; j < s.length; j++) {
        const ch = s.charCodeAt(j);
        if (ch > 0xff || ch === 0x0d || ch === 0x0a || ch === 0x00 || (ch < 0x20 && ch !== 0x09) || ch === 0x7f) return true;
      }
      return false;
    }

    // #533: Strict RFC 7540 header validation
    function validateH2Headers(headers, isResponse, strictSingleValue = true) {
      if (!headers || typeof headers !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Headers must be an object', TypeError);
      }
      const resObj = Object.create(null);
      let regular = null;
      const keys = Object.keys(headers);
      for (let ki = 0; ki < keys.length; ki++) {
        const key = keys[ki];
        if (key === '') continue;
        const val = headers[key];
        if (val === undefined) continue;
        if (key.charCodeAt(0) === 58) {
          if (isResponse && key !== ':status') {
            throw nodeErr('ERR_HTTP2_INVALID_PSEUDOHEADER', `Invalid response pseudo-header: ${key}`);
          }
          if (!isResponse && !REQUEST_PSEUDO_HEADERS.has(key)) {
            throw nodeErr('ERR_HTTP2_INVALID_PSEUDOHEADER', `Invalid request pseudo-header: ${key}`);
          }
          if (key === ':status') {
            const code = Number(val);
            if (!Number.isInteger(code) || code < 100 || code > 599) {
              throw nodeErr('ERR_HTTP2_STATUS_INVALID', `Invalid status code: ${val}`, RangeError);
            }
            resObj[key] = code;
          } else {
            resObj[key] = String(val);
          }
          continue;
        }
        const lowerKey = key.toLowerCase();
        if (!HEADER_NAME_RE.test(lowerKey)) {
          throw nodeErr('ERR_INVALID_HTTP_TOKEN', `Header name must be a valid HTTP/2 token: "${key}"`, TypeError);
        }
        if (FORBIDDEN_H2_HEADERS.has(lowerKey)) {
          throw nodeErr('ERR_HTTP2_INVALID_CONNECTION_HEADERS', `HTTP/1 Connection specific headers are forbidden: "${lowerKey}"`, TypeError);
        }
        if (lowerKey === 'te' && String(val).toLowerCase() !== 'trailers') {
          throw nodeErr('ERR_HTTP2_INVALID_CONNECTION_HEADERS', 'Only "trailers" is allowed for the "te" header in HTTP/2', TypeError);
        }
        if (regular === null) regular = Object.create(null);
        const hasPrev = Object.prototype.hasOwnProperty.call(regular, lowerKey);
        if (strictSingleValue && SINGLE_VALUE_H2_HEADERS.has(lowerKey) && (hasPrev || (Array.isArray(val) && val.length > 1))) {
          throw nodeErr('ERR_HTTP2_HEADER_SINGLE_VALUE', `Header field "${lowerKey}" must only have a single value`, TypeError);
        }
        let itemVal;
        if (isResponse) {
          if (Array.isArray(val)) {
            const kept = [];
            for (let vi = 0; vi < val.length; vi++) {
              const s = String(val[vi]);
              if (!hasBadH2HeaderVal(s)) kept.push(s);
            }
            if (kept.length === 0) continue;
            itemVal = kept;
          } else {
            const s = String(val);
            if (hasBadH2HeaderVal(s)) continue;
            itemVal = s;
          }
        } else if (Array.isArray(val)) {
          const arr = new Array(val.length);
          for (let vi = 0; vi < val.length; vi++) arr[vi] = String(val[vi]);
          itemVal = arr;
        } else {
          itemVal = String(val);
        }
        if (hasPrev) {
          const prev = regular[lowerKey];
          if (Array.isArray(prev)) {
            if (Array.isArray(itemVal)) prev.push(...itemVal);
            else prev.push(itemVal);
          } else {
            regular[lowerKey] = Array.isArray(itemVal) ? [prev, ...itemVal] : [prev, itemVal];
          }
        } else {
          regular[lowerKey] = itemVal;
        }
      }
      if (regular !== null) {
        for (const rk in regular) resObj[rk] = regular[rk];
      }
      if (headers[sensitiveHeaders] && Array.isArray(headers[sensitiveHeaders])) {
        const sIn = headers[sensitiveHeaders];
        const sOut = new Array(sIn.length);
        for (let si = 0; si < sIn.length; si++) sOut[si] = String(sIn[si]).toLowerCase();
        resObj[sensitiveHeaders] = sOut;
      }
      return resObj;
    }

    const EMPTY_H2_BUF = Buffer.alloc(0);
    function encodeH2Frame(type, flags, streamId, payload) {
      const body = payload ? (Buffer.isBuffer(payload) ? payload : Buffer.from(payload)) : EMPTY_H2_BUF;
      const len = body.length;
      const frame = Buffer.allocUnsafe(9 + len);
      frame[0] = (len >> 16) & 0xff;
      frame[1] = (len >> 8) & 0xff;
      frame[2] = len & 0xff;
      frame[3] = type & 0xff;
      frame[4] = flags & 0xff;
      const sid = streamId & 0x7fffffff;
      frame[5] = (sid >>> 24) & 0xff;
      frame[6] = (sid >>> 16) & 0xff;
      frame[7] = (sid >>> 8) & 0xff;
      frame[8] = sid & 0xff;
      if (len > 0) body.copy(frame, 9);
      return frame;
    }

    const h2DcChannelCache = Object.create(null);
    function hasH2DcSubs(channelName) {
      let ch = h2DcChannelCache[channelName];
      if (ch === undefined) {
        const dcMod = builtins.diagnostics_channel || builtins['node:diagnostics_channel'];
        if (!dcMod || typeof dcMod.channel !== 'function') return false;
        ch = dcMod.channel(channelName);
        h2DcChannelCache[channelName] = ch;
      }
      return Boolean(ch && ch.hasSubscribers);
    }
    function publishH2Dc(channelName, message) {
      let ch = h2DcChannelCache[channelName];
      if (ch === undefined) {
        const dcMod = builtins.diagnostics_channel || builtins['node:diagnostics_channel'];
        if (!dcMod || typeof dcMod.channel !== 'function') return;
        ch = dcMod.channel(channelName);
        h2DcChannelCache[channelName] = ch;
      }
      if (ch && ch.hasSubscribers) ch.publish(message);
    }
    let h2CachedDateSec = -1;
    let h2CachedDateStr = '';
    function getH2DateStr() {
      const sec = Math.floor(Date.now() / 1000);
      if (sec !== h2CachedDateSec) {
        h2CachedDateSec = sec;
        h2CachedDateStr = new Date(sec * 1000).toUTCString();
      }
      return h2CachedDateStr;
    }

    const kRawH2Headers = Symbol('kRawH2Headers');
    function buildRawH2Pairs(headers) {
      if (headers && Array.isArray(headers[kRawH2Headers])) return headers[kRawH2Headers].slice();
      const raw = [];
      if (headers && typeof headers === 'object') {
        for (const k of Object.keys(headers)) {
          const v = headers[k];
          if (v === undefined) continue;
          const lk = k.toLowerCase();
          if (Array.isArray(v)) {
            for (const item of v) raw.push(lk, String(item));
          } else {
            raw.push(lk, String(v));
          }
        }
      }
      return raw;
    }

    function normalizeH2InputHeaders(headers) {
      const out = Object.create(null);
      if (Array.isArray(headers)) {
        const rawPairs = [];
        const sent = Object.create(null);
        for (let i = 0; i + 1 < headers.length; i += 2) {
          const origKey = String(headers[i]);
          const valStr = String(headers[i + 1]);
          rawPairs.push(origKey.toLowerCase(), valStr);
          if (Object.prototype.hasOwnProperty.call(sent, origKey)) {
            if (Array.isArray(sent[origKey])) sent[origKey].push(valStr);
            else sent[origKey] = [sent[origKey], valStr];
          } else {
            sent[origKey] = valStr;
          }
          const lk = origKey.toLowerCase();
          if (Object.prototype.hasOwnProperty.call(out, lk)) {
            if (Array.isArray(out[lk])) out[lk].push(valStr);
            else out[lk] = [out[lk], valStr];
          } else {
            out[lk] = valStr;
          }
        }
        Object.defineProperty(out, kRawH2Headers, { value: rawPairs, enumerable: false, configurable: true });
        Object.defineProperty(out, '_sentHeadersPreserveCase', { value: sent, enumerable: false, configurable: true });
      } else if (headers && typeof headers === 'object') {
        for (const k of Object.keys(headers)) {
          if (k === '') continue;
          if (headers[k] !== undefined) out[k] = headers[k];
        }
      }
      if (headers && Array.isArray(headers[sensitiveHeaders])) {
        out[sensitiveHeaders] = headers[sensitiveHeaders].slice();
      }
      return out;
    }

    function encodeHeaderBlock(headers, rawPairs, alreadyOrdered = false) {
      let sensSet = null;
      const sensList = headers && headers[sensitiveHeaders];
      if (Array.isArray(sensList) && sensList.length > 0) {
        sensSet = new Set();
        for (let i = 0; i < sensList.length; i++) sensSet.add(String(sensList[i]).toLowerCase());
      }
      if (headers && typeof headers.cookie === 'string' && headers.cookie.length < 20) {
        if (!sensSet) sensSet = new Set();
        sensSet.add('cookie');
      }
      const effRaw = Array.isArray(rawPairs) ? rawPairs : (headers && Array.isArray(headers[kRawH2Headers]) ? headers[kRawH2Headers] : null);
      if (alreadyOrdered && !sensSet && !effRaw) {
        return Buffer.from(JSON.stringify(headers), 'utf8');
      }
      let orderedHdrs;
      if (alreadyOrdered) {
        orderedHdrs = headers;
      } else {
        orderedHdrs = Object.create(null);
        if (headers && typeof headers === 'object') {
          const keys = Object.keys(headers);
          for (let i = 0; i < keys.length; i++) {
            if (keys[i].charCodeAt(0) === 58) orderedHdrs[keys[i]] = headers[keys[i]];
          }
          for (let i = 0; i < keys.length; i++) {
            if (keys[i].charCodeAt(0) !== 58) orderedHdrs[keys[i]] = headers[keys[i]];
          }
        }
      }
      if ((sensSet && sensSet.size > 0) || effRaw) {
        const wire = Object.assign(Object.create(null), orderedHdrs);
        if (sensSet && sensSet.size > 0) {
          const ordered = [];
          for (const k in orderedHdrs) {
            const lk = k.toLowerCase();
            if (sensSet.has(lk)) ordered.push(lk);
          }
          wire.__h2_sensitive = ordered;
        }
        if (effRaw) wire.__h2_raw = effRaw;
        return Buffer.from(JSON.stringify(wire), 'utf8');
      }
      return Buffer.from(JSON.stringify(orderedHdrs), 'utf8');
    }
    const HPACK_STATIC_TABLE = [
      null,
      [':authority', ''], [':method', 'GET'], [':method', 'POST'], [':path', '/'],
      [':path', '/index.html'], [':scheme', 'http'], [':scheme', 'https'], [':status', '200'],
      [':status', '204'], [':status', '206'], [':status', '304'], [':status', '400'],
      [':status', '404'], [':status', '500'], ['accept-charset', ''], ['accept-encoding', 'gzip, deflate'],
      ['accept-language', ''], ['accept-ranges', ''], ['accept', ''], ['access-control-allow-origin', ''],
      ['age', ''], ['allow', ''], ['authorization', ''], ['cache-control', ''],
      ['content-disposition', ''], ['content-encoding', ''], ['content-language', ''], ['content-length', ''],
      ['content-location', ''], ['content-range', ''], ['content-type', ''], ['cookie', ''],
      ['date', ''], ['etag', ''], ['expect', ''], ['expires', ''], ['from', ''], ['host', ''],
      ['if-match', ''], ['if-modified-since', ''], ['if-none-match', ''], ['if-range', ''],
      ['if-unmodified-since', ''], ['last-modified', ''], ['link', ''], ['location', ''],
      ['max-forwards', ''], ['proxy-authenticate', ''], ['proxy-authorization', ''], ['range', ''],
      ['referer', ''], ['refresh', ''], ['retry-after', ''], ['server', ''], ['set-cookie', ''],
      ['strict-transport-security', ''], ['transfer-encoding', ''], ['user-agent', ''],
      ['vary', ''], ['via', ''], ['www-authenticate', ''],
    ];
    const HPACK_HUFF_ASCII = [
      [0x14,6],[0x3f8,10],[0x3f9,10],[0xffa,12],[0x1ff9,13],[0x15,6],[0xf8,8],[0x7fa,11],
      [0x3fa,10],[0x3fb,10],[0xf9,8],[0x7fb,11],[0xfa,8],[0x16,6],[0x17,6],[0x18,6],
      [0x0,5],[0x1,5],[0x2,5],[0x19,6],[0x1a,6],[0x1b,6],[0x1c,6],[0x1d,6],
      [0x1e,6],[0x1f,6],[0x5c,7],[0xfb,8],[0x7ffc,15],[0x20,6],[0xffb,12],[0x3fc,10],
      [0x1ffa,13],[0x21,6],[0x5d,7],[0x5e,7],[0x5f,7],[0x60,7],[0x61,7],[0x62,7],
      [0x63,7],[0x64,7],[0x65,7],[0x66,7],[0x67,7],[0x68,7],[0x69,7],[0x6a,7],
      [0x6b,7],[0x6c,7],[0x6d,7],[0x6e,7],[0x6f,7],[0x70,7],[0x71,7],[0x72,7],
      [0xfc,8],[0x73,7],[0xfd,8],[0x1ffb,13],[0x7fff0,19],[0x1ffc,13],[0x3ffc,14],[0x22,6],
      [0x7ffd,15],[0x3,5],[0x23,6],[0x4,5],[0x24,6],[0x5,5],[0x25,6],[0x26,6],
      [0x27,6],[0x6,5],[0x74,7],[0x75,7],[0x28,6],[0x29,6],[0x2a,6],[0x7,5],
      [0x2b,6],[0x76,7],[0x2c,6],[0x8,5],[0x9,5],[0x2d,6],[0x77,7],[0x78,7],
      [0x79,7],[0x7a,7],[0x7b,7],[0x7ffe,15],[0x7fc,11],[0x3ffd,14],[0x1ffd,13],
    ];
    let hpackHuffTrie = null;
    function getHpackHuffTrie() {
      if (hpackHuffTrie) return hpackHuffTrie;
      const root = Object.create(null);
      for (let i = 0; i < HPACK_HUFF_ASCII.length; i++) {
        const entry = HPACK_HUFF_ASCII[i];
        const code = entry[0];
        const bits = entry[1];
        let node = root;
        for (let b = bits - 1; b >= 0; b--) {
          const bit = (code >>> b) & 1;
          if (!node[bit]) node[bit] = Object.create(null);
          node = node[bit];
        }
        node.ch = i + 0x20;
      }
      hpackHuffTrie = root;
      return root;
    }
    function hpackHuffEncode(str) {
      const out = [];
      let acc = 0;
      let accBits = 0;
      for (let i = 0; i < str.length; i++) {
        const c = str.charCodeAt(i);
        if (c < 0x20 || c > 0x7e) return null;
        const entry = HPACK_HUFF_ASCII[c - 0x20];
        const bits = entry[1];
        const mul = 1 << bits;
        acc = acc * mul + entry[0];
        accBits += bits;
        while (accBits >= 8) {
          accBits -= 8;
          const div = 1 << accBits;
          out.push(Math.floor(acc / div) & 0xff);
          acc = acc % div;
        }
      }
      if (accBits > 0) {
        out.push(((acc << (8 - accBits)) | ((1 << (8 - accBits)) - 1)) & 0xff);
      }
      return Buffer.from(out);
    }
    function hpackHuffDecode(buf) {
      const root = getHpackHuffTrie();
      let out = '';
      let node = root;
      for (let i = 0; i < buf.length; i++) {
        const byte = buf[i];
        for (let b = 7; b >= 0; b--) {
          const bit = (byte >> b) & 1;
          node = node[bit];
          if (!node) return buf.toString('hex');
          if (node.ch !== undefined) {
            out += String.fromCharCode(node.ch);
            node = root;
          }
        }
      }
      return out;
    }
    function hpackWriteInt(out, prefixBits, firstByteMask, val) {
      const maxPrefix = (1 << prefixBits) - 1;
      if (val < maxPrefix) {
        out.push(firstByteMask | val);
        return;
      }
      out.push(firstByteMask | maxPrefix);
      let rem = val - maxPrefix;
      while (rem >= 128) {
        out.push((rem & 0x7f) | 0x80);
        rem = Math.floor(rem / 128);
      }
      out.push(rem & 0x7f);
    }
    function hpackWriteStr(out, str) {
      const s = String(str);
      const huff = hpackHuffEncode(s);
      if (huff && huff.length <= s.length) {
        hpackWriteInt(out, 7, 0x80, huff.length);
        for (let i = 0; i < huff.length; i++) out.push(huff[i]);
      } else {
        const raw = Buffer.from(s, 'latin1');
        hpackWriteInt(out, 7, 0x00, raw.length);
        for (let i = 0; i < raw.length; i++) out.push(raw[i]);
      }
    }
    function encodeHpackHeaderBlock(headers, noIndex = false) {
      const out = [];
      const keys = Object.keys(headers || {});
      const ordered = [];
      for (let i = 0; i < keys.length; i++) { if (keys[i].startsWith(':')) ordered.push(keys[i]); }
      for (let i = 0; i < keys.length; i++) { if (!keys[i].startsWith(':')) ordered.push(keys[i]); }
      for (let i = 0; i < ordered.length; i++) {
        const k = ordered[i];
        const rawVal = headers[k];
        if (rawVal === undefined) continue;
        const vals = Array.isArray(rawVal) ? rawVal : [rawVal];
        for (let vi = 0; vi < vals.length; vi++) {
          const v = String(vals[vi]);
          let exactIdx = 0;
          let nameIdx = 0;
          for (let si = 1; si < HPACK_STATIC_TABLE.length; si++) {
            const st = HPACK_STATIC_TABLE[si];
            if (st[0] === k) {
              if (nameIdx === 0) nameIdx = si;
              if (st[1] === v) { exactIdx = si; break; }
            }
          }
          if (exactIdx > 0) {
            hpackWriteInt(out, 7, 0x80, exactIdx);
          } else if (nameIdx > 0) {
            if (noIndex) hpackWriteInt(out, 4, 0x00, nameIdx);
            else hpackWriteInt(out, 6, 0x40, nameIdx);
            hpackWriteStr(out, v);
          } else {
            out.push(noIndex ? 0x00 : 0x40);
            hpackWriteStr(out, k);
            hpackWriteStr(out, v);
          }
        }
      }
      return Buffer.from(out);
    }
    function decodeHpackHeaderBlock(buf, dynState) {
      const out = Object.create(null);
      const raw = [];
      let pos = 0;
      const readInt = (prefixBits) => {
        const mask = (1 << prefixBits) - 1;
        let v = buf[pos++] & mask;
        if (v < mask) return v;
        let m = 0;
        while (pos < buf.length) {
          const b = buf[pos++];
          v += (b & 0x7f) * Math.pow(2, m);
          m += 7;
          if ((b & 0x80) === 0) break;
        }
        return v;
      };
      const readStr = () => {
        if (pos >= buf.length) throw new Error('Invalid HPACK');
        const huff = (buf[pos] & 0x80) !== 0;
        const len = readInt(7);
        if (pos + len > buf.length) throw new Error('Truncated HPACK string');
        const slice = buf.subarray(pos, pos + len);
        pos += len;
        return huff ? hpackHuffDecode(slice) : slice.toString('latin1');
      };
      const lookupIdx = (idx) => {
        if (idx >= 1 && idx < HPACK_STATIC_TABLE.length) return HPACK_STATIC_TABLE[idx];
        if (dynState && idx >= HPACK_STATIC_TABLE.length) {
          const di = idx - HPACK_STATIC_TABLE.length;
          if (di < dynState.entries.length) return dynState.entries[di];
        }
        return null;
      };
      const evictDyn = () => {
        if (!dynState) return;
        while (dynState.size > dynState.maxSize && dynState.entries.length > 0) {
          const popped = dynState.entries.pop();
          dynState.size -= popped[0].length + popped[1].length + 32;
        }
      };
      const insertDyn = (k, v) => {
        if (!dynState) return;
        const esz = k.length + v.length + 32;
        if (esz > dynState.maxSize) {
          dynState.entries.length = 0;
          dynState.size = 0;
          return;
        }
        dynState.entries.unshift([k, v]);
        dynState.size += esz;
        evictDyn();
      };
      const addPair = (k, v) => {
        if (!k) return;
        raw.push(k, v);
        const storedVal = (k === ':status' && /^\d+$/.test(v)) ? Number(v) : v;
        if (out[k] === undefined) out[k] = storedVal;
        else if (k === 'set-cookie') {
          if (Array.isArray(out[k])) out[k].push(v);
          else out[k] = [out[k], v];
        } else if (k === 'cookie') {
          out[k] = `${out[k]}; ${v}`;
        } else {
          out[k] = `${out[k]}, ${v}`;
        }
      };
      while (pos < buf.length) {
        const b = buf[pos];
        if ((b & 0x80) !== 0) {
          const idx = readInt(7);
          if (idx === 0) throw new Error('Invalid HPACK index 0');
          const entry = lookupIdx(idx);
          if (entry) addPair(entry[0], entry[1]);
        } else if ((b & 0xc0) === 0x40) {
          const idx = readInt(6);
          const entry = idx > 0 ? lookupIdx(idx) : null;
          const name = idx > 0 ? (entry ? entry[0] : `x-h${idx}`) : readStr();
          const val = readStr();
          insertDyn(name, val);
          addPair(name, val);
        } else if ((b & 0xe0) === 0x20) {
          const newMax = readInt(5);
          if (dynState) { dynState.maxSize = newMax; evictDyn(); }
        } else {
          const idx = readInt(4);
          const entry = idx > 0 ? lookupIdx(idx) : null;
          const name = idx > 0 ? (entry ? entry[0] : `x-h${idx}`) : readStr();
          const val = readStr();
          addPair(name, val);
        }
      }
      out[sensitiveHeaders] = [];
      Object.defineProperty(out, kRawH2Headers, { value: raw, enumerable: false, configurable: true });
      return out;
    }
    function decodeHeaderBlock(buf, stripWs = false, dynState = null) {
      if (buf && buf.length === 1 && buf[0] === 0x88) {
        const out = Object.create(null);
        out[':status'] = 200;
        out[sensitiveHeaders] = [];
        Object.defineProperty(out, kRawH2Headers, { value: [':status', '200'], enumerable: false, configurable: true });
        return out;
      }
      if (buf && buf.length > 0 && buf[0] !== 0x7b) {
        const h = decodeHpackHeaderBlock(buf, dynState);
        if (stripWs) {
          for (const hk in h) {
            if (hk.charCodeAt(0) === 58) continue;
            const hv = h[hk];
            if (Array.isArray(hv)) {
              const kept = hv.filter((v) => !H2_WS_EDGE_RE.test(String(v)));
              if (kept.length === 0) delete h[hk];
              else h[hk] = kept;
            } else if (H2_WS_EDGE_RE.test(String(hv))) {
              delete h[hk];
            }
          }
        }
        return h;
      }
      const parsed = JSON.parse(buf.toString('utf8'));
      const sens = Array.isArray(parsed.__h2_sensitive) ? parsed.__h2_sensitive : [];
      const explicitRaw = Array.isArray(parsed.__h2_raw) ? parsed.__h2_raw : null;
      if (parsed.__h2_sensitive !== undefined) delete parsed.__h2_sensitive;
      if (parsed.__h2_raw !== undefined) delete parsed.__h2_raw;
      Object.setPrototypeOf(parsed, null);
      const raw = explicitRaw || [];
      for (const k in parsed) {
        let v = parsed[k];
        if (v === undefined) continue;
        const isPseudo = k.charCodeAt(0) === 58;
        if (!explicitRaw) {
          const lk = k.toLowerCase();
          if (Array.isArray(v)) {
            for (let vi = 0; vi < v.length; vi++) raw.push(lk, String(v[vi]));
          } else {
            raw.push(lk, String(v));
          }
        }
        if (!isPseudo) {
          if (k !== 'set-cookie' && Array.isArray(v)) {
            v = v.map(String).join(k === 'cookie' ? '; ' : ', ');
            parsed[k] = v;
          }
          if (stripWs) {
            if (Array.isArray(v)) {
              const kept = v.filter((item) => !H2_WS_EDGE_RE.test(String(item)));
              if (kept.length === 0) delete parsed[k];
              else parsed[k] = kept;
            } else if (H2_WS_EDGE_RE.test(String(v))) {
              delete parsed[k];
            }
          }
        }
      }
      parsed[sensitiveHeaders] = sens;
      Object.defineProperty(parsed, kRawH2Headers, { value: raw, enumerable: false, configurable: true });
      return parsed;
    }

    function recordH2PerfEntry(name, startTime, extra) {
      const perf = globalThis.performance;
      if (perf && typeof perf._recordEntry === 'function' && (typeof perf._hasObserversFor !== 'function' || perf._hasObserversFor('http2'))) {
        const duration = Math.max(0, perf.now() - startTime);
        const detail = extra && typeof extra === 'object' ? Object.assign({}, extra) : {};
        perf._recordEntry(Object.assign({
          name,
          entryType: 'http2',
          startTime,
          duration,
          detail,
        }, extra));
      }
    }

    const h2StreamDuplexOpts = {
      autoDestroy: false,
      decodeStrings: false,
      read() {},
      write(_c, _e, cb) { cb(); },
    };
    function hasH2PerfObs() {
      const perf = globalThis.performance;
      return Boolean(perf && typeof perf._recordEntry === 'function' && (typeof perf._hasObserversFor !== 'function' || perf._hasObserversFor('http2')));
    }
    class Http2Stream extends Duplex {
      constructor(session, id) {
        super(h2StreamDuplexOpts);
        this.session = session;
        this.id = id;
        this._h2Closed = false;
        this._h2Destroyed = false;
        this.aborted = false;
        this._asyncFrame = undefined;
        this._asyncId = 0;
        this._asyncTriggerId = 0;
        this._dcClosePublished = false;
        this._dcErrorPublished = false;
        this._dcBodySentPublished = false;
        this.rstCode = HTTP2_CONSTANTS.NGHTTP2_NO_ERROR;
        this.sentHeaders = null;
        this.headersSent = false;
        this.endAfterHeaders = false;
        this.remoteWindowSize = session.remoteSettings.initialWindowSize;
        this.localWindowSize = session._effectiveLocalInitialWindowSize !== undefined
          ? session._effectiveLocalInitialWindowSize
          : session.localSettings.initialWindowSize;
        this._pendingWrites = [];
        this._bufferedBytes = 0;
        this._flushScheduled = false;
        this._endRequested = false;
        this._encoding = null;
        this._startTime = hasH2PerfObs() ? globalThis.performance.now() : 0;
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
        const chName = `${this._dcPrefix()}.close`;
        if (hasH2DcSubs(chName)) publishH2Dc(chName, { stream: this });
      }
      _publishDcError(error) {
        if (this._dcErrorPublished || !error) return;
        this._dcErrorPublished = true;
        const chName = `${this._dcPrefix()}.error`;
        if (hasH2DcSubs(chName)) publishH2Dc(chName, { stream: this, error });
      }
      setEncoding(enc) {
        this._encoding = enc;
        const SD = (builtins.string_decoder && builtins.string_decoder.StringDecoder) || globalThis.__home_string_decoder;
        this._decoder = (enc && typeof SD === 'function') ? new SD(enc) : null;
        return this;
      }
      get writableEnded() { return Boolean(this._endRequested); }
      get readableEnded() { return Boolean(this._remoteEnded); }
      get readable() { return this._readableOverride !== undefined ? this._readableOverride : (!this.destroyed && !this._remoteEnded); }
      set readable(v) { this._readableOverride = Boolean(v); }
      get writable() { return this._writableOverride !== undefined ? this._writableOverride : (!this.destroyed && !this._endRequested); }
      set writable(v) { this._writableOverride = Boolean(v); }
      get bufferSize() { return this._bufferedBytes; }
      get pending() { return this.id === undefined; }
      get pushAllowed() { return Boolean(this.session && this.session.remoteSettings && this.session.remoteSettings.enablePush); }
      resume() {
        this._explicitResume = true;
        this._rxFlowing = true;
        if ((this._rxChunks && this._rxChunks.length > 0) || this._rxPendingEnd) {
          queueMicrotask(() => this._drainRxChunks());
        }
        return this;
      }
      pause() {
        this._explicitResume = false;
        this._rxFlowing = false;
        return this;
      }
      on(ev, fn) {
        EventEmitter.prototype.on.call(this, ev, fn);
        if (ev === 'data' && this._rxFlowing !== false) {
          this._rxFlowing = true;
          if ((this._rxChunks && this._rxChunks.length > 0) || this._rxPendingEnd) {
            queueMicrotask(() => this._drainRxChunks());
          }
        } else if (ev === 'ready' && this._readyPending) {
          this._readyPending = false;
          queueMicrotask(() => {
            if (!this.destroyed && !this.closed) this.emit('ready');
          });
        }
        return this;
      }
      prependListener(ev, fn) {
        EventEmitter.prototype.prependListener.call(this, ev, fn);
        if (ev === 'ready' && this._readyPending) {
          this._readyPending = false;
          queueMicrotask(() => {
            if (!this.destroyed && !this.closed) this.emit('ready');
          });
        }
        return this;
      }
      addListener(ev, fn) {
        return this.on(ev, fn);
      }
      removeListener(ev, fn) {
        EventEmitter.prototype.removeListener.call(this, ev, fn);
        if (ev === 'data' && !this._explicitResume && this.listenerCount('data') === 0) {
          this._rxFlowing = null;
        }
        return this;
      }
      off(ev, fn) {
        return this.removeListener(ev, fn);
      }
      _drainRxChunks() {
        if (this._rxFlowing === false) return;
        while (this._rxFlowing !== false && this._rxChunks && this._rxChunks.length > 0) {
          if (!this._explicitResume && this.listenerCount('data') === 0) {
            this._rxFlowing = null;
            return;
          }
          const chunk = this._rxChunks.shift();
          const out = this._decoder ? this._decoder.write(chunk) : (this._encoding ? chunk.toString(this._encoding) : chunk);
          if (out !== '') this.emit('data', out);
        }
        if (this._rxFlowing !== false && (!this._rxChunks || this._rxChunks.length === 0) && this._rxPendingEnd) {
          this._rxPendingEnd = false;
          if (this._decoder) {
            const tail = this._decoder.end();
            if (tail) this.emit('data', tail);
          }
          this._remoteEnded = true;
          this.emit('end');
          this._maybeClose();
        }
      }
      pipe(dest, opts) {
        const endOnFinish = !opts || opts.end !== false;
        this.on('data', (c) => { if (typeof dest.write === 'function') dest.write(c); });
        if (endOnFinish) this.once('end', () => { if (typeof dest.end === 'function') dest.end(); });
        return dest;
      }
      setTimeout(msecs, cb) {
        if (msecs !== undefined && typeof msecs !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "msecs" argument must be of type number.${h2FmtReceived(msecs)}`, TypeError);
        }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        if (typeof cb === 'function') this.once('timeout', cb);
        if (this._timeoutTimer) { clearTimeout(this._timeoutTimer); this._timeoutTimer = null; }
        class TimersList {
          constructor() {
            this._idleNext = null;
            this._idlePrev = null;
          }
          [Symbol.for('nodejs.util.inspect.custom')]() {
            return `TimersList {\n  _idleNext: [Timeout],\n  _idlePrev: [Timeout]\n}`;
          }
        }
        class Timeout {
          constructor(ms) {
            this._idleTimeout = ms;
            this._idlePrev = null;
            this._idleNext = null;
          }
          [Symbol.for('nodejs.util.inspect.custom')]() {
            return `Timeout {\n  _idleTimeout: ${this._idleTimeout},\n  _idlePrev: [TimersList],\n  _idleNext: [TimersList]\n}`;
          }
        }
        const tObj = new Timeout(msecs);
        const tList = new TimersList();
        tObj._idlePrev = tList;
        tObj._idleNext = tList;
        tList._idlePrev = tObj;
        tList._idleNext = tObj;
        this[Symbol.for('::buntimeout::')] = tObj;
        if (msecs > 0 && Number.isFinite(msecs)) {
          this._timeoutTimer = setTimeout(() => { if (!this.closed && !this.destroyed) this.emit('timeout'); }, msecs);
          if (this._timeoutTimer && typeof this._timeoutTimer.unref === 'function') this._timeoutTimer.unref();
        }
        return this;
      }
      priority(opts = {}) {
        if (!Http2Stream._warnedPriority && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          Http2Stream._warnedPriority = true;
          globalThis.process.emitWarning(
            'http2Stream.priority is longer supported after priority signalling was deprecated in RFC 9113',
            'DeprecationWarning',
            'DEP0194'
          );
        }
        if (this.destroyed || this.closed || !this.session || this.session.destroyed) {
          throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        }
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
      sendTrailers(headers = {}) {
        if (this.destroyed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        if (this._trailersSent && !this._closeEmitted) throw nodeErr('ERR_HTTP2_TRAILERS_ALREADY_SENT', 'Trailing headers have already been sent');
        if (this.closed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        if (this._waitForTrailers && !this._trailersReady) throw nodeErr('ERR_HTTP2_TRAILERS_NOT_READY', 'Trailing headers cannot be sent until after the wantTrailers event is emitted');
        let rawPairs = null;
        let normHeaders = headers;
        if (headers && typeof headers === 'object' && !Array.isArray(headers)) {
          rawPairs = [];
          normHeaders = Object.create(null);
          for (const [k, v] of Object.entries(headers)) {
            const lk = String(k).toLowerCase();
            if (lk.startsWith(':')) {
              throw nodeErr('ERR_HTTP2_INVALID_PSEUDOHEADER', `"${k}" is an invalid pseudoheader or is used incorrectly`);
            }
            if (Array.isArray(v)) {
              for (const item of v) rawPairs.push(lk, String(item));
            } else if (v !== undefined) {
              rawPairs.push(lk, String(v));
            }
            if (Object.prototype.hasOwnProperty.call(normHeaders, lk)) {
              const prev = normHeaders[lk];
              normHeaders[lk] = Array.isArray(prev) ? prev.concat(v) : [prev, v];
            } else {
              normHeaders[lk] = v;
            }
          }
        }
        const validated = validateH2Headers(normHeaders, true);
        const hdrBlock = (this.session && this.session._rawSocket && this.session._rawSocket._isNativeWireTls)
          ? encodeHpackHeaderBlock(validated, true)
          : encodeHeaderBlock(validated, rawPairs);
        const maxHdrList = (this.session && this.session.remoteSettings && typeof this.session.remoteSettings.maxHeaderListSize === 'number')
          ? this.session.remoteSettings.maxHeaderListSize
          : 65535;
        if (hdrBlock.length > maxHdrList) {
          this._trailersSent = true;
          this.rstCode = HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR;
          const rstPayload = Buffer.alloc(4);
          rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR, 0);
          this.session._sendFrame(FRAME_RST_STREAM, 0, this.id, rstPayload);
          this.closed = true;
          this.destroyed = true;
          this.session._streams.delete(this.id);
          const streamErr = nodeErr('ERR_HTTP2_STREAM_ERROR', 'Stream closed with error code NGHTTP2_FRAME_SIZE_ERROR');
          queueMicrotask(() => {
            this.emit('frameError', FRAME_HEADERS, HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR, this.id);
            if (this.listenerCount('error') > 0) this.emit('error', streamErr);
            this.emit('close');
            if (this.session && !this.session.destroyed && !this.session.closed) {
              setImmediate(() => {
                if (this.session && !this.session.destroyed && !this.session.closed) {
                  this.session.close();
                }
              });
            }
          });
          return;
        }
        this._trailersSent = true;
        this.sentTrailers = validated;
        this.session._sendFrame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, this.id, hdrBlock);
        this._endRequested = true;
        this._sentEndData = true;
        this._maybeClose();
      }
      pushStream(headers = {}, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = {}; }
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        if (this._isPush) {
          throw nodeErr('ERR_HTTP2_NESTED_PUSH', 'A push stream cannot be pushed from a push stream');
        }
        if (!this.pushAllowed || !this.session || this.session.destroyed) {
          throw nodeErr('ERR_HTTP2_PUSH_DISABLED', 'HTTP/2 client has disabled push streams');
        }
        if (this.closed || this.destroyed || !this.session || this.session.destroyed || this.session.closed) {
          const err = nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
          queueMicrotask(() => cb(err));
          return;
        }
        if (typeof NativeHttp2StreamHandle.prototype.pushPromise === 'function') {
          const ret = NativeHttp2StreamHandle.prototype.pushPromise.call(this);
          if (typeof ret === 'number' && ret < 0) {
            let err;
            if (ret === NGHTTP2_ERR_CONSTANTS.NGHTTP2_ERR_STREAM_ID_NOT_AVAILABLE) {
              err = nodeErr('ERR_HTTP2_OUT_OF_STREAMS', 'No stream ID is available because maximum stream ID has been reached');
            } else if (ret === NGHTTP2_ERR_CONSTANTS.NGHTTP2_ERR_STREAM_CLOSED) {
              err = nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
            } else {
              err = new NghttpError(nghttp2ErrorStringImpl(ret), 'ERR_HTTP2_ERROR');
            }
            queueMicrotask(() => cb(err));
            return;
          }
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
        pushStream._requestHeaders = validated;
        if (String(validated[':method'] || '').toUpperCase() === 'HEAD') {
          pushStream._endRequested = true;
          if (pushStream._writableState) pushStream._writableState.ended = true;
        }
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
      emit(ev, a1, a2, a3) {
        if (this._asyncFrame === undefined) {
          const alen = arguments.length;
          if (alen === 1) return EventEmitter.prototype.emit.call(this, ev);
          if (alen === 2) return EventEmitter.prototype.emit.call(this, ev, a1);
          if (alen === 3) return EventEmitter.prototype.emit.call(this, ev, a1, a2);
          if (alen === 4) return EventEmitter.prototype.emit.call(this, ev, a1, a2, a3);
          return EventEmitter.prototype.emit.apply(this, arguments);
        }
        const ah = globalThis.__home_async_hooks_internal;
        if (ah) {
          const args = new Array(arguments.length);
          for (let i = 0; i < arguments.length; i++) args[i] = arguments[i];
          return ah.runWithScope(this._asyncId || 0, this._asyncTriggerId || 0, this, this._asyncFrame, EventEmitter.prototype.emit, this, args);
        }
        return EventEmitter.prototype.emit.apply(this, arguments);
      }
      get state() {
        if (this.destroyed || !this.session || this.session.destroyed) return {};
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
        if (this._headerCompError) return;
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        if (this.headersSent) throw nodeErr('ERR_HTTP2_HEADERS_SENT', 'Response has already been initiated.');
        if (failWithNghttpHook(this, 'respond')) return;
        const isRawArr = Array.isArray(headers);
        let preservedSent = null;
        let rawPairs = null;
        let merged;
        if (isRawArr) {
          const normIn = normalizeH2InputHeaders(headers);
          preservedSent = normIn._sentHeadersPreserveCase || null;
          rawPairs = normIn[kRawH2Headers] || null;
          delete normIn._sentHeadersPreserveCase;
          merged = Object.assign(Object.create(null), { ':status': 200 }, normIn);
          if (Array.isArray(headers[sensitiveHeaders])) merged[sensitiveHeaders] = headers[sensitiveHeaders];
        } else if (headers && typeof headers === 'object') {
          if (headers[':status'] === undefined) {
            merged = Object.assign(Object.create(null), { ':status': 200 }, headers);
            if (Array.isArray(headers[sensitiveHeaders])) merged[sensitiveHeaders] = headers[sensitiveHeaders];
          } else {
            merged = headers;
          }
        } else {
          merged = { ':status': 200 };
        }
        const strictSingle = !this.session || this.session._strictSingleValueFields !== false;
        const validated = validateH2Headers(merged, true, strictSingle);
        if (opts._sendDate !== false && validated.date === undefined) validated.date = getH2DateStr();
        const statusCode = Number(validated[':status']);
        const reqMethod = this._requestHeaders && this._requestHeaders[':method'];
        const noBody = reqMethod === 'HEAD' || statusCode === 204 || statusCode === 205 || statusCode === 304;
        this.headersSent = true;
        if (preservedSent) {
          if (preservedSent[':status'] === undefined) preservedSent[':status'] = statusCode;
          if (validated.date !== undefined && !Object.keys(preservedSent).some((k) => k.toLowerCase() === 'date')) {
            preservedSent.date = validated.date;
          }
          this.sentHeaders = preservedSent;
        } else {
          this.sentHeaders = validated;
        }
        let wireRaw = rawPairs ? rawPairs.slice() : null;
        if (wireRaw) {
          if (!wireRaw.some((v, idx) => idx % 2 === 0 && v === ':status')) {
            wireRaw = [':status', String(statusCode)].concat(wireRaw);
          }
          if (validated.date !== undefined && !wireRaw.some((v, idx) => idx % 2 === 0 && v === 'date')) {
            wireRaw.push('date', String(validated.date));
          }
        }
        if (opts && opts.waitForTrailers) this._waitForTrailers = true;
        const endStream = (Boolean(opts.endStream) || noBody) && !this._waitForTrailers;
        const flags = FLAG_END_HEADERS | (endStream ? FLAG_END_STREAM : 0);
        if (hasH2DcSubs('http2.server.stream.finish')) {
          publishH2Dc('http2.server.stream.finish', { stream: this, headers: Object.assign(Object.create(null), validated), flags });
        }
        const respPadStrategy = this.session ? this.session._paddingStrategy : 0;
        const respHdrBlock = (this.session && this.session._rawSocket && this.session._rawSocket._isNativeWireTls)
          ? encodeHpackHeaderBlock(validated, true)
          : (respPadStrategy === HTTP2_CONSTANTS.PADDING_STRATEGY_ALIGNED
            ? encodeHpackHeaderBlock(validated)
            : encodeHeaderBlock(validated, wireRaw, true));
        this.session._sendFrame(FRAME_HEADERS, flags, this.id, respHdrBlock, respPadStrategy);
        if (endStream) {
          this._endRequested = true;
          this._sentEndData = true;
          this._maybeClose();
        }
      }
      respondWithFD(fd, headers, options, _ownedFd = false) {
        if (this.closed || this.destroyed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        if (this.headersSent) throw nodeErr('ERR_HTTP2_HEADERS_SENT', 'Response has already been initiated.');
        if (failWithNghttpHook(this, 'respond')) return;
        let fdNum = null;
        if (typeof fd === 'number') {
          if (!Number.isInteger(fd) || fd < 0) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
          fdNum = fd;
        } else if (fd && typeof fd === 'object' && typeof fd.fd === 'number') {
          fdNum = fd.fd;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number or an instance of FileHandle.${h2FmtReceived(fd)}`, TypeError);
        }
        const opts = (options && typeof options === 'object') ? Object.assign({}, options) : {};
        if (options !== undefined && options !== null && typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const fmtOptVal = (v) => (builtins.util && typeof builtins.util.inspect === 'function' ? builtins.util.inspect(v) : String(v));
        if (opts.offset !== undefined && typeof opts.offset !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.offset' is invalid. Received ${fmtOptVal(opts.offset)}`, TypeError);
        }
        if (opts.length !== undefined && typeof opts.length !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.length' is invalid. Received ${fmtOptVal(opts.length)}`, TypeError);
        }
        if (opts.statCheck !== undefined && typeof opts.statCheck !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.statCheck' is invalid. Received ${fmtOptVal(opts.statCheck)}`, TypeError);
        }
        if (opts.onError !== undefined && typeof opts.onError !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.onError' is invalid. Received ${fmtOptVal(opts.onError)}`, TypeError);
        }
        const hdrs = Object.assign({ ':status': 200 }, headers || {});
        const stCode = Number(hdrs[':status']);
        if (stCode === 204 || stCode === 205 || stCode === 304) {
          throw nodeErr('ERR_HTTP2_PAYLOAD_FORBIDDEN', `Responses with ${stCode} status must not have a payload`);
        }
        const fsApi = builtins.fs;
        const closeOwned = () => {
          if (_ownedFd && fdNum >= 0 && fsApi) {
            const toClose = fdNum;
            fdNum = -1;
            if (typeof fsApi.close === 'function') {
              try { fsApi.close(toClose, () => {}); } catch {}
            } else if (typeof fsApi.closeSync === 'function') {
              try { fsApi.closeSync(toClose); } catch {}
            }
          }
        };
        const handleErr = (err) => {
          closeOwned();
          if (typeof opts.onError === 'function') {
            try { opts.onError(err); } catch (e) { this.destroy(e); }
          } else {
            this.destroy(err);
          }
        };
        queueMicrotask(() => {
          if (this.closed || this.destroyed) { closeOwned(); return; }
          let stat;
          try {
            stat = fsApi.fstatSync(fdNum);
          } catch (err) {
            if (!_ownedFd && typeof opts.statCheck !== 'function' && typeof opts.onError !== 'function') {
              if (!this.headersSent) {
                try { this.respond(hdrs); } catch {}
              }
              const stErr = nodeErr('ERR_HTTP2_STREAM_ERROR', 'Stream closed with error code NGHTTP2_INTERNAL_ERROR');
              queueMicrotask(() => {
                if (this.closed || this.destroyed) return;
                this.rstCode = HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR;
                this.closed = true;
                this.destroyed = true;
                if (this.session) {
                  this.session._streams.delete(this.id);
                  const rstBuf = Buffer.alloc(4);
                  rstBuf.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR, 0);
                  this.session._sendFrame(FRAME_RST_STREAM, 0, this.id, rstBuf);
                }
                if (this.listenerCount('error') > 0) this.emit('error', stErr);
                this.emit('close');
              });
              return;
            }
            handleErr(err);
            return;
          }
          if (stat.isDirectory && stat.isDirectory()) {
            const e = nodeErr('ERR_HTTP2_SEND_FILE', 'Directories cannot be sent');
            handleErr(e);
            return;
          }
          const isFile = !stat.isFile || stat.isFile();
          const statOpts = {
            offset: typeof opts.offset === 'number' ? opts.offset : 0,
            length: typeof opts.length === 'number' ? opts.length : -1,
          };
          if (!isFile && (opts.offset !== undefined || opts.length !== undefined)) {
            if (opts._fifoCoord && fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(opts._fifoCoord);
            handleErr(nodeErr('ERR_HTTP2_SEND_FILE_NOSEEK', 'Offset or length can only be specified for regular files'));
            return;
          }
          if (isFile) {
            if (hdrs['content-length'] === undefined && hdrs['Content-Length'] === undefined) {
              const avail = Math.max(0, stat.size - Math.max(0, statOpts.offset));
              hdrs['content-length'] = statOpts.length >= 0 ? Math.min(statOpts.length, avail) : avail;
            }
          }
          if (typeof opts.statCheck === 'function') {
            let ret;
            try { ret = opts.statCheck(stat, hdrs, statOpts); }
            catch (err) {
              if (opts._fifoCoord && fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(opts._fifoCoord);
              handleErr(err);
              return;
            }
            if (ret === false) {
              if (opts._fifoCoord && fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(opts._fifoCoord);
              closeOwned();
              return;
            }
          }
          if (!this.headersSent) {
            try { this.respond(hdrs); }
            catch (err) {
              if (opts._fifoCoord && fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(opts._fifoCoord);
              handleErr(err);
              return;
            }
          }
          if (this._endRequested) {
            if (opts._fifoCoord && fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(opts._fifoCoord);
            closeOwned();
            return;
          }
          if (!isFile && stat.isFIFO && stat.isFIFO() && opts._fifoCoord) {
            const fSt = opts._fifoCoord;
            if (fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderReady(fSt);
            const drainFifo = () => {
              if (this.closed || this.destroyed) {
                if (fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(fSt);
                closeOwned();
                return;
              }
              while (fSt.bytesWritten > fSt.bytesRead && !this.closed && !this.destroyed) {
                const toRead = Math.min(16384, fSt.bytesWritten - fSt.bytesRead);
                const buf = Buffer.alloc(toRead);
                let n = 0;
                try {
                  n = fsApi.readSync(fdNum, buf, 0, toRead, null);
                } catch (err) {
                  if (fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(fSt);
                  handleErr(err);
                  return;
                }
                if (n > 0) {
                  fSt.bytesRead += n;
                  this.write(n === toRead ? buf : buf.subarray(0, n));
                } else {
                  break;
                }
              }
              if (fSt.writerClosed && fSt.bytesRead >= fSt.bytesWritten) {
                if (fsApi._homeFifoCoord) fsApi._homeFifoCoord.notifyReaderClosed(fSt);
                closeOwned();
                if (!this.closed && !this.destroyed) this.end();
                return;
              }
              fSt.onDataWaiters.push(drainFifo);
            };
            queueMicrotask(drainFifo);
            return;
          }
          try {
            const offset = typeof statOpts.offset === 'number' && statOpts.offset > 0 ? statOpts.offset : 0;
            let remaining = (typeof statOpts.length === 'number' && statOpts.length >= 0)
              ? (isFile ? Math.min(statOpts.length, Math.max(0, stat.size - offset)) : statOpts.length)
              : (isFile ? Math.max(0, stat.size - offset) : Infinity);
            let pos = isFile ? offset : null;
            const bufSize = 16384;
            while (remaining > 0 && !this.closed && !this.destroyed) {
              const toRead = Math.min(bufSize, remaining);
              const buf = Buffer.alloc(toRead);
              const n = fsApi.readSync(fdNum, buf, 0, toRead, pos);
              if (!n || n <= 0) break;
              if (pos !== null) pos += n;
              if (remaining !== Infinity) remaining -= n;
              this.write(n === toRead ? buf : buf.subarray(0, n));
            }
            closeOwned();
            if (!this.closed && !this.destroyed) this.end();
          } catch (err) {
            handleErr(err);
          }
        });
      }
      respondWithFile(filePath, headers, options) {
        if (this.closed || this.destroyed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        if (this.headersSent) throw nodeErr('ERR_HTTP2_HEADERS_SENT', 'Response has already been initiated.');
        if (typeof filePath !== 'string' && !Buffer.isBuffer(filePath) && !(filePath instanceof URL)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "path" argument must be of type string or an instance of Buffer or URL.${h2FmtReceived(filePath)}`, TypeError);
        }
        if (options !== undefined && options !== null && typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = (options && typeof options === 'object') ? Object.assign({}, options) : {};
        const fmtFileOptVal = (v) => (builtins.util && typeof builtins.util.inspect === 'function' ? builtins.util.inspect(v) : String(v));
        if (opts.offset !== undefined && typeof opts.offset !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.offset' is invalid. Received ${fmtFileOptVal(opts.offset)}`, TypeError);
        }
        if (opts.length !== undefined && typeof opts.length !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.length' is invalid. Received ${fmtFileOptVal(opts.length)}`, TypeError);
        }
        if (opts.statCheck !== undefined && typeof opts.statCheck !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.statCheck' is invalid. Received ${fmtFileOptVal(opts.statCheck)}`, TypeError);
        }
        if (opts.onError !== undefined && typeof opts.onError !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.onError' is invalid. Received ${fmtFileOptVal(opts.onError)}`, TypeError);
        }
        const hdrs = Object.assign({ ':status': 200 }, headers || {});
        const stCode = Number(hdrs[':status']);
        if (stCode === 204 || stCode === 205 || stCode === 304) {
          throw nodeErr('ERR_HTTP2_PAYLOAD_FORBIDDEN', `Responses with ${stCode} status must not have a payload`);
        }
        const fsApi = builtins.fs;
        queueMicrotask(() => {
          if (this.closed || this.destroyed) return;
          let fd;
          let fifoCoord = null;
          try {
            let openFlags = 'r';
            try {
              const preStat = fsApi.statSync(filePath);
              if (preStat && typeof preStat.isFIFO === 'function' && preStat.isFIFO()) {
                openFlags = 'r+';
                if (fsApi._homeFifoCoord) {
                  fifoCoord = fsApi._homeFifoCoord.get(filePath instanceof URL ? filePath.pathname : String(filePath));
                }
              }
            } catch {}
            fd = fsApi.openSync(filePath, openFlags);
            if (fifoCoord) {
              fifoCoord.readerFd = fd;
              opts._fifoCoord = fifoCoord;
            }
          } catch (err) {
            if (typeof opts.onError === 'function') {
              try { opts.onError(err); } catch (e) { this.destroy(e); }
            } else {
              this.destroy(err);
            }
            return;
          }
          this.respondWithFD(fd, headers, opts, true);
        });
      }
      _flushDcWriteBatch() {
        if (!this._dcWriteBatch || this._dcWriteBatch.length === 0) return;
        const batch = this._dcWriteBatch.splice(0);
        if (batch.length === 1) {
          publishH2Dc('http2.client.stream.bodyChunkSent', {
            stream: this,
            writev: false,
            data: batch[0].raw,
            encoding: batch[0].encoding,
          });
        } else {
          const allBuffers = batch.every((b) => b.isBuf);
          const data = allBuffers
            ? batch.map((b) => b.buf)
            : batch.map((b) => ({ chunk: b.isBuf ? b.buf : b.raw, encoding: b.encoding }));
          publishH2Dc('http2.client.stream.bodyChunkSent', {
            stream: this,
            writev: true,
            data,
            encoding: '',
          });
        }
      }
      write(chunk, encoding, cb) {
        if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
        if (this._endRequested && !this.destroyed) {
          const err = nodeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
          const sched = typeof setImmediate === 'function' ? setImmediate : queueMicrotask;
          if (typeof cb === 'function') sched(() => cb(err));
          else sched(() => this.emit('error', err));
          return false;
        }
        if (this.destroyed || this.closed || this._endRequested) {
          const err = nodeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
          if (typeof cb === 'function') queueMicrotask(() => cb(err));
          else queueMicrotask(() => this.emit('error', err));
          return false;
        }
        const isClient = this.session && this.session.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT;
        if (!isClient && !this.headersSent) {
          if (this._compatResponse && this._compatResponse._writeHeadCalled) {
            this._compatResponse._ensureHeaders(false);
          } else {
            this.respond();
          }
        }
        const isBuf = Buffer.isBuffer(chunk) || ArrayBuffer.isView(chunk);
        const buf = Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), encoding || 'utf8'));
        if (isClient && hasH2DcSubs('http2.client.stream.bodyChunkSent')) {
          const effEnc = isBuf ? 'buffer' : (encoding || 'utf8');
          if (!this._dcWriteBatch) this._dcWriteBatch = [];
          this._dcWriteBatch.push({ raw: chunk, buf, isBuf, encoding: effEnc });
          if (!this._dcFlushScheduled) {
            this._dcFlushScheduled = true;
            queueMicrotask(() => {
              this._dcFlushScheduled = false;
              this._flushDcWriteBatch();
            });
          }
        }
        this._pendingWrites.push({ buf, cb });
        this._bufferedBytes += buf.length;
        if (!this._flushScheduled) {
          this._flushScheduled = true;
          queueMicrotask(() => {
            this._flushScheduled = false;
            if (!this.destroyed && !this.closed) this._flushData();
          });
        }
        const hwm = this.writableHighWaterMark || 16384;
        const ok = this._bufferedBytes < hwm;
        if (!ok) this._needDrain = true;
        return ok;
      }
      end(chunk, encoding, cb) {
        if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
        else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
        const isClient = this.session && this.session.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT;
        if (!isClient && !this.headersSent && !this.closed && !this.destroyed) {
          if (this._compatResponse && this._compatResponse._writeHeadCalled) {
            this._compatResponse._ensureHeaders(false);
          } else {
            this.respond();
          }
        }
        if (chunk !== undefined && chunk !== null) {
          const isBuf = Buffer.isBuffer(chunk) || ArrayBuffer.isView(chunk);
          const effEnc = isBuf ? 'buffer' : (encoding || 'utf8');
          const buf = Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), encoding || 'utf8'));
          if (isClient) {
            if (!this._dcWriteBatch) this._dcWriteBatch = [];
            this._dcWriteBatch.push({ raw: chunk, buf, isBuf, encoding: effEnc });
          }
          this._pendingWrites.push({ buf, cb });
          this._bufferedBytes += buf.length;
          cb = undefined;
        }
        this._endRequested = true;
        if (isClient) {
          if (this._dcWriteBatch && this._dcWriteBatch.length > 0) this._flushDcWriteBatch();
          if (!this._dcBodySentPublished && hasH2DcSubs('http2.client.stream.bodySent')) {
            this._dcBodySentPublished = true;
            publishH2Dc('http2.client.stream.bodySent', { stream: this });
          }
        }
        if (isClient && (chunk === undefined || chunk === null) && this._pendingWrites.length === 0) {
          if (this._headersSentToWire && !this._waitForTrailers) {
            this._flushData();
          } else if (!this._flushScheduled) {
            this._flushScheduled = true;
            queueMicrotask(() => {
              this._flushScheduled = false;
              if (!this.destroyed && !this.closed) this._flushData();
            });
          }
        } else {
          this._flushData();
        }
        if (typeof cb === 'function') queueMicrotask(cb);
        return this;
      }
      _flushData() {
        if (this.session && this.session.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT && !this._headersSentToWire && !this._isPush) {
          return false;
        }
        const maxFrame = this.session.remoteSettings.maxFrameSize || 16384;
        const streamHwm = this.writableHighWaterMark || 16384;
        while (this._pendingWrites.length > 0) {
          const avail = Math.min(this.remoteWindowSize, this.session.remoteWindowSize);
          if (avail <= 0) return false; // Flow-controlled! Wait for WINDOW_UPDATE (#422)
          const limit = Math.min(avail, maxFrame);
          const parts = [];
          const doneCbs = [];
          let takeTotal = 0;
          let wi = 0;
          const pw = this._pendingWrites;
          const pwLen = pw.length;
          while (wi < pwLen && takeTotal < limit) {
            const item = pw[wi];
            if (parts.length > 0 && takeTotal + item.buf.length > streamHwm) break;
            const rem = limit - takeTotal;
            if (item.buf.length <= rem) {
              parts.push(item.buf);
              takeTotal += item.buf.length;
              wi++;
              if (typeof item.cb === 'function') doneCbs.push(item.cb);
            } else {
              parts.push(item.buf.subarray(0, rem));
              item.buf = item.buf.subarray(rem);
              takeTotal += rem;
            }
          }
          if (wi > 0) {
            if (wi >= pwLen) this._pendingWrites = [];
            else this._pendingWrites = pw.slice(wi);
          }
          const slice = parts.length === 1 ? parts[0] : Buffer.concat(parts, takeTotal);
          this._bufferedBytes = Math.max(0, this._bufferedBytes - takeTotal);
          const isFinal = this._endRequested && this._pendingWrites.length === 0 && !this._waitForTrailers;
          this.remoteWindowSize -= takeTotal;
          this.session.remoteWindowSize -= takeTotal;
          this._bytesWritten += takeTotal;
          const streamPadStrategy = this._paddingStrategy !== undefined ? this._paddingStrategy : (this.session ? this.session._paddingStrategy : 0);
          this.session._sendFrame(FRAME_DATA, isFinal ? FLAG_END_STREAM : 0, this.id, slice, streamPadStrategy);
          if (doneCbs.length > 0) {
            queueMicrotask(() => { for (let ci = 0; ci < doneCbs.length; ci++) doneCbs[ci](); });
          }
          if (isFinal) {
            this._sentEndData = true;
            if (!this._finishEmitted) {
              this._finishEmitted = true;
              queueMicrotask(() => { if (!this.destroyed) this.emit('finish'); });
            }
            this._maybeClose();
          }
        }
        if (this._pendingWrites.length === 0 && this._needDrain) {
          this._needDrain = false;
          setImmediate(() => setImmediate(() => { if (!this.destroyed) this.emit('drain'); }));
        }
        if (this._endRequested && !this._sentEndData && this._pendingWrites.length === 0) {
          if (this._waitForTrailers && !this._trailersSent) {
            if (!this._trailersReady) {
              this._trailersReady = true;
              queueMicrotask(() => {
                if (!this.closed && !this.destroyed && !this._trailersSent) {
                  this.emit('wantTrailers');
                  if (!this._trailersSent && !this.closed && !this.destroyed) {
                    this._sentEndData = true;
                    this.session._sendFrame(FRAME_DATA, FLAG_END_STREAM, this.id, Buffer.alloc(0));
                    if (!this._finishEmitted) {
                      this._finishEmitted = true;
                      this.emit('finish');
                    }
                    this._maybeClose();
                  }
                }
              });
            }
            return true;
          }
          this._sentEndData = true;
          this.session._sendFrame(FRAME_DATA, FLAG_END_STREAM, this.id, Buffer.alloc(0));
          if (!this._finishEmitted) {
            this._finishEmitted = true;
            queueMicrotask(() => { if (!this.destroyed) this.emit('finish'); });
          }
          this._maybeClose();
        }
        if (this._pendingWrites.length === 0 && this._closeAfterFlush && !this.closed) {
          this._closeAfterFlush = false;
          this.close(HTTP2_CONSTANTS.NGHTTP2_NO_ERROR);
          return true;
        }
        return true;
      }
      _onRemoteData(payload, endStream) {
        const flowing = (this._rxFlowing === true && (this._explicitResume || this.listenerCount('data') > 0))
          || (this._rxFlowing !== false && this.listenerCount('data') > 0);
        if (payload.length > 0) {
          if (!this._firstByteTime) this._firstByteTime = globalThis.performance ? globalThis.performance.now() : 0;
          this._bytesRead += payload.length;
          this.localWindowSize -= payload.length;
          this.session.localWindowSize -= payload.length;
          if (this.localWindowSize < 0) {
            const fcErr = new NghttpError('Protocol error', 'ERR_HTTP2_ERROR');
            this.session.goaway(HTTP2_CONSTANTS.NGHTTP2_FLOW_CONTROL_ERROR);
            const openStreams = Array.from(this.session._streams.values());
            this.session._streams.clear();
            for (const s of openStreams) {
              if (!s.closed && !s.destroyed) {
                s.closed = true;
                s.destroyed = true;
                if (s.listenerCount('error') > 0) s.emit('error', fcErr);
                s.emit('close');
              }
            }
            if (!this.session.destroyed) this.session.destroy(fcErr);
            return;
          }
          // Coalesce WINDOW_UPDATE frames like nghttp2 (only replenish once >= half window consumed)
          this._unackedRecvBytes = (this._unackedRecvBytes || 0) + payload.length;
          this.session._unackedRecvBytes = (this.session._unackedRecvBytes || 0) + payload.length;
          const streamInitWin = (this.session.localSettings && this.session.localSettings.initialWindowSize) || 65535;
          const streamThresh = Math.min(16384, Math.max(1, streamInitWin >> 1));
          const canReplenishStream = flowing || !this._readableState || this._readableState.highWaterMark > 0;
          if (!endStream && canReplenishStream && this._unackedRecvBytes >= streamThresh) {
            if (streamInitWin < 16384) {
              if (!this._pendingWinUpdate) {
                this._pendingWinUpdate = true;
                setImmediate(() => {
                  this._pendingWinUpdate = false;
                  if (this.closed || this.destroyed || this.session.destroyed) return;
                  const inc = this._unackedRecvBytes || 0;
                  if (inc <= 0) return;
                  this._unackedRecvBytes = 0;
                  this.session._sendWindowUpdate(this.id, inc);
                  this.localWindowSize += inc;
                });
              }
            } else {
              const inc = this._unackedRecvBytes;
              this._unackedRecvBytes = 0;
              this.session._sendWindowUpdate(this.id, inc);
              this.localWindowSize += inc;
            }
          }
          const sessInitWin = this.session._effectiveLocalWindowSize || streamInitWin;
          const sessThresh = Math.min(16384, Math.max(1, sessInitWin >> 1));
          if (this.session._unackedRecvBytes >= sessThresh) {
            const inc = this.session._unackedRecvBytes;
            this.session._unackedRecvBytes = 0;
            this.session._sendWindowUpdate(0, inc);
            this.session.localWindowSize += inc;
          }
          if (!flowing) {
            if (!this._rxChunks) this._rxChunks = [];
            this._rxChunks.push(payload);
          } else {
            if (this._rxChunks && this._rxChunks.length > 0) this._drainRxChunks();
            if (!this._explicitResume && this.listenerCount('data') === 0) {
              this._rxFlowing = null;
              if (!this._rxChunks) this._rxChunks = [];
              this._rxChunks.push(payload);
            } else {
              const out = this._decoder ? this._decoder.write(payload) : (this._encoding ? payload.toString(this._encoding) : payload);
              if (out !== '') this.emit('data', out);
              if (!this._explicitResume && this.listenerCount('data') === 0) this._rxFlowing = null;
            }
          }
        }
        if (endStream) {
          if (!flowing && ((this._rxChunks && this._rxChunks.length > 0) || this._rxFlowing === false)) {
            this._rxPendingEnd = true;
            return;
          }
          if (this._decoder) {
            const tail = this._decoder.end();
            if (tail) this.emit('data', tail);
          }
          this._remoteEnded = true;
          this.emit('end');
          this._maybeClose();
        }
      }
      _maybeClose() {
        if (this.closed) return;
        if (this._endRequested && this._remoteEnded && this._pendingWrites.length === 0 && (!this._waitForTrailers || this._trailersSent)) {
          this.closed = true;
          this._readyPending = false;
          this.session._streams.delete(this.id);
          if (this._headersSentToWire) this.session._onClientStreamClosed(this);
          if (hasH2PerfObs()) {
            recordH2PerfEntry('Http2Stream', this._startTime, {
              id: this.id,
              bytesRead: this._bytesRead,
              bytesWritten: this._bytesWritten,
              timeToFirstByte: this._firstByteTime ? (this._firstByteTime - this._startTime) : 0,
              timeToFirstHeader: this._firstHeaderTime ? (this._firstHeaderTime - this._startTime) : 0,
            });
          }
          this._publishDcClose();
          if (this.session && this.session._hasNativeDebug && typeof this.session._debugNative === 'function') {
            const role = this.session.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER ? 'server' : 'client';
            const pid = (globalThis.process && globalThis.process.pid) || 0;
            this.session._debugNative(`HttpStream ${this.id} (${pid}) [Http2Session ${role} (${pid})] closed with code ${this.rstCode || 0}`);
            this.session._debugNative(`HttpStream ${this.id} (${pid}) [Http2Session ${role} (${pid})] tearing down stream`);
          }
          queueMicrotask(() => { this._closeEmitted = true; this.emit('close'); });
          if (this.session && this.session._closing && this.session._streams.size === 0) {
            this.session._finishClosing();
          }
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
        if (!Number.isInteger(code)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "code" is out of range. It must be an integer. Received ${code}`, RangeError);
        }
        if (code < 0 || code > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "code" is out of range. It must be >= 0 && <= 4294967295. Received ${code}`, RangeError);
        }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        if (this.closed) return;
        if (code === HTTP2_CONSTANTS.NGHTTP2_NO_ERROR && this._pendingWrites.length > 0 && !this.destroyed) {
          this._flushData();
          if (this._pendingWrites.length > 0) {
            if (typeof cb === 'function') this.once('close', cb);
            this._closeAfterFlush = true;
            return;
          }
        }
        if (typeof cb === 'function') this.once('close', cb);
        if (!this._headersSentToWire && typeof this._sendHeadersNow === 'function' && !this.destroyed && this.session && !this.session.destroyed && !this.session.closed) {
          this._sendHeadersNow();
        }
        this.rstCode = code >>> 0;
        const payload = Buffer.alloc(4);
        payload.writeUInt32BE(this.rstCode, 0);
        this.session._sendFrame(FRAME_RST_STREAM, 0, this.id, payload);
        this.closed = true;
        this._readyPending = false;
        this.session._streams.delete(this.id);
        if (this._headersSentToWire) this.session._onClientStreamClosed(this);
        const rstErr = (this.rstCode !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR && !this._suppressLocalRstError)
          ? nodeErr('ERR_HTTP2_STREAM_ERROR', `Stream closed with error code ${nghttp2ErrorName(this.rstCode)}`)
          : null;
        const schedClose = (this.session && !this.session.destroyed && typeof setImmediate === 'function')
          ? setImmediate
          : queueMicrotask;
        schedClose(() => {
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
        if (!this.closed && this._pendingWrites && this._pendingWrites.length > 0 && this.session && !this.session.destroyed) {
          try { this._flushData(); } catch {}
        }
        this.destroyed = true;
        const wasClosed = this.closed;
        this.closed = true;
        if (!wasClosed) {
          if (err && this.rstCode === HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) {
            this.rstCode = HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR;
          }
          if (this.session && !this.session.destroyed && this.id !== undefined && this.session._streams.has(this.id)) {
            const payload = Buffer.alloc(4);
            payload.writeUInt32BE(this.rstCode >>> 0, 0);
            this.session._sendFrame(FRAME_RST_STREAM, 0, this.id, payload);
          }
        }
        this._readyPending = false;
        if (this.session) {
          this.session._streams.delete(this.id);
          if (this._headersSentToWire) this.session._onClientStreamClosed(this);
        }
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
      [Symbol.for('nodejs.util.inspect.custom')](depth, opts, inspect) {
        const name = (this.constructor && this.constructor.name) || 'Http2Stream';
        if (depth < 0) return `[${name}]`;
        const obj = {
          id: this.id,
          closed: this.closed,
          destroyed: this.destroyed,
          state: this.state,
          readableState: this._readableState,
          writableState: this._writableState,
        };
        const inspectFn = typeof inspect === 'function' ? inspect : (builtins.util && builtins.util.inspect);
        const body = typeof inspectFn === 'function'
          ? inspectFn(obj, Object.assign({}, opts, { depth: depth === null ? null : Math.max(0, depth - 1) }))
          : '{}';
        return `${name} ${body}`;
      }
    }

    class ClientHttp2Stream extends Http2Stream {}
    class ServerHttp2Stream extends Http2Stream {
      additionalHeaders(headers = {}) {
        if (this.closed || this.destroyed) throw nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
        if (this.headersSent) throw nodeErr('ERR_HTTP2_HEADERS_AFTER_RESPOND', 'Cannot specify additional headers after response initiated');
        if (failWithNghttpHook(this, 'info')) return;
        if (headers && typeof headers === 'object') {
          for (const k of Object.keys(headers)) {
            if (k.startsWith(':') && k !== ':status') {
              throw nodeErr('ERR_HTTP2_INVALID_PSEUDOHEADER', `"${k}" is an invalid pseudoheader or is used incorrectly`, TypeError);
            }
          }
          if (headers[':status'] !== undefined) {
            const st = Number(headers[':status']);
            if (st === 101) {
              throw nodeErr('ERR_HTTP2_STATUS_101', 'HTTP status code 101 (Switching Protocols) is forbidden in HTTP/2');
            }
            if (!Number.isInteger(st) || st < 100 || st >= 200) {
              throw nodeErr('ERR_HTTP2_INVALID_INFO_STATUS', `Invalid informational status code: ${headers[':status']}`, RangeError);
            }
          }
        }
        const validated = validateH2Headers(headers, true);
        if (!this.sentInfoHeaders) this.sentInfoHeaders = [];
        this.sentInfoHeaders.push(validated);
        const hdrBlock = encodeHeaderBlock(validated);
        if (hdrBlock.length > Math.max(65536, (this.remoteSettings && this.remoteSettings.maxHeaderListSize) || 65536)) {
          this._headerCompError = true;
          const sessErr = nodeErr('ERR_HTTP2_SESSION_ERROR', 'Session closed with error code 9');
          const sess = this.session;
          sess.goaway(HTTP2_CONSTANTS.NGHTTP2_COMPRESSION_ERROR, this.id, Buffer.from('__H2_HEADER_COMP_ERR__'));
          queueMicrotask(() => {
            this.closed = true;
            this.destroyed = true;
            sess._streams.delete(this.id);
            if (!sess.destroyed) sess.destroy(sessErr);
          });
          return;
        }
        this.session._sendFrame(FRAME_HEADERS, FLAG_END_HEADERS, this.id, hdrBlock);
      }
    }

    class Http2Session extends EventEmitter {
      constructor(type, socket, opts = {}) {
        super();
        this.type = type;
        this._rawSocket = socket;
        this._socketProxy = null;
        this.closed = false;
        this.destroyed = false;
        this.connecting = false;
        this.alpnProtocol = socket.alpnProtocol || (socket.encrypted ? 'h2' : 'h2c');
        this.localSettings = Object.assign(getDefaultSettings(), opts.settings || {});
        if (opts.settings && opts.settings.maxHeaderSize !== undefined && opts.settings.maxHeaderListSize === undefined) {
          this.localSettings.maxHeaderListSize = opts.settings.maxHeaderSize;
        } else if (opts.settings && opts.settings.maxHeaderListSize !== undefined && opts.settings.maxHeaderSize === undefined) {
          this.localSettings.maxHeaderSize = opts.settings.maxHeaderListSize;
        }
        this._maxHeaderListPairs = opts.maxHeaderListPairs !== undefined
          ? Math.max(type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER ? 4 : 1, Number(opts.maxHeaderListPairs) || 0)
          : 128;
        this._explicitSettings = opts.settings && typeof opts.settings === 'object' ? opts.settings : null;
        this._maxSettings = typeof opts.maxSettings === 'number' && opts.maxSettings >= 0 ? opts.maxSettings : 32;
        this._maxOutstandingSettings = typeof opts.maxOutstandingSettings === 'number' && opts.maxOutstandingSettings >= 0 ? opts.maxOutstandingSettings : 10;
        this._maxSessionInvalidFrames = typeof opts.maxSessionInvalidFrames === 'number' && opts.maxSessionInvalidFrames >= 0 ? opts.maxSessionInvalidFrames : 1000;
        this._maxReservedRemoteStreams = typeof opts.maxReservedRemoteStreams === 'number' && opts.maxReservedRemoteStreams >= 0 ? opts.maxReservedRemoteStreams : 200;
        this._invalidFrames = 0;
        this._processingFrames = false;
        this._pendingSettingsAckCount = 1;
        this.pendingSettingsAck = true;
        this._remoteCustomSettings = Array.isArray(opts.remoteCustomSettings) ? new Set(opts.remoteCustomSettings.map(Number)) : null;
        this._strictSingleValueFields = opts.strictSingleValueFields !== false;
        this._strictFieldWhitespaceValidation = opts.strictFieldWhitespaceValidation !== false;
        this._maxSendHeaderBlockLength = typeof opts.maxSendHeaderBlockLength === 'number' && opts.maxSendHeaderBlockLength >= 0 ? opts.maxSendHeaderBlockLength : Infinity;
        this._maxOutstandingPings = typeof opts.maxOutstandingPings === 'number' && opts.maxOutstandingPings >= 0 ? opts.maxOutstandingPings : 10;
        this._paddingStrategy = typeof opts.paddingStrategy === 'number' ? opts.paddingStrategy : 0;
        this._remoteSettingsReceived = false;
        this._pendingRemoteSettingsQueue = null;
        this._partialData = null;
        this.remoteSettings = getDefaultSettings();
        if (this._remoteCustomSettings) this.remoteSettings.customSettings = {};
        if (opts.settings && opts.settings.customSettings && typeof opts.settings.customSettings === 'object') {
          this.localSettings.customSettings = Object.assign({}, opts.settings.customSettings);
        }
        this.localWindowSize = this.localSettings.initialWindowSize;
        this._effectiveLocalWindowSize = this.localSettings.initialWindowSize;
        this._effectiveLocalInitialWindowSize = this.localSettings.initialWindowSize;
        this._pendingLocalWinQueue = [this.localSettings.initialWindowSize];
        this.remoteWindowSize = this.remoteSettings.initialWindowSize;
        this._streams = new Map();
        this._nextStreamId = type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT ? 1 : 2;
        this._rxBuf = Buffer.alloc(0);
        this._prefaceReceived = type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT;
        this._pingQueue = [];
        this._originSet = new Set();
        this._startTime = globalThis.performance ? globalThis.performance.now() : 0;
        this._framesReceived = 0;
        this._framesSent = 0;
        this._bytesWritten = 0;
        this._bytesRead = 0;
        this._windowUpdatesReceived = 0;
        this._windowUpdatesSent = 0;
        activeH2Sessions.add(this);

        const pid = (globalThis.process && globalThis.process.pid) || 0;
        const h2DebugEnv = globalThis.process && globalThis.process.env ? globalThis.process.env.NODE_DEBUG : '';
        const h2NativeDebugEnv = globalThis.process && globalThis.process.env ? globalThis.process.env.NODE_DEBUG_NATIVE : '';
        if (!Http2Session._warnedDebug && typeof h2DebugEnv === 'string' && h2DebugEnv.split(/[,\s]+/).some((t) => t.toLowerCase() === 'http2')) {
          Http2Session._warnedDebug = true;
          if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            globalThis.process.emitWarning(
              "Setting the NODE_DEBUG environment variable to 'http2' can expose sensitive data (such as passwords, tokens and authentication headers) in the resulting log.",
              'SecurityWarning'
            );
          }
        }
        this._hasNativeDebug = typeof h2NativeDebugEnv === 'string' && h2NativeDebugEnv.split(/[,\s]+/).some((t) => t.toLowerCase() === 'http2');
        this._debugNative = (line) => {
          if (this._hasNativeDebug && globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
            globalThis.process.stderr.write(line + '\n');
          }
        };
        const initSettingsPayload = this._explicitSettings
          ? getPackedSettings(this._explicitSettings)
          : Buffer.alloc(0);
        if (type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT) {
          this._rawWrite(HTTP2_PREFACE);
          this._sendFrame(FRAME_SETTINGS, 0, 0, initSettingsPayload);
          if (!socket.encrypted) {
            const onClientSockConnect = () => {
              if (!this._connectedEmitted && !this.destroyed) {
                this._connectedEmitted = true;
                this.emit('connect', this, this.socket);
              }
            };
            if (socket.readyState === 'open') {
              queueMicrotask(onClientSockConnect);
            } else {
              socket.once('connect', onClientSockConnect);
            }
          }
        } else {
          this._sendFrame(FRAME_SETTINGS, 0, 0, initSettingsPayload);
        }

        socket.on('data', (chunk) => this._onSocketData(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));
        socket.on('error', (err) => {
          if (!this.destroyed) {
            // Who said goodbye may hang up as it likes. That is still the peer's doing, so requests end and are not canceled.
            if (err && (err.code === 'ECONNRESET' || err.code === 'EPIPE') && this._goawayReceived) {
              this._finalizeSession();
              return;
            }
            if (err && err.code === 'EPIPE' && this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT) {
              this._finalizeSession();
              return;
            }
            if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER) {
              this.destroy(err, HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR);
            } else {
              this.emit('error', err);
            }
          }
        });
        socket.on('close', () => this._finalizeSession());
      }
      get socket() {
        if (this.closed || this.destroyed) return undefined;
        if (!this._socketProxy && this._rawSocket) {
          const sess = this;
          const raw = this._rawSocket;
          const blockedSocketProps = new Set([
            'destroy', 'emit', 'end', 'pause', 'read', 'resume',
            'write', 'setEncoding', 'setKeepAlive', 'setNoDelay',
          ]);
          const sessionForwardedProps = new Set(['setTimeout', 'ref', 'unref']);
          const propOverrides = Object.create(null);
          const checkBound = () => {
            if (sess.closed || sess.destroyed) {
              throw nodeErr('ERR_HTTP2_SOCKET_UNBOUND', 'The socket has been disconnected from the HTTP/2 session');
            }
          };
          this._socketProxy = new Proxy(raw, {
            get(t, prop) {
              checkBound();
              if (blockedSocketProps.has(prop)) {
                throw nodeErr('ERR_HTTP2_NO_SOCKET_MANIPULATION', 'HTTP/2 sockets should not be directly manipulated (e.g. read and written)');
              }
              if (prop === 'writable' || prop === 'readable') {
                if (prop in propOverrides) return propOverrides[prop];
                return Reflect.get(t, prop, t);
              }
              if (sessionForwardedProps.has(prop)) {
                const sv = sess[prop];
                return typeof sv === 'function' ? sv.bind(sess) : sv;
              }
              if (prop === '_handle') {
                const h = Reflect.get(t, '_handle', t);
                return Object.assign(Object.create(h || Object.prototype), {
                  hasRef() { return sess._refd !== false; },
                });
              }
              const v = Reflect.get(t, prop, t);
              return typeof v === 'function' ? v.bind(t) : v;
            },
            set(t, prop, val) {
              checkBound();
              if (blockedSocketProps.has(prop)) {
                throw nodeErr('ERR_HTTP2_NO_SOCKET_MANIPULATION', 'HTTP/2 sockets should not be directly manipulated (e.g. read and written)');
              }
              if (prop === 'writable' || prop === 'readable') {
                propOverrides[prop] = Boolean(val);
                return true;
              }
              if (sessionForwardedProps.has(prop)) {
                sess[prop] = val;
                return true;
              }
              if (prop === 'on' || prop === 'once') {
                if (val === t[prop] || (typeof val === 'function' && val.name === `bound ${prop}`)) return true;
              }
              t[prop] = val;
              return true;
            },
            getPrototypeOf(t) {
              checkBound();
              return Reflect.getPrototypeOf(t);
            },
          });
        }
        return this._socketProxy;
      }
      set socket(v) {
        this._rawSocket = v;
        this._socketProxy = null;
      }
      _rawWrite(buf) {
        if (!this._rawSocket || this._rawSocket.destroyed) return;
        this._bytesWritten += buf.length;
        this._rawSocket.write(buf);
      }
      _onClientStreamClosed(stream) {
        if (stream._headersSentToWire) {
          stream._headersSentToWire = false;
          this._activeOutStreams = Math.max(0, (this._activeOutStreams || 0) - 1);
        }
        if (Array.isArray(this._pendingOutRequests) && this._pendingOutRequests.length > 0 && !this.destroyed && !this.closed) {
          const maxConc = (this.remoteSettings && typeof this.remoteSettings.maxConcurrentStreams === 'number')
            ? this.remoteSettings.maxConcurrentStreams
            : 0xffffffff;
          while (this._pendingOutRequests.length > 0 && ((this._activeOutStreams || 0) + (this._scheduledOutStreams || 0)) < maxConc) {
            const nextSend = this._pendingOutRequests.shift();
            nextSend();
          }
        }
      }
      [Symbol.for('nodejs.rejection')](err, event, ...args) {
        if (event === 'stream' && args[0]) {
          const stream = args[0];
          if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER && !stream.headersSent && !stream.closed && !stream.destroyed) {
            stream.respond({ ':status': 500 });
            stream.end();
          } else if (typeof stream.destroy === 'function') {
            stream.destroy(err);
          }
          return;
        }
        this.emit('error', err);
      }
      _failSession(errCode, errName) {
        if (this.destroyed) return;
        try { this.goaway(errCode); } catch {}
        const err = nodeErr('ERR_HTTP2_SESSION_ERROR', `Session closed with error code ${errName}`);
        this.destroy(err, errCode);
      }
      _sendFrame(type, flags, streamId, payload, paddingStrategy) {
        if (this.destroyed) return;
        this._framesSent++;
        const padStrat = paddingStrategy !== undefined ? paddingStrategy : this._paddingStrategy;
        const body = payload ? (Buffer.isBuffer(payload) ? payload : Buffer.from(payload)) : Buffer.alloc(0);
        if (padStrat === HTTP2_CONSTANTS.PADDING_STRATEGY_ALIGNED && (type === FRAME_HEADERS || (type === FRAME_DATA && body.length > 0))) {
          if ((9 + body.length) % 8 !== 0) {
            const padLen = (8 - ((9 + 1 + body.length) % 8)) % 8;
            const totalPayloadLen = 1 + body.length + padLen;
            const header = Buffer.alloc(9);
            header[0] = (totalPayloadLen >> 16) & 0xff;
            header[1] = (totalPayloadLen >> 8) & 0xff;
            header[2] = totalPayloadLen & 0xff;
            header[3] = type & 0xff;
            header[4] = (flags | 0x08) & 0xff;
            header.writeUInt32BE(streamId & 0x7fffffff, 5);
            if (type === FRAME_DATA) {
              this._rawWrite(header);
              this._rawWrite(Buffer.from([padLen]));
              this._rawWrite(body);
              if (padLen > 0) this._rawWrite(Buffer.alloc(padLen));
            } else {
              this._rawWrite(padLen > 0
                ? Buffer.concat([header, Buffer.from([padLen]), body, Buffer.alloc(padLen)])
                : Buffer.concat([header, Buffer.from([0]), body]));
            }
            return;
          }
        } else if (padStrat === HTTP2_CONSTANTS.PADDING_STRATEGY_MAX && type === FRAME_DATA && body.length > 0) {
          const maxFrame = (this.remoteSettings && this.remoteSettings.maxFrameSize) || 16384;
          const padLen = Math.min(255, Math.max(0, maxFrame - body.length - 1));
          if (padLen > 0) {
            const totalPayloadLen = 1 + body.length + padLen;
            const header = Buffer.alloc(9);
            header[0] = (totalPayloadLen >> 16) & 0xff;
            header[1] = (totalPayloadLen >> 8) & 0xff;
            header[2] = totalPayloadLen & 0xff;
            header[3] = type & 0xff;
            header[4] = (flags | 0x08) & 0xff;
            header.writeUInt32BE(streamId & 0x7fffffff, 5);
            this._rawWrite(Buffer.concat([header, Buffer.from([padLen]), body, Buffer.alloc(padLen)]));
            return;
          }
        }
        const maxOutFrame = (this.remoteSettings && this.remoteSettings.maxFrameSize) || 16384;
        if ((type === FRAME_HEADERS || type === FRAME_PUSH_PROMISE) && body.length > maxOutFrame) {
          const firstFlags = flags & ~FLAG_END_HEADERS;
          this._rawWrite(encodeH2Frame(type, firstFlags, streamId, body.subarray(0, maxOutFrame)));
          let off = maxOutFrame;
          while (off < body.length) {
            const end = Math.min(off + maxOutFrame, body.length);
            const cFlags = end >= body.length ? FLAG_END_HEADERS : 0;
            this._rawWrite(encodeH2Frame(FRAME_CONTINUATION, cFlags, streamId, body.subarray(off, end)));
            off = end;
          }
          return;
        }
        this._rawWrite(encodeH2Frame(type, flags, streamId, body));
      }
      _sendWindowUpdate(streamId, increment) {
        if (increment <= 0) return;
        this._windowUpdatesSent++;
        const p = Buffer.alloc(4);
        p.writeUInt32BE(increment & 0x7fffffff, 0);
        this._sendFrame(FRAME_WINDOW_UPDATE, 0, streamId, p);
      }
      _drainPartialData() {
        while (!this.destroyed && this._partialData) {
          const pd = this._partialData;
          if (pd.needPadByte) {
            if (this._rxBuf.length < 1) return false;
            const padLen = this._rxBuf[0];
            this._rxBuf = this._rxBuf.subarray(1);
            pd.totalRemaining -= 1;
            if (padLen > pd.totalRemaining) {
              this._partialData = null;
              this._failSession(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR, 'NGHTTP2_PROTOCOL_ERROR');
              return false;
            }
            pd.dataRemaining = pd.totalRemaining - padLen;
            pd.padRemaining = padLen;
            pd.needPadByte = false;
          }
          if (pd.dataRemaining > 0) {
            if (this._rxBuf.length === 0) return false;
            const take = Math.min(pd.dataRemaining, this._rxBuf.length);
            const dataSlice = this._rxBuf.subarray(0, take);
            this._rxBuf = this._rxBuf.subarray(take);
            pd.dataRemaining -= take;
            pd.totalRemaining -= take;
            const endNow = pd.isEnd && pd.dataRemaining === 0 && pd.padRemaining === 0;
            if (endNow) pd.endDelivered = true;
            const stream = this._streams.get(pd.streamId);
            if (stream) stream._onRemoteData(dataSlice, endNow);
            if (this.destroyed) return false;
          }
          if (pd.dataRemaining === 0 && pd.padRemaining > 0) {
            if (this._rxBuf.length === 0) return false;
            const skip = Math.min(pd.padRemaining, this._rxBuf.length);
            this._rxBuf = this._rxBuf.subarray(skip);
            pd.padRemaining -= skip;
            pd.totalRemaining -= skip;
          }
          if (pd.dataRemaining === 0 && pd.padRemaining === 0) {
            this._partialData = null;
            this._framesReceived++;
            if (pd.isEnd && !pd.endDelivered) {
              const stream = this._streams.get(pd.streamId);
              if (stream) stream._onRemoteData(EMPTY_H2_BUF, true);
            }
          }
        }
        return !this.destroyed;
      }
      // Answers go out together once all of it is read, as nghttp2 does. When the peer hangs up right after it said why, an
      // answer sent in between would fail and end the session before its reason was read.
      _onSocketData(chunk) {
        const raw = this._rawSocket;
        const corked = raw && typeof raw.cork === 'function' && typeof raw.uncork === 'function';
        if (corked) raw.cork();
        try { this._readFrames(chunk); }
        finally { if (corked) raw.uncork(); }
      }
      _readFrames(chunk) {
        if (this.destroyed) return;
        this._bytesRead += chunk.length;
        this._rxBuf = this._rxBuf.length > 0 ? Buffer.concat([this._rxBuf, chunk]) : chunk;
        if (!this._prefaceReceived) {
          if (this._rxBuf.length < HTTP2_PREFACE.length) return;
          const head = this._rxBuf.subarray(0, HTTP2_PREFACE.length);
          if (!head.equals(HTTP2_PREFACE)) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            this.destroy(new NghttpError('Received bad client magic byte string', 'ERR_HTTP2_ERROR'));
            return;
          }
          this._rxBuf = this._rxBuf.subarray(HTTP2_PREFACE.length);
          this._prefaceReceived = true;
        }
        if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT && this._framesReceived === 0 &&
            this._rxBuf.length >= 5 && this._rxBuf.subarray(0, 5).toString('latin1') === 'HTTP/') {
          const protoErr = new NghttpError('Protocol error', 'ERR_HTTP2_ERROR');
          for (const s of Array.from(this._streams.values())) {
            if (!s.destroyed) s.destroy(protoErr);
          }
          if (!this.destroyed) this.destroy(protoErr);
          return;
        }
        this._processingFrames = true;
        try {
          if (this._partialData && !this._drainPartialData()) return;
          while (!this.destroyed && this._rxBuf.length >= 9) {
            const len = (this._rxBuf[0] << 16) | (this._rxBuf[1] << 8) | (this._rxBuf[2]);
            const maxRxFrame = (this.localSettings && this.localSettings.maxFrameSize) || 16384;
            const type = this._rxBuf[3];
            const flags = this._rxBuf[4];
            const streamId = (((this._rxBuf[5] & 0x7f) << 24) | (this._rxBuf[6] << 16) | (this._rxBuf[7] << 8) | this._rxBuf[8]) >>> 0;
            if (this._rxBuf.length < 9 + len) {
              if (type === FRAME_DATA && len <= maxRxFrame && this._rxBuf.length > 9) {
                const isPadded = Boolean(flags & 0x08);
                if (isPadded && len === 0) {
                  this._rxBuf = this._rxBuf.subarray(9);
                  this._failSession(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR, 'NGHTTP2_FRAME_SIZE_ERROR');
                  return;
                }
                this._rxBuf = this._rxBuf.subarray(9);
                this._partialData = {
                  streamId,
                  flags,
                  isEnd: Boolean(flags & FLAG_END_STREAM),
                  totalRemaining: len,
                  dataRemaining: isPadded ? 0 : len,
                  padRemaining: 0,
                  needPadByte: isPadded,
                  endDelivered: false,
                };
                if (!this._drainPartialData()) return;
                continue;
              }
              if (len > maxRxFrame && this._rxBuf.length === 9 && !this._oversizedFrameTimer) {
                this._oversizedFrameTimer = setTimeout(() => {
                  this._oversizedFrameTimer = null;
                  if (this.destroyed || this._rxBuf.length !== 9) return;
                  const curLen = (this._rxBuf[0] << 16) | (this._rxBuf[1] << 8) | this._rxBuf[2];
                  if (curLen > maxRxFrame) {
                    this._rxBuf = Buffer.alloc(0);
                    try { this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR); } catch {}
                    this.destroy(new NghttpError('Protocol error', 'ERR_HTTP2_ERROR'));
                  }
                }, 10);
                if (this._oversizedFrameTimer && typeof this._oversizedFrameTimer.unref === 'function') this._oversizedFrameTimer.unref();
              }
              break;
            }
            if (this._oversizedFrameTimer) { clearTimeout(this._oversizedFrameTimer); this._oversizedFrameTimer = null; }
            const payload = len > 0 ? this._rxBuf.subarray(9, 9 + len) : EMPTY_H2_BUF;
            this._rxBuf = (9 + len === this._rxBuf.length) ? EMPTY_H2_BUF : this._rxBuf.subarray(9 + len);
            this._framesReceived++;
            if (len > maxRxFrame) {
              try { this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR); } catch {}
              this.destroy(new NghttpError('Frame size error', 'ERR_HTTP2_ERROR'));
              return;
            }
            this._dispatchFrame(type, flags, streamId, payload);
          }
        } finally {
          this._processingFrames = false;
        }
      }
      _dispatchFrame(type, flags, streamId, payload) {
        if (this._pendingCont) {
          if (type !== FRAME_CONTINUATION || streamId !== this._pendingCont.streamId) {
            this._pendingCont = null;
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          const cont = this._pendingCont;
          cont.totalLen += payload.length;
          if (cont.totalLen > 4 * 1024 * 1024) {
            this._pendingCont = null;
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_ENHANCE_YOUR_CALM);
            return;
          }
          if (payload.length > 0) cont.chunks.push(Buffer.from(payload));
          if (flags & FLAG_END_HEADERS) {
            this._pendingCont = null;
            const fullBlock = cont.chunks.length === 1 ? cont.chunks[0] : Buffer.concat(cont.chunks, cont.totalLen);
            this._dispatchFrame(cont.type, cont.flags | FLAG_END_HEADERS, cont.streamId, fullBlock);
          }
          return;
        }
        if (type === FRAME_SETTINGS) {
          if (streamId !== 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          if (flags & FLAG_ACK) {
            if (payload.length !== 0) {
              this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
              return;
            }
            if (Array.isArray(this._pendingLocalWinQueue) && this._pendingLocalWinQueue.length > 0) {
              const ackedWin = this._pendingLocalWinQueue.shift();
              if (typeof ackedWin === 'number') {
                const prevWin = this._effectiveLocalInitialWindowSize !== undefined
                  ? this._effectiveLocalInitialWindowSize
                  : 65535;
                this._effectiveLocalInitialWindowSize = ackedWin;
                const delta = ackedWin - prevWin;
                if (delta !== 0) {
                  for (const s of this._streams.values()) s.localWindowSize += delta;
                }
              }
            }
            if (this._pendingSettingsAckCount <= 0) return;
            this._pendingSettingsAckCount--;
            this.pendingSettingsAck = this._pendingSettingsAckCount > 0;
            this.emit('localSettings', this.localSettings);
            return;
          }
          if (payload.length % 6 !== 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
            return;
          }
          if (payload.length / 6 > this._maxSettings) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_ENHANCE_YOUR_CALM);
            this.destroy(nodeErr('ERR_HTTP2_ERROR', 'Too many settings'));
            return;
          }
          const prevInitWin = this.remoteSettings.initialWindowSize;
          for (let i = 0; i < payload.length; i += 6) {
            const id = payload.readUInt16BE(i);
            const val = payload.readUInt32BE(i + 2);
            if (id === 1) this.remoteSettings.headerTableSize = val;
            else if (id === 2) {
              if (val !== 0 && val !== 1) {
                this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
                return;
              }
              this.remoteSettings.enablePush = val !== 0;
            }
            else if (id === 3) this.remoteSettings.maxConcurrentStreams = val;
            else if (id === 4) {
              if (val > 0x7fffffff) {
                this.goaway(HTTP2_CONSTANTS.NGHTTP2_FLOW_CONTROL_ERROR);
                return;
              }
              const delta = val - prevInitWin;
              this.remoteSettings.initialWindowSize = val;
              for (const s of this._streams.values()) {
                s.remoteWindowSize += delta;
                s._flushData();
              }
            }
            else if (id === 5) {
              if (val < 16384 || val > 16777215) {
                this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
                return;
              }
              this.remoteSettings.maxFrameSize = val;
            }
            else if (id === 6) { this.remoteSettings.maxHeaderListSize = val; this.remoteSettings.maxHeaderSize = val; }
            else if (id === 8) {
              if ((val !== 0 && val !== 1) || (this.remoteSettings.enableConnectProtocol === true && val === 0)) {
                this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
                this.destroy(nodeErr('ERR_HTTP2_ERROR', 'Protocol error'));
                return;
              }
              this.remoteSettings.enableConnectProtocol = val === 1;
            } else if (this._remoteCustomSettings && this._remoteCustomSettings.has(id)) {
              if (!this.remoteSettings.customSettings) this.remoteSettings.customSettings = {};
              this.remoteSettings.customSettings[id] = val;
            }
          }
          this._sendFrame(FRAME_SETTINGS, FLAG_ACK, 0, Buffer.alloc(0));
          this._remoteSettingsReceived = true;
          if (Array.isArray(this._pendingRemoteSettingsQueue) && this._pendingRemoteSettingsQueue.length > 0) {
            const queued = this._pendingRemoteSettingsQueue.splice(0);
            this._pendingRemoteSettingsQueue = null;
            for (let qi = 0; qi < queued.length; qi++) {
              if (!this.destroyed) queued[qi]();
            }
          }
          this.emit('remoteSettings', this.remoteSettings);
          if (!this._connectedEmitted) {
            this._connectedEmitted = true;
            this.emit('connect', this, this.socket);
          }
          return;
        }
        if (type === FRAME_PING) {
          if (streamId !== 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          if (payload.length !== 8) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
            return;
          }
          if (flags & FLAG_ACK) {
            const pending = this._pingQueue.shift();
            if (!pending) {
              this.destroy(nodeErr('ERR_HTTP2_ERROR', 'Protocol error'), HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
              return;
            }
            const dur = Math.max(0, (globalThis.performance ? globalThis.performance.now() : Date.now()) - pending.start);
            const retBuf = Buffer.from(new Uint8Array(payload).buffer);
            if (pending.ah && pending.asyncId > 0) {
              try {
                pending.ah.runWithScope(pending.asyncId, pending.triggerId, pending.resource, pending.frame, pending.cb, this, [null, dur, retBuf]);
              } finally {
                pending.ah.emitDestroy(pending.asyncId);
              }
            } else {
              pending.cb(null, dur, retBuf);
            }
          } else {
            this._sendFrame(FRAME_PING, FLAG_ACK, 0, payload);
            this.emit('ping', payload);
          }
          return;
        }
        if (type === FRAME_WINDOW_UPDATE) {
          if (payload.length !== 4) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
            this.destroy(nodeErr('ERR_HTTP2_ERROR', 'Frame size error'), HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
            return;
          }
          const inc = payload.readUInt32BE(0) & 0x7fffffff;
          if (inc === 0) {
            if (streamId === 0) {
              this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
              this.destroy(nodeErr('ERR_HTTP2_ERROR', 'Protocol error'), HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            } else {
              const rstPayload = Buffer.alloc(4);
              rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR, 0);
              this._sendFrame(FRAME_RST_STREAM, 0, streamId, rstPayload);
            }
            return;
          }
          this._windowUpdatesReceived++;
          if (streamId === 0) {
            if (this.remoteWindowSize + inc > 0x7fffffff) {
              this.destroy(nodeErr('ERR_HTTP2_ERROR', 'Flow control error'), HTTP2_CONSTANTS.NGHTTP2_FLOW_CONTROL_ERROR);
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
        if (type === FRAME_PRIORITY) {
          if (streamId === 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          if (payload.length !== 5) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
            return;
          }
          return;
        }
        if (type === FRAME_CONTINUATION) {
          this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
          return;
        }
        if (type === FRAME_HEADERS) {
          if (streamId === 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          let hdrPayload = payload;
          let padLen = 0;
          if (flags & 0x08) {
            if (hdrPayload.length < 1) {
              this._failSession(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR, 'NGHTTP2_FRAME_SIZE_ERROR');
              return;
            }
            padLen = hdrPayload[0];
            hdrPayload = hdrPayload.subarray(1);
          }
          if (flags & 0x20) {
            if (hdrPayload.length < 5) {
              this._failSession(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR, 'NGHTTP2_FRAME_SIZE_ERROR');
              return;
            }
            hdrPayload = hdrPayload.subarray(5);
          }
          if (padLen > 0) {
            if (padLen > hdrPayload.length) {
              this._failSession(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR, 'NGHTTP2_PROTOCOL_ERROR');
              return;
            }
            hdrPayload = hdrPayload.subarray(0, hdrPayload.length - padLen);
          }
          if (!(flags & FLAG_END_HEADERS)) {
            this._pendingCont = {
              type: FRAME_HEADERS,
              streamId,
              flags: flags & ~(0x08 | 0x20),
              chunks: hdrPayload.length > 0 ? [Buffer.from(hdrPayload)] : [],
              totalLen: hdrPayload.length,
            };
            return;
          }
          let headers;
          try { headers = decodeHeaderBlock(hdrPayload, this._strictFieldWhitespaceValidation !== false, this._hpackDynState || (this._hpackDynState = { entries: [], size: 0, maxSize: (this.localSettings && this.localSettings.headerTableSize) || 4096 })); } catch {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_COMPRESSION_ERROR);
            return;
          }
          const endStream = Boolean(flags & FLAG_END_STREAM);
          const rawHeaders = Array.isArray(headers[kRawH2Headers]) ? headers[kRawH2Headers] : buildRawH2Pairs(headers);
          if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER) {
            const existing = this._streams.get(streamId);
            if (existing) {
              if (existing._remoteEnded || existing.closed || existing.destroyed) {
                const closedErr = new NghttpError('Stream was already closed or invalid', 'ERR_HTTP2_ERROR');
                this.goaway(HTTP2_CONSTANTS.NGHTTP2_STREAM_CLOSED);
                const openStreams = Array.from(this._streams.values());
                this._streams.clear();
                for (const s of openStreams) {
                  if (!s.closed && !s.destroyed) {
                    s.closed = true;
                    s.destroyed = true;
                    if (s.listenerCount('error') > 0) s.emit('error', closedErr);
                    s.emit('close');
                  }
                }
                if (!this.destroyed) this.destroy(closedErr);
                return;
              }
              existing.emit('trailers', headers, flags, rawHeaders);
              if (endStream) {
                existing._remoteEnded = true;
                queueMicrotask(() => { existing.emit('end'); existing._maybeClose(); });
              }
              return;
            }
            if (streamId > 0 && streamId <= (this._lastProcStreamId || 0)) {
              const closedErr = new NghttpError('Stream was already closed or invalid', 'ERR_HTTP2_ERROR');
              this.goaway(HTTP2_CONSTANTS.NGHTTP2_STREAM_CLOSED);
              const openStreams = Array.from(this._streams.values());
              this._streams.clear();
              for (const s of openStreams) {
                if (!s.closed && !s.destroyed) {
                  s.closed = true;
                  s.destroyed = true;
                  if (s.listenerCount('error') > 0) s.emit('error', closedErr);
                  s.emit('close');
                }
              }
              if (!this.destroyed) this.destroy(closedErr);
              return;
            }
            if (headers[':status'] !== undefined) {
              this._invalidFrames++;
              const rstPayload = Buffer.alloc(4);
              rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR, 0);
              this._sendFrame(FRAME_RST_STREAM, 0, streamId, rstPayload);
              if (this._invalidFrames >= this._maxSessionInvalidFrames) {
                const tooManyErr = nodeErr('ERR_HTTP2_TOO_MANY_INVALID_FRAMES', 'Too many invalid HTTP/2 frames');
                this.destroy(tooManyErr, HTTP2_CONSTANTS.NGHTTP2_ENHANCE_YOUR_CALM);
              }
              return;
            }
            const maxPairs = this._maxHeaderListPairs || 128;
            const pairCount = rawHeaders.length >>> 1;
            const maxHdrSize = this.localSettings && typeof this.localSettings.maxHeaderListSize === 'number'
              ? this.localSettings.maxHeaderListSize
              : 65535;
            let hdrByteSize = 0;
            for (let hi = 0; hi < rawHeaders.length; hi += 2) {
              hdrByteSize += String(rawHeaders[hi]).length + String(rawHeaders[hi + 1]).length + 32;
            }
            if (pairCount > maxPairs || hdrByteSize > maxHdrSize) {
              const rstPayload = Buffer.alloc(4);
              rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_ENHANCE_YOUR_CALM, 0);
              this._sendFrame(FRAME_RST_STREAM, 0, streamId, rstPayload);
              return;
            }
            const maxConc = this.localSettings && typeof this.localSettings.maxConcurrentStreams === 'number'
              ? this.localSettings.maxConcurrentStreams
              : 0xffffffff;
            if (this._streams.size >= maxConc) {
              const rstPayload = Buffer.alloc(4);
              rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_REFUSED_STREAM, 0);
              this._sendFrame(FRAME_RST_STREAM, 0, streamId, rstPayload);
              return;
            }
            const stream = new ServerHttp2Stream(this, streamId);
            stream.endAfterHeaders = endStream;
            stream._requestHeaders = headers;
            if (hasH2PerfObs()) stream._firstHeaderTime = globalThis.performance.now();
            this._streams.set(streamId, stream);
            if (streamId > (this._lastProcStreamId || 0)) this._lastProcStreamId = streamId;
            if (hasH2DcSubs('http2.server.stream.created')) publishH2Dc('http2.server.stream.created', { stream, headers });
            if (hasH2DcSubs('http2.server.stream.start')) publishH2Dc('http2.server.stream.start', { stream, headers });
            this.emit('stream', stream, headers, flags, rawHeaders);
            if (endStream) {
              stream._remoteEnded = true;
              queueMicrotask(() => { stream.emit('end'); stream._maybeClose(); });
            }
          } else {
            const stream = this._streams.get(streamId);
            if (stream) {
              stream._readyPending = false;
              if (hasH2PerfObs()) stream._firstHeaderTime = globalThis.performance.now();
              if (stream._responseReceived) {
                stream.emit('trailers', headers, flags, rawHeaders);
                if (endStream) {
                  stream._remoteEnded = true;
                  stream.emit('end');
                  stream._maybeClose();
                }
                return;
              }
              const stCode = Number(headers[':status']);
              if (stCode >= 100 && stCode < 200) {
                if (stCode === 100) stream.emit('continue');
                stream.emit('headers', headers, flags, rawHeaders);
                return;
              }
              if (stCode === 421 && this._originSet && stream.sentHeaders) {
                const reqScheme = stream.sentHeaders[':scheme'] || this._scheme || 'https';
                const reqAuth = stream.sentHeaders[':authority'] || stream.sentHeaders.host || this._authority;
                if (reqScheme && reqAuth) this._originSet.delete(`${reqScheme}://${reqAuth}`);
              }
              stream._responseReceived = true;
              stream.endAfterHeaders = endStream;
              if (Number(headers[':status']) === 421 && this._originSet && stream.sentHeaders) {
                const reqAuth = stream.sentHeaders[':authority'] || stream.sentHeaders.host;
                const reqScheme = stream.sentHeaders[':scheme'] || this._scheme || 'https';
                if (reqAuth) this._originSet.delete(`${reqScheme}://${reqAuth}`);
              }
              if (hasH2DcSubs('http2.client.stream.finish')) publishH2Dc('http2.client.stream.finish', { stream, headers, flags });
              stream.emit(stream._isPush ? 'push' : 'response', headers, flags, rawHeaders);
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
          let reservedCount = 0;
          for (const s of this._streams.values()) {
            if (s._isPush && !s.closed && !s.destroyed) reservedCount++;
          }
          if (reservedCount >= this._maxReservedRemoteStreams) {
            const rstPayload = Buffer.alloc(4);
            rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_CANCEL, 0);
            this._sendFrame(FRAME_RST_STREAM, 0, promisedId, rstPayload);
            return;
          }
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
          if (streamId === 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          const isEnd = Boolean(flags & FLAG_END_STREAM);
          let dataPayload = payload;
          if (flags & 0x08) {
            if (dataPayload.length < 1) {
              this._failSession(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR, 'NGHTTP2_FRAME_SIZE_ERROR');
              return;
            }
            const padLen = dataPayload[0];
            if (padLen > dataPayload.length - 1) {
              this._failSession(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR, 'NGHTTP2_PROTOCOL_ERROR');
              return;
            }
            dataPayload = dataPayload.subarray(1, dataPayload.length - padLen);
          }
          if (dataPayload.length === 0 && !isEnd) {
            this._invalidFrames++;
            if (this._invalidFrames > this._maxSessionInvalidFrames) {
              const tooManyErr = nodeErr('ERR_HTTP2_TOO_MANY_INVALID_FRAMES', 'Too many invalid HTTP/2 frames');
              for (const s of Array.from(this._streams.values())) {
                if (!s.closed && !s.destroyed) {
                  s.closed = true;
                  s.destroyed = true;
                  this._streams.delete(s.id);
                  if (s.listenerCount('error') > 0) s.emit('error', tooManyErr);
                  s.emit('close');
                }
              }
              if (!this.destroyed) this.destroy(tooManyErr);
              return;
            }
          } else if (dataPayload.length > 0) {
            this._invalidFrames = 0;
          }
          const stream = this._streams.get(streamId);
          if (stream) {
            if (stream._isPush && !stream._responseReceived) {
              const rstPayload = Buffer.alloc(4);
              rstPayload.writeUInt32BE(HTTP2_CONSTANTS.NGHTTP2_STREAM_CLOSED, 0);
              this._sendFrame(FRAME_RST_STREAM, 0, streamId, rstPayload);
              stream.rstCode = HTTP2_CONSTANTS.NGHTTP2_STREAM_CLOSED;
              stream.closed = true;
              stream.destroyed = true;
              this._streams.delete(streamId);
              stream.emit('close');
              return;
            }
            if (this._hasNativeDebug) {
              const role = this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER ? 'server' : 'client';
              const pid = (globalThis.process && globalThis.process.pid) || 0;
              this._debugNative(`Http2Session ${role} (${pid}) handling data frame for stream ${streamId}`);
              if (!stream._debugReadStarted) {
                stream._debugReadStarted = true;
                this._debugNative(`HttpStream ${streamId} (${pid}) [Http2Session ${role} (${pid})] reading starting`);
              }
            }
            stream._onRemoteData(dataPayload, isEnd);
          }
          return;
        }
        if (type === FRAME_RST_STREAM) {
          if (streamId === 0) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          if (payload.length !== 4) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR);
            return;
          }
          const code = payload.readUInt32BE(0);
          const stream = this._streams.get(streamId);
          if (!stream && this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER && streamId > (this._lastProcStreamId || 0)) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            return;
          }
          if (stream) {
            stream.rstCode = code;
            stream.closed = true;
            stream.destroyed = true;
            this._streams.delete(streamId);
            if (code === HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) {
              if (!stream._remoteEnded) {
                stream.aborted = true;
                stream.emit('aborted');
                stream._remoteEnded = true;
                stream.emit('end');
              }
            } else {
              stream.aborted = true;
              stream.emit('aborted');
              if (code !== HTTP2_CONSTANTS.NGHTTP2_CANCEL && stream.listenerCount('error') > 0) {
                stream.emit('error', nodeErr('ERR_HTTP2_STREAM_ERROR', `Stream closed with error code ${nghttp2ErrorName(code)}`));
              }
            }
            stream.emit('close');
          }
          return;
        }
        if (type === FRAME_GOAWAY) {
          const lastStreamId = payload.length >= 4 ? (payload.readUInt32BE(0) & 0x7fffffff) : 0;
          // It names the last one of our streams that the peer has seen: a client's are odd, a server's are even.
          if (lastStreamId !== 0 && (lastStreamId % 2 === 1) !== (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT)) {
            this.goaway(HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR);
            this.destroy(new NghttpError('Protocol error', 'ERR_HTTP2_ERROR'));
            return;
          }
          this._goawayReceived = true;
          const errorCode = payload.length >= 8 ? payload.readUInt32BE(4) : 0;
          const opaqueData = payload.length > 8 ? payload.subarray(8) : Buffer.alloc(0);
          this.emit('goaway', errorCode, lastStreamId, opaqueData);
          if (errorCode !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) {
            const isHeaderCompErr = errorCode === HTTP2_CONSTANTS.NGHTTP2_COMPRESSION_ERROR && opaqueData.toString('ascii') === '__H2_HEADER_COMP_ERR__';
            const sessErr = isHeaderCompErr
              ? nodeErr('ERR_HTTP2_ERROR', 'Compression error')
              : nodeErr('ERR_HTTP2_SESSION_ERROR', `Session closed with error code ${errorCode}`);
            const openStreams = Array.from(this._streams.values());
            this._streams.clear();
            for (const s of openStreams) {
              if (!s.closed && !s.destroyed) {
                s.rstCode = errorCode;
                s.closed = true;
                s.destroyed = true;
                if (s.listenerCount('error') > 0) s.emit('error', sessErr);
                s.emit('close');
              }
            }
            if (!this.destroyed) {
              this.destroy(sessErr);
            } else if (!this._sessErrEmitted && this.listenerCount('error') > 0) {
              this._sessErrEmitted = true;
              this.emit('error', sessErr);
            }
          }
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
        if (type === 0x0c) {
          if (!this.encrypted) return;
          const origins = [];
          let off = 0;
          while (off + 2 <= payload.length) {
            const len = payload.readUInt16BE(off);
            off += 2;
            if (off + len > payload.length) break;
            const o = payload.subarray(off, off + len).toString('ascii');
            off += len;
            if (o) {
              origins.push(o);
              this._originSet.add(o);
            }
          }
          this.emit('origin', origins);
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
        if ((o.weight !== undefined || o.parent !== undefined || o.exclusive !== undefined) && !Http2Session._warnedPriorityOpt && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          Http2Session._warnedPriorityOpt = true;
          globalThis.process.emitWarning(
            'Priority signaling has been deprecated as of RFC 9113.',
            'DeprecationWarning',
            'DEP0194'
          );
        }
        if (o.waitForTrailers !== undefined && typeof o.waitForTrailers !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.waitForTrailers" property must be of type boolean.', TypeError);
        }
        void o.paddingStrategy;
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
        const isRawArr = Array.isArray(headers);
        let inputHeaders;
        let preservedSent = null;
        let inputRawPairs = null;
        if (isRawArr) {
          inputHeaders = normalizeH2InputHeaders(headers);
          preservedSent = inputHeaders._sentHeadersPreserveCase || null;
          inputRawPairs = inputHeaders[kRawH2Headers] || null;
          delete inputHeaders._sentHeadersPreserveCase;
        } else if (headers && typeof headers === 'object') {
          inputHeaders = headers;
        } else {
          inputHeaders = Object.create(null);
        }
        const isConnectMethod = inputHeaders[':method'] !== undefined && String(inputHeaders[':method']).toUpperCase() === 'CONNECT';
        const isExtendedConnect = isConnectMethod && inputHeaders[':protocol'] !== undefined;
        if (isConnectMethod && !isExtendedConnect) {
          if (inputHeaders[':authority'] === undefined) {
            throw nodeErr('ERR_HTTP2_CONNECT_AUTHORITY', ':authority header is required for CONNECT requests');
          }
          if (inputHeaders[':scheme'] !== undefined) {
            throw nodeErr('ERR_HTTP2_CONNECT_SCHEME', 'The :scheme header is forbidden for CONNECT requests');
          }
          if (inputHeaders[':path'] !== undefined) {
            throw nodeErr('ERR_HTTP2_CONNECT_PATH', 'The :path header is forbidden for CONNECT requests');
          }
        }
        const mergedRaw = Object.create(null);
        const inKeys = Object.keys(inputHeaders);
        for (let ik = 0; ik < inKeys.length; ik++) {
          const k = inKeys[ik];
          if (k === '' || inputHeaders[k] === undefined) continue;
          mergedRaw[k] = inputHeaders[k];
        }
        if (mergedRaw[':method'] === undefined) mergedRaw[':method'] = 'GET';
        if (!isConnectMethod || isExtendedConnect) {
          if (mergedRaw[':authority'] === undefined && this._authority && inputHeaders.host === undefined) {
            mergedRaw[':authority'] = this._authority;
          }
          if (mergedRaw[':scheme'] === undefined && this._scheme) mergedRaw[':scheme'] = this._scheme;
          if (mergedRaw[':path'] === undefined) mergedRaw[':path'] = '/';
        }
        if (Array.isArray(inputHeaders[sensitiveHeaders])) {
          mergedRaw[sensitiveHeaders] = inputHeaders[sensitiveHeaders];
        }
        const validated = validateH2Headers(mergedRaw, false, this._strictSingleValueFields !== false);
        const rawPath = validated[':path'];
        if (typeof rawPath === 'string' && H2_BAD_PATH_RE.test(rawPath)) {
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
        if (this._nextStreamId > 0x7fffffff || this._nextStreamId < 0) {
          const outStream = new ClientHttp2Stream(this, undefined);
          outStream.closed = true;
          outStream.destroyed = true;
          const outErr = nodeErr('ERR_HTTP2_OUT_OF_STREAMS', 'No stream ID is available because maximum stream ID has been reached');
          queueMicrotask(() => {
            if (outStream.listenerCount('error') > 0) outStream.emit('error', outErr);
            outStream.emit('close');
          });
          return outStream;
        }
        if (typeof NativeHttp2SessionHandle.prototype.request === 'function') {
          const errStream = new ClientHttp2Stream(this, undefined);
          const sess = this;
          queueMicrotask(() => {
            const ret = NativeHttp2SessionHandle.prototype.request.call(sess);
            if (typeof ret === 'number' && ret < 0) {
              errStream.closed = true;
              errStream.destroyed = true;
              if (ret === NGHTTP2_ERR_CONSTANTS.NGHTTP2_ERR_STREAM_ID_NOT_AVAILABLE) {
                errStream.emit('error', nodeErr('ERR_HTTP2_OUT_OF_STREAMS', 'No stream ID is available because maximum stream ID has been reached'));
                errStream.emit('close');
              } else if (ret === NGHTTP2_ERR_CONSTANTS.NGHTTP2_ERR_INVALID_ARGUMENT) {
                errStream.emit('error', nodeErr('ERR_HTTP2_STREAM_SELF_DEPENDENCY', 'A stream cannot depend on itself'));
                errStream.emit('close');
              } else {
                const sessErr = new NghttpError(nghttp2ErrorStringImpl(ret), 'ERR_HTTP2_ERROR');
                const cancelErr = nodeErr('ERR_HTTP2_STREAM_CANCEL', 'The pending stream has been canceled');
                cancelErr.cause = sessErr;
                sess.emit('error', sessErr);
                errStream.emit('error', cancelErr);
                errStream.emit('close');
              }
            }
          });
          return errStream;
        }
        const id = this._nextStreamId;
        this._nextStreamId += 2;
        const stream = new ClientHttp2Stream(this, id);
        const ah = globalThis.__home_async_hooks_internal;
        if (ah) {
          const frame = ah.captureFrame();
          if (frame !== undefined || (typeof ah.enabledHooksExist === 'function' && ah.enabledHooksExist())) {
            stream._asyncFrame = frame;
            stream._asyncId = ah.allocId();
            stream._asyncTriggerId = ah.executionAsyncId();
          }
        }
        let wireRaw = inputRawPairs ? inputRawPairs.slice() : null;
        if (preservedSent) {
          const prefixRaw = [];
          for (const dk of [':method', ':authority', ':scheme', ':path']) {
            if (mergedRaw[dk] !== undefined && preservedSent[dk] === undefined && !(dk === ':authority' && inputHeaders.host !== undefined)) {
              preservedSent[dk] = mergedRaw[dk];
              if (wireRaw) prefixRaw.push(dk, mergedRaw[dk]);
            }
          }
          if (wireRaw && prefixRaw.length > 0) wireRaw = prefixRaw.concat(wireRaw);
          if (Array.isArray(validated[sensitiveHeaders])) {
            preservedSent[sensitiveHeaders] = validated[sensitiveHeaders].slice();
          }
          stream.sentHeaders = preservedSent;
        } else {
          stream.sentHeaders = validated;
        }
        if (o.waitForTrailers) stream._waitForTrailers = true;
        if (o.signal && o.signal.aborted) {
          const sig = o.signal;
          const abortErr = new Error('The operation was aborted');
          abortErr.name = 'AbortError';
          abortErr.code = 'ABORT_ERR';
          if (sig.reason !== undefined) abortErr.cause = sig.reason;
          stream.rstCode = HTTP2_CONSTANTS.NGHTTP2_CANCEL;
          stream.destroy(abortErr);
          return stream;
        }
        this._streams.set(id, stream);
        if (hasH2DcSubs('http2.client.stream.created') || hasH2DcSubs('http2.client.stream.start')) {
          const dcHeaders = preservedSent || mergedRaw;
          publishH2Dc('http2.client.stream.created', { stream, headers: dcHeaders });
          publishH2Dc('http2.client.stream.start', { stream, headers: dcHeaders });
        }
        const endStream = (o.endStream !== undefined ? Boolean(o.endStream) : (validated[':method'] === 'GET' || validated[':method'] === 'HEAD')) && !stream._waitForTrailers;
        if (endStream && validated['content-length'] !== undefined && Number(validated['content-length']) > 0) {
          this._streams.delete(id);
          stream.rstCode = HTTP2_CONSTANTS.NGHTTP2_PROTOCOL_ERROR;
          stream.closed = true;
          stream.destroyed = true;
          const err = nodeErr('ERR_HTTP2_STREAM_ERROR', 'Stream closed with error code NGHTTP2_PROTOCOL_ERROR');
          queueMicrotask(() => {
            stream.emit('error', err);
            stream.emit('close');
          });
          return stream;
        }
        const flags = FLAG_END_HEADERS | (endStream ? FLAG_END_STREAM : 0);
        const reqPadStrategy = typeof o.paddingStrategy === 'number' ? o.paddingStrategy : this._paddingStrategy;
        stream._paddingStrategy = reqPadStrategy;
        const useWireHpack = Boolean(this._rawSocket && this._rawSocket._isNativeWireTls);
        const hdrBlock = useWireHpack
          ? encodeHpackHeaderBlock(validated, true)
          : (reqPadStrategy === HTTP2_CONSTANTS.PADDING_STRATEGY_ALIGNED
            ? encodeHpackHeaderBlock(validated)
            : encodeHeaderBlock(validated, wireRaw, true));
        if (hdrBlock.length > this._maxSendHeaderBlockLength) {
          this._streams.delete(id);
          stream.rstCode = HTTP2_CONSTANTS.NGHTTP2_REFUSED_STREAM;
          stream.closed = true;
          stream.destroyed = true;
          const err = nodeErr('ERR_HTTP2_STREAM_ERROR', 'Stream closed with error code NGHTTP2_REFUSED_STREAM');
          queueMicrotask(() => {
            stream.emit('frameError', FRAME_HEADERS, HTTP2_CONSTANTS.NGHTTP2_FRAME_SIZE_ERROR, id);
            if (stream.listenerCount('error') > 0) stream.emit('error', err);
            stream.emit('close');
          });
          return stream;
        }
        if (hdrBlock.length > Math.max(65536, (this.remoteSettings && this.remoteSettings.maxHeaderListSize) || 65536)) {
          this._streams.delete(id);
          stream.rstCode = HTTP2_CONSTANTS.NGHTTP2_COMPRESSION_ERROR;
          stream.closed = true;
          stream.destroyed = true;
          const err = nodeErr('ERR_HTTP2_SESSION_ERROR', 'Session closed with error code 9');
          queueMicrotask(() => {
            if (!this.destroyed) this.destroy(err);
            if (stream.listenerCount('error') > 0) stream.emit('error', err);
            stream.emit('close');
          });
          return stream;
        }
        const sendHeadersNow = (deferDataFlush = false) => {
          if (stream._slotReserved) {
            stream._slotReserved = false;
            this._scheduledOutStreams = Math.max(0, (this._scheduledOutStreams || 0) - 1);
          }
          if (this.destroyed || stream.destroyed || stream.closed) return;
          if (this.closed || this._closing) {
            this._streams.delete(id);
            stream.closed = true;
            stream.destroyed = true;
            stream.session = undefined;
            const goawayErr = nodeErr('ERR_HTTP2_GOAWAY_SESSION', 'New streams cannot be created after receiving a GOAWAY');
            queueMicrotask(() => {
              if (stream.listenerCount('error') > 0) stream.emit('error', goawayErr);
              stream.emit('close');
            });
            return;
          }
          stream._headersSentToWire = true;
          this._activeOutStreams = (this._activeOutStreams || 0) + 1;
          this._sendFrame(FRAME_HEADERS, flags, id, hdrBlock, reqPadStrategy);
          if (stream._pendingWrites.length > 0 || (stream._endRequested && !stream._sentEndData)) {
            if (deferDataFlush) {
              queueMicrotask(() => {
                if (!stream.destroyed && !stream.closed) stream._flushData();
              });
            } else {
              stream._flushData();
            }
          }
        };
        stream._sendHeadersNow = sendHeadersNow;
        const maxConc = (this.remoteSettings && typeof this.remoteSettings.maxConcurrentStreams === 'number')
          ? this.remoteSettings.maxConcurrentStreams
          : 0xffffffff;
        const inFlightOut = (this._activeOutStreams || 0) + (this._scheduledOutStreams || 0);
        if (this._rawSocket && this._rawSocket.connecting) {
          if (!this._pendingConnectRequests) {
            this._pendingConnectRequests = [];
            const evName = this._rawSocket.encrypted ? 'secureConnect' : 'connect';
            this._rawSocket.once(evName, () => {
              const flushConnectQueued = () => {
                const queued = this._pendingConnectRequests ? this._pendingConnectRequests.splice(0) : [];
                this._pendingConnectRequests = null;
                if (this.destroyed || this.closed) return;
                for (let qi = 0; qi < queued.length; qi++) {
                  const entry = queued[qi];
                  if (entry.stream.destroyed || entry.stream.closed || entry.stream._headersSentToWire) continue;
                  const mc = (this.remoteSettings && typeof this.remoteSettings.maxConcurrentStreams === 'number')
                    ? this.remoteSettings.maxConcurrentStreams
                    : 0xffffffff;
                  const inf = (this._activeOutStreams || 0) + (this._scheduledOutStreams || 0);
                  if (inf >= mc) {
                    if (!this._pendingOutRequests) this._pendingOutRequests = [];
                    this._pendingOutRequests.push(entry.sendHeadersNow);
                  } else {
                    entry.sendHeadersNow(true);
                  }
                }
              };
              if (typeof setImmediate === 'function') setImmediate(flushConnectQueued);
              else queueMicrotask(flushConnectQueued);
            });
          }
          this._pendingConnectRequests.push({ stream, sendHeadersNow });
        } else if (inFlightOut >= maxConc) {
          if (!this._pendingOutRequests) this._pendingOutRequests = [];
          this._pendingOutRequests.push(sendHeadersNow);
        } else if (this._processingFrames || this._abortSignal) {
          stream._slotReserved = true;
          this._scheduledOutStreams = (this._scheduledOutStreams || 0) + 1;
          queueMicrotask(sendHeadersNow);
        } else if (reqPadStrategy === HTTP2_CONSTANTS.PADDING_STRATEGY_ALIGNED && !this._remoteSettingsReceived) {
          if (!this._pendingRemoteSettingsQueue) this._pendingRemoteSettingsQueue = [];
          let fired = false;
          const runOnce = () => {
            if (fired) return;
            fired = true;
            sendHeadersNow();
          };
          this._pendingRemoteSettingsQueue.push(runOnce);
          if (typeof setImmediate === 'function') setImmediate(runOnce);
          else queueMicrotask(runOnce);
        } else {
          sendHeadersNow();
        }
        if (endStream) {
          stream._endRequested = true;
          stream._sentEndData = true;
        }
        stream._readyPending = true;
        if (o.signal) {
          const sig = o.signal;
          const onAbort = () => {
            const abortErr = new Error('The operation was aborted');
            abortErr.name = 'AbortError';
            abortErr.code = 'ABORT_ERR';
            if (sig.reason !== undefined) abortErr.cause = sig.reason;
            stream.rstCode = HTTP2_CONSTANTS.NGHTTP2_CANCEL;
            stream.destroy(abortErr);
          };
          const cleanupSig = () => { try { sig.removeEventListener('abort', onAbort); } catch {} };
          sig.addEventListener('abort', onAbort, { once: true });
          stream.once('close', cleanupSig);
          this.once('close', cleanupSig);
          this.prependOnceListener('error', cleanupSig);
        }
        return stream;
      }
      get state() {
        if (this.destroyed) return {};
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
        if (msecs !== undefined && typeof msecs !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "msecs" argument must be of type number.${h2FmtReceived(msecs)}`, TypeError);
        }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        if (typeof cb === 'function') this.once('timeout', cb);
        if (this._timeoutTimer) { clearTimeout(this._timeoutTimer); this._timeoutTimer = null; }
        class TimersList {
          constructor() {
            this._idleNext = null;
            this._idlePrev = null;
          }
          [Symbol.for('nodejs.util.inspect.custom')]() {
            return `TimersList {\n  _idleNext: [Timeout],\n  _idlePrev: [Timeout]\n}`;
          }
        }
        class Timeout {
          constructor(ms) {
            this._idleTimeout = ms;
            this._idlePrev = null;
            this._idleNext = null;
          }
          [Symbol.for('nodejs.util.inspect.custom')]() {
            return `Timeout {\n  _idleTimeout: ${this._idleTimeout},\n  _idlePrev: [TimersList],\n  _idleNext: [TimersList]\n}`;
          }
        }
        const tObj = new Timeout(msecs);
        const tList = new TimersList();
        tObj._idlePrev = tList;
        tObj._idleNext = tList;
        tList._idlePrev = tObj;
        tList._idleNext = tObj;
        this[Symbol.for('::buntimeout::')] = tObj;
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
      get encrypted() {
        return !!(this._scheme === 'https' || (this._rawSocket && this._rawSocket.encrypted) || this.alpnProtocol === 'h2');
      }
      get originSet() {
        if (!this._rawSocket || !this.encrypted) return undefined;
        return Array.from(this._originSet);
      }
      origin(...origins) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (origins.length === 0) return;
        const bufs = [];
        let totalLen = 0;
        for (const item of origins) {
          let str = '';
          if (typeof item === 'string') {
            let parsedUrl;
            try { parsedUrl = new URL(item); } catch { throw nodeErr('ERR_INVALID_URL', `Invalid URL: ${item}`, TypeError); }
            str = parsedUrl.origin;
          } else if (item && typeof item === 'object' && typeof item.origin === 'string') {
            str = item.origin;
          } else {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "origin" argument must be of type string or URL.${h2FmtReceived(item)}`, TypeError);
          }
          if (!str || str === 'null') {
            throw nodeErr('ERR_HTTP2_INVALID_ORIGIN', 'HTTP/2 ORIGIN frames require a valid origin', TypeError);
          }
          const b = Buffer.from(str, 'ascii');
          const entry = Buffer.alloc(2 + b.length);
          entry.writeUInt16BE(b.length, 0);
          b.copy(entry, 2);
          bufs.push(entry);
          totalLen += entry.length;
        }
        if (totalLen > 16384) {
          throw nodeErr('ERR_HTTP2_ORIGIN_LENGTH', 'HTTP/2 ORIGIN frames are limited to 16384 bytes', TypeError);
        }
        this._sendFrame(0x0c, 0, 0, Buffer.concat(bufs, totalLen));
      }
      settings(newSettings = {}, cb) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof newSettings === 'function') { cb = newSettings; newSettings = {}; }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        const packed = getPackedSettings(newSettings || {});
        Object.assign(this.localSettings, newSettings || {});
        if (Array.isArray(this._pendingLocalWinQueue)) {
          this._pendingLocalWinQueue.push(
            newSettings && typeof newSettings.initialWindowSize === 'number'
              ? newSettings.initialWindowSize
              : null
          );
        }
        this._pendingSettingsAckCount++;
        this.pendingSettingsAck = true;
        if (this._pendingSettingsAckCount >= this._maxOutstandingSettings) {
          const err = nodeErr('ERR_HTTP2_MAX_PENDING_SETTINGS_ACK', 'Maximum number of pending settings acknowledgements exceeded');
          this.goaway(HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR);
          queueMicrotask(() => {
            if (!this.destroyed) this.destroy(err);
          });
          return;
        }
        this._sendFrame(FRAME_SETTINGS, 0, 0, packed);
        if (typeof cb === 'function') this.once('localSettings', () => cb(null, this.localSettings, 0));
      }
      ping(payload, cb) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof payload === 'function') { cb = payload; payload = Buffer.alloc(8); }
        else if (payload !== undefined && !ArrayBuffer.isView(payload)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "payload" argument must be an instance of Buffer, TypedArray, or DataView.${h2FmtReceived(payload)}`, TypeError);
        }
        const p = Buffer.isBuffer(payload) ? payload : (ArrayBuffer.isView(payload) ? Buffer.from(payload.buffer, payload.byteOffset, payload.byteLength) : Buffer.alloc(8));
        if (p.length !== 8) throw nodeErr('ERR_HTTP2_PING_LENGTH', 'HTTP2 ping payload must be 8 bytes', RangeError);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        const ah = globalThis.__home_async_hooks_internal;
        const asyncId = ah ? ah.allocId() : 0;
        const triggerId = ah ? ah.executionAsyncId() : 0;
        const frame = ah ? ah.captureFrame() : undefined;
        const resource = {};
        if (ah && asyncId > 0) ah.emitInit(asyncId, 'HTTP2PING', triggerId, resource);
        if (this._pingQueue.length >= this._maxOutstandingPings) {
          const cancelErr = nodeErr('ERR_HTTP2_PING_CANCEL', 'HTTP2 ping cancelled');
          queueMicrotask(() => {
            if (ah && asyncId > 0) {
              try { ah.runWithScope(asyncId, triggerId, resource, frame, cb, this, [cancelErr, 0, Buffer.alloc(0)]); }
              finally { ah.emitDestroy(asyncId); }
            } else {
              cb(cancelErr, 0, Buffer.alloc(0));
            }
          });
          return false;
        }
        const start = globalThis.performance ? globalThis.performance.now() : Date.now();
        this._pingQueue.push({ cb, start, ah, asyncId, triggerId, frame, resource });
        this._sendFrame(FRAME_PING, 0, 0, p);
        return true;
      }
      goaway(code = 0, lastStreamId = 0, opaqueData) {
        if (this.destroyed || this.closed) throw nodeErr('ERR_HTTP2_INVALID_SESSION', 'The session has been destroyed');
        if (typeof code !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type number.${h2FmtReceived(code)}`, TypeError);
        }
        if (typeof lastStreamId !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "lastStreamID" argument must be of type number.${h2FmtReceived(lastStreamId)}`, TypeError);
        }
        if (opaqueData !== undefined && !ArrayBuffer.isView(opaqueData)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "opaqueData" argument must be an instance of Buffer, TypedArray, or DataView.${h2FmtReceived(opaqueData)}`, TypeError);
        }
        const extra = opaqueData ? (Buffer.isBuffer(opaqueData) ? opaqueData : Buffer.from(opaqueData.buffer, opaqueData.byteOffset, opaqueData.byteLength)) : Buffer.alloc(0);
        const effLastStreamId = lastStreamId === 0 ? (this._lastProcStreamId || 0) : lastStreamId;
        const buf = Buffer.alloc(8 + extra.length);
        buf.writeUInt32BE(effLastStreamId & 0x7fffffff, 0);
        buf.writeUInt32BE(Number(code) >>> 0, 4);
        if (extra.length > 0) extra.copy(buf, 8);
        this._sendFrame(FRAME_GOAWAY, 0, 0, buf);
        this._goawaySent = true;
      }
      _finishClosing() {
        if (this.destroyed) return;
        const doCloseSocket = () => {
          if (this.destroyed) return;
          if (this._rawSocket && !this._rawSocket.destroyed) this._rawSocket.end();
          this._finalizeSession();
        };
        const needSettingsAck = this._pendingSettingsAckCount > 0 && this.listenerCount('localSettings') > 0;
        const needGoaway = this.listenerCount('goaway') > 0 && !this._goawayReceived;
        if ((needSettingsAck || needGoaway) && this._rawSocket && !this._rawSocket.destroyed) {
          if (this._closingWaitActive) return;
          this._closingWaitActive = true;
          let settled = false;
          const checkDone = () => {
            if (settled) return;
            const stillSettings = this._pendingSettingsAckCount > 0 && this.listenerCount('localSettings') > 0;
            const stillGoaway = this.listenerCount('goaway') > 0 && !this._goawayReceived;
            if (!stillSettings && !stillGoaway) doneWait();
          };
          const doneWait = () => {
            if (settled) return;
            settled = true;
            this._closingWaitActive = false;
            this.removeListener('localSettings', checkDone);
            this.removeListener('goaway', checkDone);
            doCloseSocket();
          };
          this.on('localSettings', checkDone);
          this.on('goaway', checkDone);
          const t = setTimeout(doneWait, 150);
          if (t && typeof t.unref === 'function') t.unref();
          return;
        }
        doCloseSocket();
      }
      close(cb) {
        if (typeof cb === 'function') this.once('close', cb);
        if (this.closed || this.destroyed) return;
        this.goaway(HTTP2_CONSTANTS.NGHTTP2_NO_ERROR);
        this.closed = true;
        this._closing = true;
        if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT) {
          for (const s of Array.from(this._streams.values())) {
            if (s && !s._isPush && !s._headersSentToWire && !s.closed && !s.destroyed) {
              this._streams.delete(s.id);
              s.closed = true;
              s.destroyed = true;
              s.session = undefined;
              const goawayErr = nodeErr('ERR_HTTP2_GOAWAY_SESSION', 'New streams cannot be created after receiving a GOAWAY');
              queueMicrotask(() => {
                if (s.listenerCount('error') > 0) s.emit('error', goawayErr);
                s.emit('close');
              });
            }
          }
        }
        if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER && this._rawSocket && !this._rawSocket.destroyed && !this._goawaySent) {
          try { this.goaway(HTTP2_CONSTANTS.NGHTTP2_NO_ERROR); } catch {}
        }
        const finishNow = () => this._finishClosing();
        if (this._streams.size === 0) {
          if (this._processingFrames) {
            if (typeof setImmediate === 'function') setImmediate(finishNow);
            else setTimeout(finishNow, 0);
          } else {
            finishNow();
          }
        } else {
          const finish = () => {
            if (this.destroyed) return;
            for (const s of this._streams.values()) {
              if (s && !s.closed && !s.destroyed) {
                s.once('close', finish);
                return;
              }
            }
            finishNow();
          };
          if (typeof setImmediate === 'function') setImmediate(finish);
          else setTimeout(finish, 0);
        }
      }
      destroy(err, code = HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) {
        if (this.destroyed) return;
        if (typeof err === 'number') {
          code = err;
          err = code !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR
            ? nodeErr('ERR_HTTP2_SESSION_ERROR', `Session closed with error code ${code}`)
            : undefined;
        }
        this._clientInitiatedDestroy = true;
        // Also without an error, so that the peer can tell this from a connection that broke.
        if (code !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR ? !this.closed : !this._goawaySent && this._rawSocket && !this._rawSocket.destroyed && !this._rawSocket.connecting) {
          try { this.goaway(code); } catch {}
        }
        this.destroyed = true;
        const openStreams = Array.from(this._streams.values());
        this._streams.clear();
        for (const s of openStreams) {
          s._wasOpenAtSessionClose = !s.closed && !s.destroyed;
          if (code !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) s.rstCode = code;
          s.closed = true;
          s.destroyed = true;
          s.session = undefined;
        }
        if (err && typeof err === 'object') {
          this._sessErrEmitted = true;
          this.emit('error', err);
          for (const s of openStreams) {
            if (s.listenerCount('error') > 0) {
              const streamErr = (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT && err.code === 'ABORT_ERR')
                ? nodeErr('ERR_HTTP2_STREAM_CANCEL', 'The pending stream has been canceled')
                : err;
              s.emit('error', streamErr);
            }
          }
        }
        if (this._rawSocket && !this._rawSocket.destroyed) {
          // What was held back until everything is read, the reason for hanging up above all.
          if (this._rawSocket.writableCorked > 0) this._rawSocket.uncork();
          if (code !== HTTP2_CONSTANTS.NGHTTP2_NO_ERROR) {
            const raw = this._rawSocket;
            const schedRaw = typeof setImmediate === 'function' ? setImmediate : queueMicrotask;
            schedRaw(() => { if (!raw.destroyed) raw.destroy(); });
          } else {
            this._rawSocket.destroy();
          }
        }
        this._finalizeSession(openStreams);
      }
      _finalizeSession(preCollectedStreams) {
        if (this._finalized) return;
        this._finalized = true;
        this.destroyed = true;
        if (this._timeoutTimer) { clearTimeout(this._timeoutTimer); this._timeoutTimer = null; }
        activeH2Sessions.delete(this);
        if (this._pingQueue && this._pingQueue.length > 0) {
          const canceledPings = this._pingQueue.splice(0);
          queueMicrotask(() => {
            for (const pending of canceledPings) {
              const cancelErr = nodeErr('ERR_HTTP2_PING_CANCEL', 'Pending ping operation was canceled');
              if (pending && typeof pending.cb === 'function') {
                try { pending.cb(cancelErr, 0, Buffer.alloc(0)); } catch {}
              }
            }
          });
        }
        const pendingStreams = Array.isArray(preCollectedStreams) ? preCollectedStreams : Array.from(this._streams.values());
        if (!Array.isArray(preCollectedStreams)) {
          this._streams.clear();
          for (const s of pendingStreams) {
            s._wasOpenAtSessionClose = !s.closed && !s.destroyed;
            s.closed = true;
            s.destroyed = true;
            s.session = undefined;
          }
        }
        recordH2PerfEntry('Http2Session', this._startTime, {
          type: this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT ? 'client' : 'server',
          bytesRead: this._bytesRead,
          bytesWritten: this._bytesWritten,
          framesReceived: this._framesReceived,
          framesSent: this._framesSent,
        });
        queueMicrotask(() => {
          this.closed = true;
          this.emit('close');
          for (const s of pendingStreams) {
            if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER && s._wasOpenAtSessionClose && !s._sentEndData) {
              s.emit('aborted');
            }
            if (this.type === HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT && s._wasOpenAtSessionClose) {
              // Cut off while still sending.
              if (!s._responseReceived && !s._remoteEnded && !s._endRequested) {
                s.aborted = true;
                s.emit('aborted');
              }
              if (s._responseReceived && !s._remoteEnded) {
                s.aborted = true;
                s.emit('aborted');
                if (s._rxFlowing) {
                  s._remoteEnded = true;
                  s.emit('end');
                }
              } else if (!s._remoteEnded && s._rxFlowing && !this._clientInitiatedDestroy) {
                s._remoteEnded = true;
                s.emit('end');
              } else if (!s._responseReceived && !this._sessErrEmitted && s.listenerCount('error') > 0) {
                s.emit('error', nodeErr('ERR_HTTP2_STREAM_CANCEL', 'The pending stream has been canceled'));
              }
            }
            s.emit('close');
          }
        });
      }
      ref() {
        this._refd = true;
        if (this._rawSocket && typeof this._rawSocket.ref === 'function') this._rawSocket.ref();
      }
      unref() {
        this._refd = false;
        if (this._rawSocket && typeof this._rawSocket.unref === 'function') this._rawSocket.unref();
      }
      [Symbol.asyncDispose]() {
        if (this.destroyed || this.closed) return Promise.resolve();
        return new Promise((resolve) => this.close(resolve));
      }
    }

    const kH2ServerOptions = Symbol('options');
    class Http2Server extends (netMod ? netMod.Server : EventEmitter) {
      constructor(opts = {}, onRequest, isSecure = false) {
        if (opts !== undefined && opts !== null && typeof opts !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${h2FmtReceived(opts)}`, TypeError);
        }
        if (opts && opts.settings !== undefined) getPackedSettings(opts.settings);
        if (isSecure && opts) {
          if (opts.ALPNCallback !== undefined && opts.ALPNProtocols !== undefined) {
            throw nodeErr('ERR_TLS_ALPN_CALLBACK_WITH_PROTOCOLS', 'The ALPNCallback and ALPNProtocols options cannot be used together', TypeError);
          }
          if (opts.ALPNCallback !== undefined && typeof opts.ALPNCallback !== 'function') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ALPNCallback" property must be of type function.${h2FmtReceived(opts.ALPNCallback)}`, TypeError);
          }
        }
        super(opts);
        this._h2Opts = Object.assign({}, opts || {});
        this[kH2ServerOptions] = Object.assign({}, this._h2Opts, {
          settings: Object.assign(getDefaultSettings(), (opts && opts.settings) || {}),
        });
        this.timeout = 0;
        this._isSecure = isSecure;
        this._allowHTTP1 = Boolean(opts.allowHTTP1);
        this._http1Opts = (opts && opts.http1Options && typeof opts.http1Options === 'object') ? opts.http1Options : null;
        if (this._http1Opts && typeof this._http1Opts.keepAliveTimeout === 'number') {
          this.keepAliveTimeout = this._http1Opts.keepAliveTimeout;
        }
        this._Http2ServerRequest = opts.Http2ServerRequest || Http2ServerRequest;
        this._Http2ServerResponse = opts.Http2ServerResponse || Http2ServerResponse;
        this._sessions = new Set();
        this._http1Sockets = new Set();
        this._alpnCallback = isSecure && typeof opts.ALPNCallback === 'function' ? opts.ALPNCallback : null;
        if (!isSecure) {
          if (!builtins._httpPlainServerPorts) builtins._httpPlainServerPorts = new Set();
          this.on('listening', () => {
            const addr = typeof this.address === 'function' ? this.address() : null;
            if (addr && typeof addr === 'object' && addr.port) {
              this._plainH2Port = addr.port;
              builtins._httpPlainServerPorts.add(addr.port);
            }
          });
          this.on('close', () => {
            if (this._plainH2Port !== undefined) {
              builtins._httpPlainServerPorts.delete(this._plainH2Port);
              this._plainH2Port = undefined;
            }
          });
        }
        if (isSecure) {
          const ALPNProtocols = this._alpnCallback ? undefined : opts.ALPNProtocols || (this._allowHTTP1 ? ['h2', 'http/1.1'] : ['h2']);
          builtins.tls[Symbol.for('home.tls.internals')].secure(this, Object.assign({}, opts, { ALPNProtocols }));
        }
        if (typeof onRequest === 'function') this.on('request', onRequest);

        this.on(isSecure ? 'secureConnection' : 'connection', (sock) => {
          if (isSecure) {
            if (sock.alpnProtocol !== 'h2') {
              if (this._allowHTTP1 && (sock.alpnProtocol === 'http/1.1' || sock.alpnProtocol === false)) {
                // Fall through to HTTP/1.1 protocol detection below
              } else {
                if (this.listenerCount('unknownProtocol') > 0) {
                  this.emit('unknownProtocol', sock);
                } else {
                  if (typeof sock.end === 'function' && !sock.destroyed) {
                    try {
                      sock.end('HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nMissing ALPN Protocol, expected `h2` to be available.\n');
                    } catch {}
                  }
                  const unknownTimeout = typeof this._h2Opts.unknownProtocolTimeout === 'number'
                    ? this._h2Opts.unknownProtocolTimeout
                    : 10000;
                  if (unknownTimeout > 0 && Number.isFinite(unknownTimeout)) {
                    const t = setTimeout(() => { if (!sock.destroyed) sock.destroy(); }, unknownTimeout);
                    if (typeof t.unref === 'function') t.unref();
                    sock.once('close', () => clearTimeout(t));
                    sock.once('error', () => clearTimeout(t));
                  }
                }
                return;
              }
            }
          }
          const startH2 = (initialChunk) => {
            if (!isSecure && !sock.alpnProtocol) sock.alpnProtocol = 'h2c';
            const session = new Http2Session(HTTP2_CONSTANTS.NGHTTP2_SESSION_SERVER, sock, this._h2Opts);
            if (isSecure) {
              session._scheme = 'https';
              const sniHost = sock.servername || 'localhost';
              const rPort = sock.remotePort || (typeof this.address === 'function' && this.address() ? this.address().port : 443);
              session._originSet.add(`https://${sniHost}:${rPort}`);
            }
            this._sessions.add(session);
            session.once('close', () => this._sessions.delete(session));
            session.on('error', (err) => {
              if (this.listenerCount('sessionError') > 0) {
                this.emit('sessionError', err, session);
              } else if (err && (err.code === 'ECONNRESET' || err.code === 'EPIPE')) {
                session.destroy();
              } else if (session.listenerCount('error') === 1 && this.listenerCount('error') > 0) {
                this.emit('error', err);
              }
            });
            session.on('stream', (stream, headers, flags, rawHeaders) => {
              this.emit('stream', stream, headers, flags, rawHeaders);
              const isConnect = headers && String(headers[':method'] || '').toUpperCase() === 'CONNECT';
              const hasCompatListeners = this.listenerCount('request') > 0 || this.listenerCount('checkContinue') > 0 || this.listenerCount('checkExpectation') > 0 || (isConnect && this.listenerCount('connect') > 0);
              if (hasCompatListeners) {
                const req = new this._Http2ServerRequest(stream, headers);
                const res = new this._Http2ServerResponse(stream);
                res.req = req;
                res._origReq = req;
                res._reqMethod = req.method;
                if (isConnect) {
                  if (this.listenerCount('connect') > 0) {
                    this.emit('connect', req, res);
                  } else {
                    res.statusCode = 405;
                    res.end();
                  }
                  return;
                }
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
            if (isSecure && Array.isArray(this._h2Opts.origins) && this._h2Opts.origins.length > 0 && !session.destroyed && !session.closed) {
              try { session.origin(...this._h2Opts.origins); } catch {}
            }
            if (this.timeout > 0) {
              session.setTimeout(this.timeout, () => {
                if (this.listenerCount('timeout') > 0) this.emit('timeout', session);
                else if (!session.closed && !session.destroyed) session.close();
              });
            }
            if (initialChunk && initialChunk.length > 0) session._onSocketData(initialChunk);
          };

          if (this._allowHTTP1 && !(isSecure && sock.alpnProtocol === 'h2')) {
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
              if (sock.alpnProtocol === undefined) sock.alpnProtocol = 'http/1.1';
              sock.server = this;
              this._http1Sockets.add(sock);
              sock.once('close', () => this._http1Sockets.delete(sock));
              const headText = peeked.subarray(0, headerEnd).toString('utf8');
              const lines = headText.split('\r\n');
              const [method = 'GET', url = '/', httpVer = 'HTTP/1.1'] = (lines[0] || '').split(' ');
              const headers = {};
              for (let i = 1; i < lines.length; i++) {
                const idx = lines[i].indexOf(':');
                if (idx > 0) headers[lines[i].slice(0, idx).trim().toLowerCase()] = lines[i].slice(idx + 1).trim();
              }
              const ReqCtor = this._http1Opts && typeof this._http1Opts.IncomingMessage === 'function' ? this._http1Opts.IncomingMessage : null;
              const ResCtor = this._http1Opts && typeof this._http1Opts.ServerResponse === 'function' ? this._http1Opts.ServerResponse : null;
              let req;
              if (ReqCtor) {
                req = new ReqCtor(sock);
                req.httpVersion = httpVer.replace('HTTP/', '');
                req.method = method;
                req.url = url;
                req.headers = headers;
                req.socket = sock;
              } else {
                req = Object.assign(new EventEmitter(), {
                  httpVersion: httpVer.replace('HTTP/', ''),
                  method,
                  url,
                  headers,
                  socket: sock,
                });
              }
              let res;
              if (ResCtor) {
                res = new ResCtor(req);
                res.socket = sock;
                res.connection = sock;
                res._server = this;
                res.shouldKeepAlive = false;
              } else {
                res = {
                  statusCode: 200,
                  statusMessage: 'OK',
                  _headers: {},
                  setHeader(k, v) { this._headers[String(k).toLowerCase()] = v; },
                  writeHead(code, msgOrHdrs, hdrs) {
                    this.statusCode = code;
                    if (typeof msgOrHdrs === 'string') {
                      this.statusMessage = msgOrHdrs;
                      if (hdrs) Object.assign(this._headers, hdrs);
                    } else if (msgOrHdrs && typeof msgOrHdrs === 'object') {
                      Object.assign(this._headers, msgOrHdrs);
                    }
                  },
                  end(body = '') {
                    const bodyBuf = Buffer.isBuffer(body) ? body : Buffer.from(String(body), 'utf8');
                    let raw = `HTTP/1.1 ${this.statusCode} ${this.statusMessage || 'OK'}\r\nContent-Length: ${bodyBuf.length}\r\nConnection: close\r\n`;
                    for (const [k, v] of Object.entries(this._headers)) raw += `${k}: ${v}\r\n`;
                    raw += '\r\n';
                    sock.write(Buffer.concat([Buffer.from(raw, 'utf8'), bodyBuf]));
                    sock.end();
                  },
                };
              }
              this.emit('request', req, res);
            };
            sock.on('data', onFirstData);
          } else {
            startH2(null);
          }
        });
      }
      setTimeout(msecs, cb) {
        if (msecs !== undefined && typeof msecs !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "msecs" argument must be of type number.${h2FmtReceived(msecs)}`, TypeError);
        }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        this.timeout = msecs;
        if (typeof cb === 'function') this.on('timeout', cb);
        return this;
      }
      updateSettings(settings) {
        if (settings !== undefined && (settings === null || typeof settings !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "settings" argument must be of type object.${h2FmtReceived(settings)}`, TypeError);
        }
        getPackedSettings(settings === undefined ? {} : settings);
        const nextSettings = Object.assign({}, this[kH2ServerOptions].settings || getDefaultSettings(), settings || {});
        this._h2Opts.settings = nextSettings;
        this[kH2ServerOptions].settings = nextSettings;
      }
      close(cb) {
        for (const s of Array.from(this._sessions)) {
          if (s && !s.closed && !s.destroyed) {
            try { s.close(); } catch {}
          }
        }
        for (const sock of Array.from(this._http1Sockets)) {
          if (sock && !sock.destroyed) {
            try { sock.destroy(); } catch {}
          }
        }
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
            res._headers = {};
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
      if (opts !== undefined && (typeof opts !== 'object' || opts === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      opts = opts || {};
      const u = typeof authority === 'string' ? new URL(authority) : authority;
      if (!u || typeof u !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "authority" argument must be of type string or an instance of URL.', TypeError);
      }
      const proto = u.protocol || opts.protocol || 'http:';
      if (proto !== 'http:' && proto !== 'https:') {
        throw nodeErr('ERR_HTTP2_UNSUPPORTED_PROTOCOL', `protocol "${proto}" is unsupported.`, Error);
      }
      const host = (opts.host !== undefined && opts.host !== null && opts.host !== '') ? String(opts.host) : (u.hostname || '127.0.0.1');
      const portStr = (opts.port !== undefined && opts.port !== null && opts.port !== '')
        ? String(opts.port)
        : (u.port ? String(u.port) : (proto === 'https:' ? '443' : '80'));
      const port = Number(portStr) || (proto === 'https:' ? 443 : 80);
      const isHttps = proto === 'https:';
      const effectiveServername = (typeof opts.servername === 'string' && opts.servername.length > 0) ? opts.servername : host;
      const netConnectOpts = { port: portStr, host, noDelay: true };
      if (opts.localAddress !== undefined) netConnectOpts.localAddress = opts.localAddress;
      if (opts.localPort !== undefined) netConnectOpts.localPort = opts.localPort;
      if (opts.lookup !== undefined) netConnectOpts.lookup = opts.lookup;
      if (opts.family !== undefined) netConnectOpts.family = opts.family;
      if (opts.hints !== undefined) netConnectOpts.hints = opts.hints;
      if (opts.autoSelectFamily !== undefined) netConnectOpts.autoSelectFamily = opts.autoSelectFamily;
      if (opts.autoSelectFamilyAttemptTimeout !== undefined) netConnectOpts.autoSelectFamilyAttemptTimeout = opts.autoSelectFamilyAttemptTimeout;
      let sock;
      if (typeof opts.createConnection === 'function') {
        sock = opts.createConnection(u, opts);
      } else if (isHttps && builtins.tls && typeof builtins.tls.connect === 'function') {
        const isIpTarget = Boolean(netMod && typeof netMod.isIP === 'function' && netMod.isIP(effectiveServername.replace(/^\[|\]$/g, '')));
        const tlsOpts = Object.assign({}, opts, netConnectOpts, {
          port,
          host,
          ALPNProtocols: opts.ALPNProtocols || ['h2'],
        });
        delete tlsOpts.signal;
        if (opts.servername !== undefined) {
          tlsOpts.servername = opts.servername || (isIpTarget ? undefined : host);
        } else if (!isIpTarget) {
          tlsOpts.servername = effectiveServername;
        }
        sock = builtins.tls.connect(tlsOpts);
      } else {
        sock = netMod.connect(netConnectOpts);
      }
      if (!sock.alpnProtocol && !sock.encrypted) sock.alpnProtocol = isHttps ? 'h2' : 'h2c';
      const session = new Http2Session(HTTP2_CONSTANTS.NGHTTP2_SESSION_CLIENT, sock, opts);
      if (sock.encrypted) sock.once('secureConnect', () => { session.alpnProtocol = sock.alpnProtocol; });
      session._scheme = (u.protocol || 'http:').replace(/:$/, '');
      const authBaseHost = isHttps ? effectiveServername : host;
      const authHost = authBaseHost.includes(':') && !authBaseHost.startsWith('[') ? `[${authBaseHost}]` : authBaseHost;
      session._authority = `${authHost}:${port}`;
      if (isHttps) {
        session._originSet.add(`https://${authHost}:${port}`);
      } else if (u.origin && u.origin !== 'null') {
        session._originSet.add(u.origin);
      } else {
        session._originSet.add(`${session._scheme}://${session._authority}`);
      }
      if (typeof listener === 'function') session.once('connect', listener);
      if (opts.signal) {
        session._abortSignal = opts.signal;
        const sig = opts.signal;
        const onAbort = () => {
          const abortErr = new Error('The operation was aborted');
          abortErr.name = 'AbortError';
          abortErr.code = 'ABORT_ERR';
          if (sig.reason !== undefined) abortErr.cause = sig.reason;
          session.destroy(abortErr);
        };
        if (sig.aborted) {
          queueMicrotask(onAbort);
        } else {
          const cleanupSig = () => { try { sig.removeEventListener('abort', onAbort); } catch {} };
          sig.addEventListener('abort', onAbort, { once: true });
          session.once('close', cleanupSig);
          session.prependOnceListener('error', cleanupSig);
        }
      }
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

    function makeH2CompatSocketProxy(stream) {
      if (stream._compatSocketProxy) return stream._compatSocketProxy;
      const target = stream.session && (stream.session._rawSocket || stream.session.socket) ? (stream.session._rawSocket || stream.session.socket) : Object.create(null);
      const streamProps = new Set([
        'destroyed', 'readable', 'writable', 'on', 'once', 'end', 'emit', 'destroy',
        'writableHighWaterMark', 'writableLength', 'writableNeedDrain', 'writableObjectMode',
        'readableHighWaterMark', 'readableLength', 'readableObjectMode',
      ]);
      const blockedSet = new Set(['read', 'write', 'pause', 'resume']);
      const proxy = new Proxy(target, {
        get(t, prop, receiver) {
          if (blockedSet.has(prop)) {
            return () => {
              throw nodeErr('ERR_HTTP2_NO_SOCKET_MANIPULATION', 'HTTP/2 sockets should not be directly manipulated (e.g. read and written)');
            };
          }
          if (streamProps.has(prop)) {
            const v = stream[prop];
            return typeof v === 'function' ? v.bind(stream) : v;
          }
          if (prop === 'setTimeout') {
            return stream.session && typeof stream.session.setTimeout === 'function'
              ? stream.session.setTimeout.bind(stream.session)
              : undefined;
          }
          const v = Reflect.get(t, prop, t);
          return typeof v === 'function' ? v.bind(t) : v;
        },
        set(t, prop, val) {
          if (blockedSet.has(prop)) {
            throw nodeErr('ERR_HTTP2_NO_SOCKET_MANIPULATION', 'HTTP/2 sockets should not be directly manipulated (e.g. read and written)');
          }
          if (streamProps.has(prop)) {
            stream[prop] = val;
            return true;
          }
          if (prop === 'setTimeout') {
            if (stream.session) stream.session.setTimeout = val;
            return true;
          }
          t[prop] = val;
          return true;
        },
      });
      stream._compatSocketProxy = proxy;
      return proxy;
    }

    class Http2ServerRequest extends EventEmitter {
      constructor(stream, headers) {
        super();
        this.stream = stream;
        this._socketProxy = makeH2CompatSocketProxy(stream);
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
        this._method = headers[':method'] || 'GET';
        this.url = headers[':path'] || '/';
        this.authority = headers[':authority'] || headers.host || '';
        this.scheme = headers[':scheme'] || 'http';
        this.complete = false;
        this.aborted = false;
        this.destroyed = false;
        this.trailers = Object.create(null);
        this.rawTrailers = [];
        this._dataBuf = [];
        this._streamEnded = false;
        this._endEmitted = false;
        this._flowing = false;
        this._paused = false;
        this.on('newListener', (ev) => {
          if ((ev === 'data' || ev === 'end') && !this._paused) {
            this._flowing = true;
            queueMicrotask(() => this._flushBuffered());
          }
        });
        stream.on('trailers', (hdrs, _flags, rawPairs) => {
          if (hdrs && typeof hdrs === 'object') {
            for (const [k, v] of Object.entries(hdrs)) {
              this.trailers[k] = v;
            }
          }
          if (Array.isArray(rawPairs) && rawPairs.length > 0) {
            for (let i = 0; i < rawPairs.length; i++) this.rawTrailers.push(rawPairs[i]);
          } else if (hdrs && typeof hdrs === 'object') {
            for (const [k, v] of Object.entries(hdrs)) {
              this.rawTrailers.push(k, String(v));
            }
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
          this.destroyed = true;
          if (!this.complete && !this.aborted) {
            this.aborted = true;
            this.complete = true;
            this.emit('aborted');
          }
          this.emit('close');
        });
        const onStreamError = (e) => {
          if (e && e.code === 'ERR_HTTP2_STREAM_ERROR') return;
          if (stream.listenerCount('error') === 1 && this.listenerCount('error') > 0) {
            this.emit('error', e);
          }
        };
        stream.on('error', onStreamError);
      }
      get socket() { return this._socketProxy; }
      get connection() { return this.socket; }
      get readable() { return !this.complete && !this.aborted && !this.destroyed; }
      get readableEnded() { return Boolean(this._endEmitted); }
      get method() { return this._method; }
      set method(val) {
        if (typeof val !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "method" argument must be of type string.${h2FmtReceived(val)}`, TypeError);
        }
        if (val.trim().length === 0) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'method' is invalid. Received '${val}'`, TypeError);
        }
        this._method = val;
      }
      _flushBuffered() {
        while (this._dataBuf.length > 0 && this._flowing) {
          this.emit('data', this._dataBuf.shift());
        }
        if (this._streamEnded && !this.complete && this._flowing) {
          this.complete = true;
          this._endEmitted = true;
          this.emit('end');
        }
      }
      resume() {
        this._paused = false;
        this._flowing = true;
        queueMicrotask(() => this._flushBuffered());
        return this;
      }
      pause() {
        this._paused = true;
        this._flowing = false;
        return this;
      }
      destroy(err) {
        if (this.destroyed) return this;
        this.destroyed = true;
        this.stream.destroy(err);
        return this;
      }
      pipe(dest, opts) {
        const endOnFinish = !opts || opts.end !== false;
        const onDrain = () => this.resume();
        this.on('data', (c) => {
          if (typeof dest.write === 'function') {
            const ok = dest.write(c);
            if (ok === false && typeof dest.once === 'function') {
              this.pause();
              dest.once('drain', onDrain);
            }
          }
        });
        if (endOnFinish) this.once('end', () => { if (typeof dest.end === 'function') dest.end(); });
        return dest;
      }
      setEncoding(enc) { this.stream.setEncoding(enc); return this; }
      setTimeout(msecs, cb) {
        if (this.stream.closed || this.stream.destroyed || this.stream.writableEnded || this.stream._endRequested) return this;
        if (typeof cb === 'function') this.once('timeout', cb);
        this.stream.setTimeout(msecs, () => {
          if (!this.stream.closed && !this.stream.destroyed && !this.stream._endRequested) this.emit('timeout');
        });
        return this;
      }
    }

    class Http2ServerResponse extends EventEmitter {
      constructor(stream) {
        super();
        this.stream = stream;
        stream._compatResponse = this;
        this._socket = makeH2CompatSocketProxy(stream);
        this._statusCode = 200;
        this.headersSent = false;
        this.writableEnded = false;
        this.destroyed = false;
        this.sendDate = true;
        this._headers = {};
        this._trailers = null;
        this._finishEmitted = false;
        this._corkCount = 0;
        this._corkedChunks = [];
        stream.on('drain', () => this.emit('drain'));
        stream.on('close', () => {
          if (!this._finishEmitted) {
            this._finishEmitted = true;
            this.emit('finish');
          }
          this.emit('close');
        });
      }
      get socket() { return (this._finishEmitted || this.destroyed) ? undefined : this._socket; }
      get connection() { return this.socket; }
      get _header() { return this.headersSent; }
      get statusMessage() {
        if (!Http2ServerResponse._warnedStatusMessage && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          Http2ServerResponse._warnedStatusMessage = true;
          globalThis.process.emitWarning('Status message is not supported by HTTP/2 (RFC7540 8.1.2.4)', 'UnsupportedWarning');
        }
        return '';
      }
      set statusMessage(_v) {
        if (!Http2ServerResponse._warnedStatusMessage && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          Http2ServerResponse._warnedStatusMessage = true;
          globalThis.process.emitWarning('Status message is not supported by HTTP/2 (RFC7540 8.1.2.4)', 'UnsupportedWarning');
        }
      }
      get statusCode() { return this._statusCode; }
      set statusCode(val) {
        const code = Number(val);
        if (Number.isInteger(code) && code >= 100 && code < 200) {
          throw nodeErr('ERR_HTTP2_INFO_STATUS_NOT_ALLOWED', 'Informational status codes cannot be used', RangeError);
        }
        if (!Number.isInteger(code) || code < 200 || code > 599) {
          throw nodeErr('ERR_HTTP2_STATUS_INVALID', `Invalid status code: ${val}`, RangeError);
        }
        this._statusCode = code;
      }
      get finished() { return this.writableEnded; }
      get writableFinished() { return this.writableEnded; }
      get writable() { return !this.destroyed && !this.writableEnded; }
      get writableCorked() { return this._corkCount; }
      get writableHighWaterMark() { return this.stream.writableHighWaterMark; }
      get writableObjectMode() { return this.stream.writableObjectMode; }
      get writableNeedDrain() { return this.stream.writableNeedDrain; }
      get writableLength() {
        let len = this.stream.bufferSize || 0;
        for (let i = 0; i < this._corkedChunks.length; i++) len += this._corkedChunks[i].buf.byteLength;
        return len;
      }
      cork() {
        if (this._corkCount === 0 && this.stream && typeof this.stream._flushData === 'function') {
          this.stream._flushData();
        }
        this._corkCount++;
      }
      uncork() {
        if (this._corkCount > 0) {
          this._corkCount--;
          if (this._corkCount === 0 && this._corkedChunks.length > 0) {
            const chunks = this._corkedChunks.splice(0);
            const combined = chunks.length === 1 ? chunks[0].buf : Buffer.concat(chunks.map((c) => c.buf));
            const cbs = chunks.map((c) => c.cb).filter(Boolean);
            this._ensureHeaders(false);
            this.stream.write(combined, undefined, cbs.length ? (err) => { for (const f of cbs) f(err); } : undefined);
          }
        }
      }
      setHeader(name, value) {
        if (this.headersSent) throw nodeErr('ERR_HTTP2_HEADERS_SENT', 'Response has already been initiated.');
        if (this.destroyed || this.stream.closed || this.stream.destroyed) return this;
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${h2FmtReceived(name)}`, TypeError);
        }
        const trimmed = name.trim().toLowerCase();
        if (trimmed.startsWith(':')) {
          throw nodeErr('ERR_HTTP2_PSEUDOHEADER_NOT_ALLOWED', 'Cannot set HTTP/2 pseudo-headers', TypeError);
        }
        if (FORBIDDEN_H2_HEADERS.has(trimmed)) {
          if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            globalThis.process.emitWarning(
              `The provided ${trimmed} header is not valid, the value will be dropped from the header and will never be in use.`,
              'UnsupportedWarning'
            );
          }
          return this;
        }
        if (!HEADER_NAME_RE.test(trimmed)) {
          throw nodeErr('ERR_INVALID_HTTP_TOKEN', `Header name must be a valid HTTP token ["${name}"]`, TypeError);
        }
        if (value === null || value === undefined) {
          throw nodeErr('ERR_HTTP2_INVALID_HEADER_VALUE', `Invalid value "${value}" for header "${name}"`, TypeError);
        }
        this._headers[trimmed] = value;
        return this;
      }
      appendHeader(name, value) {
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${h2FmtReceived(name)}`, TypeError);
        }
        const lower = name.trim().toLowerCase();
        if (Object.prototype.hasOwnProperty.call(this._headers, lower)) {
          const prev = this._headers[lower];
          const arr = Array.isArray(prev) ? prev.slice() : [prev];
          if (Array.isArray(value)) arr.push(...value);
          else arr.push(value);
          return this.setHeader(name, arr);
        }
        return this.setHeader(name, value);
      }
      getHeader(name) {
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${h2FmtReceived(name)}`, TypeError);
        }
        return this._headers[name.trim().toLowerCase()];
      }
      getHeaderNames() { return Object.keys(this._headers); }
      getHeaders() { return Object.assign(Object.create(null), this._headers); }
      hasHeader(name) {
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${h2FmtReceived(name)}`, TypeError);
        }
        return Object.prototype.hasOwnProperty.call(this._headers, name.trim().toLowerCase());
      }
      removeHeader(name) {
        if (this.headersSent) throw nodeErr('ERR_HTTP2_HEADERS_SENT', 'Response has already been initiated.');
        if (this.destroyed || this.stream.closed || this.stream.destroyed) return;
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${h2FmtReceived(name)}`, TypeError);
        }
        const trimmed = name.trim().toLowerCase();
        if (trimmed === 'date') this.sendDate = false;
        delete this._headers[trimmed];
      }
      flushHeaders() { this._ensureHeaders(false); }
      writeContinue(cb) {
        if (this.headersSent || this._writeHeadCalled || this.destroyed || this.stream.closed || this.stream.destroyed) {
          if (typeof cb === 'function') queueMicrotask(cb);
          return false;
        }
        this.stream.additionalHeaders({ ':status': 100 });
        if (typeof cb === 'function') queueMicrotask(cb);
        return true;
      }
      writeEarlyHints(hints, cb) {
        if (!hints || typeof hints !== 'object' || Array.isArray(hints)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "hints" argument must be of type object.${h2FmtReceived(hints)}`, TypeError);
        }
        const out = { ':status': 103 };
        let count = 0;
        for (const [k, v] of Object.entries(hints)) {
          const lower = String(k).toLowerCase();
          if (!HEADER_NAME_RE.test(lower)) {
            throw nodeErr('ERR_INVALID_HTTP_TOKEN', `Header name must be a valid HTTP token ["${k}"]`, TypeError);
          }
          if (v === undefined || v === null) {
            throw nodeErr('ERR_HTTP2_INVALID_HEADER_VALUE', `Invalid value "${v}" for header "${k}"`, TypeError);
          }
          if (lower === 'link') {
            if (typeof v === 'string') {
              if (!v.trim()) continue;
              out.link = v;
              count++;
            } else if (Array.isArray(v)) {
              if (v.length === 0) continue;
              for (const item of v) {
                if (typeof item !== 'string') {
                  throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'hints.link\' is invalid.', TypeError);
                }
              }
              out.link = v.join(', ');
              count++;
            } else {
              throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'hints.link\' is invalid.', TypeError);
            }
          } else {
            out[lower] = Array.isArray(v) ? v.map(String).join(', ') : String(v);
            count++;
          }
        }
        if (count > 0 && !this.destroyed && !this.stream.closed) {
          this.stream.additionalHeaders(out);
        }
        if (typeof cb === 'function') queueMicrotask(cb);
      }
      writeInformation(statusCode, headers, cb) {
        if (typeof headers === 'function') { cb = headers; headers = undefined; }
        if (typeof statusCode !== 'number' || !Number.isInteger(statusCode) || statusCode < 100 || statusCode >= 200 || statusCode === 101) {
          throw nodeErr('ERR_HTTP2_STATUS_INVALID', `Invalid informational status code: ${statusCode}`, RangeError);
        }
        if (this.headersSent) throw nodeErr('ERR_HTTP_HEADERS_SENT', 'Cannot write headers after they are sent to the client');
        const out = { ':status': statusCode };
        if (headers && typeof headers === 'object') {
          for (const [k, v] of Object.entries(headers)) {
            const lower = String(k).toLowerCase();
            if (!HEADER_NAME_RE.test(lower)) {
              throw nodeErr('ERR_INVALID_HTTP_TOKEN', `Header name must be a valid HTTP token ["${k}"]`, TypeError);
            }
            if (v === undefined || v === null) {
              throw nodeErr('ERR_HTTP2_INVALID_HEADER_VALUE', `Invalid value "${v}" for header "${k}"`, TypeError);
            }
            out[lower] = Array.isArray(v) ? v.map(String).join(', ') : String(v);
          }
        }
        if (!this.destroyed && !this.stream.closed) {
          this.stream.additionalHeaders(out);
        }
        if (typeof cb === 'function') queueMicrotask(cb);
      }
      setTrailer(name, value) {
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${h2FmtReceived(name)}`, TypeError);
        }
        const trimmed = name.trim().toLowerCase();
        if (!trimmed || !HEADER_NAME_RE.test(trimmed)) {
          throw nodeErr('ERR_INVALID_HTTP_TOKEN', `Header name must be a valid HTTP token ["${name}"]`, TypeError);
        }
        if (value === undefined || value === null) {
          throw nodeErr('ERR_HTTP2_INVALID_HEADER_VALUE', `Invalid value "${value}" for header "${name}"`, TypeError);
        }
        if (!this._trailers) this._trailers = Object.create(null);
        this._trailers[trimmed] = Array.isArray(value) ? value.map(String).join(', ') : String(value);
      }
      addTrailers(headers) {
        if (!headers || typeof headers !== 'object') return;
        for (const [k, v] of Object.entries(headers)) {
          this.setTrailer(k, v);
        }
      }
      setTimeout(msecs, cb) {
        if (this.writableEnded || this.destroyed || this.stream.closed || this.stream.destroyed) return this;
        if (typeof cb === 'function') this.once('timeout', cb);
        this.stream.setTimeout(msecs, () => {
          if (!this.writableEnded && !this.destroyed) this.emit('timeout');
        });
        return this;
      }
      flushHeaders() {
        this._ensureHeaders(false);
      }
      setHeaders(headers) {
        if (this.headersSent) throw nodeErr('ERR_HTTP_HEADERS_SENT', 'Cannot set headers after they are sent to the client');
        const isHeaders = typeof globalThis.Headers === 'function' && headers instanceof globalThis.Headers;
        if (!isHeaders && !(headers instanceof Map)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "headers" argument must be an instance of Headers or Map.', TypeError);
        }
        for (const [k, v] of headers.entries()) this.setHeader(k, v);
        return this;
      }
      createPushResponse(headers, cb) {
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${h2FmtReceived(cb)}`, TypeError);
        }
        this.stream.pushStream(headers, (err, pushStream) => {
          if (err) { cb(err); return; }
          cb(null, new Http2ServerResponse(pushStream));
        });
      }
      writeHead(statusCode, statusMessage, headers) {
        if (this.destroyed || this.stream.closed || this.stream.destroyed) return this;
        if (this.headersSent || this._writeHeadCalled) throw nodeErr('ERR_HTTP2_HEADERS_SENT', 'Cannot write headers after they are sent to the client');
        if (typeof statusMessage === 'string') {
          this.statusMessage = statusMessage;
        } else if (typeof statusMessage === 'object' && statusMessage !== null) {
          headers = statusMessage; statusMessage = '';
        }
        if (statusCode !== undefined) this.statusCode = statusCode;
        if (Array.isArray(headers)) {
          if (headers.length > 0 && Array.isArray(headers[0])) {
            for (const pair of headers) {
              if (!Array.isArray(pair) || pair.length !== 2) {
                throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'headers\' is invalid.', TypeError);
              }
              this.appendHeader(pair[0], pair[1]);
            }
          } else {
            if (headers.length % 2 !== 0) {
              throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'headers' is invalid. Received an odd number of elements (${headers.length})`, TypeError);
            }
            for (let i = 0; i < headers.length; i += 2) {
              this.appendHeader(headers[i], headers[i + 1]);
            }
          }
        } else if (headers && typeof headers === 'object') {
          for (const [k, v] of Object.entries(headers)) this.setHeader(k, v);
        }
        this._writeHeadCalled = true;
        // At once: the stream may go to somebody who waits for the client, as with CONNECT.
        this._ensureHeaders(Boolean(this.stream._requestHeaders && this.stream._requestHeaders[':method'] === 'HEAD'));
        return this;
      }
      _ensureHeaders(endStream) {
        if (this.headersSent || this.destroyed || this.stream.closed || this.stream.destroyed) return;
        this.headersSent = true;
        const out = { ':status': this._statusCode };
        for (const [k, v] of Object.entries(this._headers)) {
          if (Array.isArray(v) && k !== 'set-cookie') {
            out[k] = v.join(k === 'cookie' ? '; ' : ', ');
          } else {
            out[k] = v;
          }
        }
        if (this.sendDate && !Object.prototype.hasOwnProperty.call(out, 'date')) {
          out.date = new Date().toUTCString();
        }
        this.stream.respond(out, { endStream: Boolean(endStream), _sendDate: this.sendDate });
      }
      write(chunk, encoding, cb) {
        if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
        if (this.destroyed) return false;
        if (this.writableEnded) {
          const err = nodeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
          if (typeof cb === 'function') setTimeout(() => cb(err), 25);
          else setTimeout(() => this.emit('error', err), 25);
          return false;
        }
        if (this.stream.closed || this.stream.destroyed) {
          const err = nodeErr('ERR_HTTP2_INVALID_STREAM', 'The stream has been destroyed');
          if (typeof cb === 'function') setTimeout(() => cb(err), 5);
          return false;
        }
        this._ensureHeaders(false);
        if (this._corkCount > 0) {
          const buf = Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), encoding || 'utf8'));
          this._corkedChunks.push({ buf, cb: typeof cb === 'function' ? cb : null });
          return this.writableLength < this.writableHighWaterMark;
        }
        return this.stream.write(chunk, encoding, cb);
      }
      end(chunk, encoding, cb) {
        if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
        else if (typeof encoding === 'function') { cb = encoding; encoding = 'utf8'; }
        if (this.destroyed) {
          if (typeof cb === 'function') queueMicrotask(cb);
          return this;
        }
        if (this.writableEnded) {
          if (typeof cb === 'function') {
            if (this._finishEmitted) queueMicrotask(cb);
            else this.once('finish', cb);
          }
          return this;
        }
        if (this._corkedChunks.length > 0) {
          const chunks = this._corkedChunks.splice(0);
          this._corkCount = 0;
          const combined = chunks.length === 1 ? chunks[0].buf : Buffer.concat(chunks.map((c) => c.buf));
          const cbs = chunks.map((c) => c.cb).filter(Boolean);
          this._ensureHeaders(false);
          this.stream.write(combined, undefined, cbs.length ? (err) => { for (const f of cbs) f(err); } : undefined);
        }
        this.writableEnded = true;
        const hasTrailers = Boolean(this._trailers && Object.keys(this._trailers).length > 0);
        const emitFinish = () => {
          if (!this._finishEmitted) {
            this._finishEmitted = true;
            this.emit('finish');
          }
          if (typeof cb === 'function') cb();
        };
        if (hasTrailers) {
          this._ensureHeaders(false);
          if (chunk !== undefined && chunk !== null) {
            this.stream.write(chunk, encoding, () => {
              if (!this.stream.closed && !this.stream.destroyed) this.stream.sendTrailers(this._trailers);
              emitFinish();
            });
          } else {
            if (!this.stream.closed && !this.stream.destroyed) this.stream.sendTrailers(this._trailers);
            queueMicrotask(emitFinish);
          }
          return this;
        }
        if (this.stream && this.stream._requestHeaders && this.stream._requestHeaders[':method'] === 'HEAD') {
          if (!this.headersSent) this._ensureHeaders(true);
          queueMicrotask(emitFinish);
          return this;
        }
        if (chunk === undefined || chunk === null) {
          if (!this.headersSent) {
            this._ensureHeaders(true);
            queueMicrotask(emitFinish);
          } else if (!this.stream.closed && !this.stream.destroyed) {
            this.stream.end(emitFinish);
          } else {
            queueMicrotask(emitFinish);
          }
          return this;
        }
        this._ensureHeaders(false);
        this.stream.end(chunk, encoding, emitFinish);
        return this;
      }
      destroy(err) {
        if (this.destroyed) return this;
        this.destroyed = true;
        this.writableEnded = true;
        if (!this.stream.closed && !this.stream.destroyed) {
          this.stream._suppressLocalRstError = true;
          const rstCode = (err !== undefined && err !== null)
            ? HTTP2_CONSTANTS.NGHTTP2_INTERNAL_ERROR
            : HTTP2_CONSTANTS.NGHTTP2_NO_ERROR;
          this.stream.close(rstCode);
        }
        if (!this._finishEmitted) {
          this._finishEmitted = true;
          queueMicrotask(() => this.emit('finish'));
        }
        return this;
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
      [Symbol.for('::homeH2Native::')]: {
        NghttpError,
        NativeHttp2StreamHandle,
        NativeHttp2SessionHandle,
        nghttp2ErrorString: nghttp2ErrorStringImpl,
        errConstants: NGHTTP2_ERR_CONSTANTS,
      },
      Http2ServerRequest,
      Http2ServerResponse,
      createServer(opts, onRequest) {
        if (typeof opts === 'function') { onRequest = opts; opts = {}; }
        if (opts !== undefined && (opts === null || typeof opts !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${h2FmtReceived(opts)}`, TypeError);
        }
        const o = opts || {};
        if (o.settings !== undefined && (o.settings === null || typeof o.settings !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.settings" property must be of type object.${h2FmtReceived(o.settings)}`, TypeError);
        }
        for (const k of ['maxSessionInvalidFrames', 'maxSessionRejectedStreams']) {
          if (o[k] !== undefined && (typeof o[k] !== 'number' || !Number.isInteger(o[k]) || o[k] < 0)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.${k}" is out of range. Received ${o[k]}`, RangeError);
          }
        }
        return new Http2Server(o, onRequest, false);
      },
      createSecureServer(opts, onRequest) {
        if (opts !== undefined && (opts === null || typeof opts !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${h2FmtReceived(opts)}`, TypeError);
        }
        const o = opts || {};
        if (o.settings !== undefined && (o.settings === null || typeof o.settings !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.settings" property must be of type object.${h2FmtReceived(o.settings)}`, TypeError);
        }
        for (const k of ['maxSessionInvalidFrames', 'maxSessionRejectedStreams']) {
          if (o[k] !== undefined && (typeof o[k] !== 'number' || !Number.isInteger(o[k]) || o[k] < 0)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.${k}" is out of range. Received ${o[k]}`, RangeError);
          }
        }
        return new Http2Server(o, onRequest, true);
      },
      connect: connectHttp2,
      _activeSessionCount() { return activeH2Sessions.size; },
      performServerHandshake(socket, options = {}) {
        if (!socket || typeof socket !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "socket" argument must be an instance of net.Socket.', TypeError);
        }
        if (socket._http2Bound) {
          throw nodeErr('ERR_HTTP2_SOCKET_BOUND', 'The socket is already bound to an Http2Session');
        }
        socket._http2Bound = true;
        return new Http2Session(0, socket, options);
      },
    };
    return http2Mod;
};
