// Spec-compliant HTTP/1.1 server & client (`node:http`) running directly over
// native POSIX `node:net` TCP sockets in `home-tool` test/compatibility mode.
// Provides real `req.socket`/`res.socket`, chunked transfer encoding, keep-alive,
// trailers, `100-continue`, `Upgrade`/`CONNECT`, `clientError`, and `HttpServer
// instanceof net.Server`.
globalThis.__home_tool_install_http_wire = function(builtins) {
  'use strict';
  if (!builtins.net || typeof builtins.net.Server !== 'function') return;

  const net = builtins.net;
  const { EventEmitter } = builtins.events;
  const { Stream, Readable, Writable } = builtins.stream;
  const Buffer = globalThis.Buffer;

  const STATUS_CODES = {
    100: 'Continue', 101: 'Switching Protocols', 102: 'Processing', 103: 'Early Hints',
    200: 'OK', 201: 'Created', 202: 'Accepted', 203: 'Non-Authoritative Information',
    204: 'No Content', 205: 'Reset Content', 206: 'Partial Content', 207: 'Multi-Status',
    208: 'Already Reported', 226: 'IM Used',
    300: 'Multiple Choices', 301: 'Moved Permanently', 302: 'Found', 303: 'See Other',
    304: 'Not Modified', 305: 'Use Proxy', 307: 'Temporary Redirect', 308: 'Permanent Redirect',
    400: 'Bad Request', 401: 'Unauthorized', 402: 'Payment Required', 403: 'Forbidden',
    404: 'Not Found', 405: 'Method Not Allowed', 406: 'Not Acceptable',
    407: 'Proxy Authentication Required', 408: 'Request Timeout', 409: 'Conflict',
    410: 'Gone', 411: 'Length Required', 412: 'Precondition Failed',
    413: 'Payload Too Large', 414: 'URI Too Long', 415: 'Unsupported Media Type',
    416: 'Range Not Satisfiable', 417: 'Expectation Failed', 418: "I'm a Teapot",
    421: 'Misdirected Request', 422: 'Unprocessable Entity', 423: 'Locked',
    424: 'Failed Dependency', 425: 'Too Early', 426: 'Upgrade Required',
    428: 'Precondition Required', 429: 'Too Many Requests',
    431: 'Request Header Fields Too Large', 451: 'Unavailable For Legal Reasons',
    500: 'Internal Server Error', 501: 'Not Implemented', 502: 'Bad Gateway',
    503: 'Service Unavailable', 504: 'Gateway Timeout', 505: 'HTTP Version Not Supported',
    506: 'Variant Also Negotiates', 507: 'Insufficient Storage', 508: 'Loop Detected',
    509: 'Bandwidth Limit Exceeded', 510: 'Not Extended', 511: 'Network Authentication Required',
  };

  const METHODS = [
    'ACL', 'BIND', 'CHECKOUT', 'CONNECT', 'COPY', 'DELETE', 'GET', 'HEAD',
    'LINK', 'LOCK', 'M-SEARCH', 'MERGE', 'MKACTIVITY', 'MKCALENDAR', 'MKCOL',
    'MOVE', 'NOTIFY', 'OPTIONS', 'PATCH', 'POST', 'PROPFIND', 'PROPPATCH',
    'PURGE', 'PUT', 'QUERY', 'REBIND', 'REPORT', 'SEARCH', 'SOURCE',
    'SUBSCRIBE', 'TRACE', 'UNBIND', 'UNLINK', 'UNLOCK', 'UNSUBSCRIBE',
  ];

  const FIRST_WINS_HEADERS = new Set([
    'age', 'authorization', 'content-length', 'content-type', 'etag', 'expires',
    'from', 'host', 'if-modified-since', 'if-unmodified-since', 'last-modified',
    'location', 'max-forwards', 'proxy-authorization', 'referer', 'retry-after',
    'server', 'user-agent',
  ]);

  function makeErr(code, msg, Ctor = Error) {
    const e = new Ctor(msg);
    e.code = code;
    return e;
  }

  function fmtHttpReceived(val) {
    if (val === undefined) return ' Received undefined';
    if (val === null) return ' Received null';
    if (typeof val === 'string') return ` Received type string ('${val}')`;
    if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${typeof val === 'bigint' ? `${val}n` : val})`;
    if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
    if (typeof val === 'function') return ` Received function ${val.name}`;
    if (Array.isArray(val)) return ' Received an instance of Array';
    return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
  }

  const TOKEN_CHAR = new Uint8Array(128);
  {
    const allowed = "^_`abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-0123456789!#$%&'*+.|~";
    for (let i = 0; i < allowed.length; i++) TOKEN_CHAR[allowed.charCodeAt(i)] = 1;
  }

  function hasInvalidHeaderChar(str) {
    for (let i = 0; i < str.length; i++) {
      const c = str.charCodeAt(i);
      if (c > 0xff || (c < 0x20 && c !== 0x09) || c === 0x7f) return true;
    }
    return false;
  }

  let cachedDateSec = -1;
  let cachedDateStr = '';
  function getHttpDateHeader() {
    const sec = (Date.now() / 1000) | 0;
    if (sec !== cachedDateSec) {
      cachedDateSec = sec;
      cachedDateStr = new Date(sec * 1000).toUTCString();
    }
    return cachedDateStr;
  }

  function validateHeaderName(name, label = 'Header') {
    if (typeof name !== 'string' || !name.length) {
      throw makeErr('ERR_INVALID_HTTP_TOKEN', `${label} name must be a valid HTTP token ["${name}"]`, TypeError);
    }
    for (let i = 0; i < name.length; i++) {
      const c = name.charCodeAt(i);
      if (c >= 128 || !TOKEN_CHAR[c]) {
        throw makeErr('ERR_INVALID_HTTP_TOKEN', `${label} name must be a valid HTTP token ["${name}"]`, TypeError);
      }
    }
  }

  function validateHeaderValue(name, value, label = 'header') {
    if (value === undefined) {
      throw makeErr('ERR_HTTP_INVALID_HEADER_VALUE', `Invalid value "undefined" for ${label} "${name}"`, TypeError);
    }
    if (Array.isArray(value)) {
      for (let i = 0; i < value.length; i++) {
        if (hasInvalidHeaderChar(String(value[i]))) {
          throw makeErr('ERR_INVALID_CHAR', `Invalid character in ${label} content ["${name}"]`, TypeError);
        }
      }
    } else if (hasInvalidHeaderChar(String(value))) {
      throw makeErr('ERR_INVALID_CHAR', `Invalid character in ${label} content ["${name}"]`, TypeError);
    }
  }

  function buildDistinctHeaders(raw) {
    const out = Object.create(null);
    if (raw) {
      for (let i = 0; i + 1 < raw.length; i += 2) {
        const k = String(raw[i]).toLowerCase();
        const v = raw[i + 1];
        if (out[k]) out[k].push(v);
        else out[k] = [v];
      }
    }
    return out;
  }

  function addParsedHeader(headers, meta, rawHeaders, name, value, joinDuplicateHeaders) {
    rawHeaders.push(name, value);
    const lower = name.toLowerCase();
    if (lower === 'content-length') {
      if (meta.hasCL) meta.dupCL = true;
      else meta.hasCL = true;
    } else if (lower === 'transfer-encoding') {
      if (meta.teVals) meta.teVals.push(value);
      else meta.teVals = [value];
    }
    const hasOwn = Object.prototype.hasOwnProperty.call(headers, lower);
    if (lower === 'set-cookie') {
      if (hasOwn && Array.isArray(headers[lower])) headers[lower].push(value);
      else headers[lower] = [value];
    } else if (lower === 'cookie') {
      headers[lower] = hasOwn ? `${headers[lower]}; ${value}` : value;
    } else if (hasOwn) {
      if (joinDuplicateHeaders || !FIRST_WINS_HEADERS.has(lower)) {
        headers[lower] = `${headers[lower]}, ${value}`;
      }
    } else {
      headers[lower] = value;
    }
  }

  const EMPTY_BUF = Buffer.alloc(0);
  const CRLF2_BUF = Buffer.from('\r\n\r\n');

  function hasWhitespace(str) {
    for (let i = 0; i < str.length; i++) {
      const c = str.charCodeAt(i);
      if (c === 32 || c === 9 || c === 13 || c === 10 || c === 11 || c === 12) return true;
    }
    return false;
  }

  function checkIsHttpToken(val) {
    if (typeof val !== 'string' || !val.length) return false;
    for (let i = 0; i < val.length; i++) {
      const c = val.charCodeAt(i);
      if (c >= 128 || !TOKEN_CHAR[c]) return false;
    }
    return true;
  }

  function checkInvalidHeaderChar(val) {
    if (typeof val !== 'string') return false;
    return hasInvalidHeaderChar(val);
  }

  function trimHttpOws(line, start) {
    let s = start;
    let e = line.length;
    while (s < e) {
      const c = line.charCodeAt(s);
      if (c === 32 || c === 9) s++;
      else break;
    }
    while (e > s) {
      const c = line.charCodeAt(e - 1);
      if (c === 32 || c === 9) e--;
      else break;
    }
    return line.slice(s, e);
  }

  function parseHeaderLines(lines, startIdx, maxHeadersCount, joinDuplicateHeaders, insecureHTTPParser) {
    const headers = {};
    const meta = { hasCL: false, dupCL: false, teVals: null };
    const rawHeaders = [];
    const limit = (typeof maxHeadersCount === 'number' && maxHeadersCount > 0) ? maxHeadersCount : 0;
    let count = 0;
    if (!insecureHTTPParser) {
      for (let i = startIdx || 0; i < lines.length; i++) {
        const line = lines[i];
        if (!line) continue;
        if (line.indexOf('\r') !== -1 || line.indexOf('\n') !== -1) {
          return { error: makeErr('HPE_LF_EXPECTED', 'Parse Error: Expected LF after CR') };
        }
        const idx = line.indexOf(':');
        if (idx <= 0) return null;
        const name = line.slice(0, idx);
        if (hasWhitespace(name)) return null;
        if (limit > 0 && count >= limit) continue;
        count++;
        addParsedHeader(headers, meta, rawHeaders, name, trimHttpOws(line, idx + 1), joinDuplicateHeaders);
      }
      return { headers, rawHeaders, dupCL: meta.dupCL, teVals: meta.teVals };
    }
    const rawEntries = [];
    for (let i = startIdx || 0; i < lines.length; i++) {
      const line = lines[i];
      if (!line) continue;
      if (line.indexOf('\r') !== -1 || line.indexOf('\n') !== -1) {
        return { error: makeErr('HPE_LF_EXPECTED', 'Parse Error: Expected LF after CR') };
      }
      if ((line[0] === ' ' || line[0] === '\t') && rawEntries.length > 0) {
        const cont = trimHttpOws(line, 0);
        if (cont.length > 0) {
          const prev = rawEntries[rawEntries.length - 1];
          prev.value = prev.value ? `${prev.value} ${cont}` : cont;
        }
        continue;
      }
      const idx = line.indexOf(':');
      if (idx <= 0) return null;
      const name = line.slice(0, idx);
      if (hasWhitespace(name)) return null;
      if (limit > 0 && count >= limit) continue;
      count++;
      rawEntries.push({ name, value: trimHttpOws(line, idx + 1) });
    }
    for (let i = 0; i < rawEntries.length; i++) {
      addParsedHeader(headers, meta, rawHeaders, rawEntries[i].name, rawEntries[i].value, joinDuplicateHeaders);
    }
    return { headers, rawHeaders, dupCL: meta.dupCL, teVals: meta.teVals };
  }

  function parseHeaderBlockStrict(headText, startPos, maxHeadersCount, joinDuplicateHeaders) {
    const headers = {};
    const meta = { hasCL: false, dupCL: false, teVals: null };
    const rawHeaders = [];
    const limit = (typeof maxHeadersCount === 'number' && maxHeadersCount > 0) ? maxHeadersCount : 0;
    let count = 0;
    let pos = startPos;
    const len = headText.length;
    while (pos < len) {
      let nl = headText.indexOf('\r\n', pos);
      const end = nl === -1 ? len : nl;
      if (end > pos) {
        const line = headText.slice(pos, end);
        if (line.indexOf('\r') !== -1 || line.indexOf('\n') !== -1) {
          return { error: makeErr('HPE_LF_EXPECTED', 'Parse Error: Expected LF after CR') };
        }
        const idx = line.indexOf(':');
        if (idx <= 0) return null;
        const name = line.slice(0, idx);
        if (hasWhitespace(name)) return null;
        if (limit === 0 || count < limit) {
          count++;
          addParsedHeader(headers, meta, rawHeaders, name, trimHttpOws(line, idx + 1), joinDuplicateHeaders);
        }
      }
      if (nl === -1) break;
      pos = nl + 2;
    }
    return { headers, rawHeaders, dupCL: meta.dupCL, teVals: meta.teVals };
  }

  function toBuf(chunk, enc) {
    if (Buffer.isBuffer(chunk)) return chunk;
    if (chunk instanceof Uint8Array) return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    if (ArrayBuffer.isView(chunk)) return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    if (typeof chunk === 'string') return Buffer.from(chunk, enc || 'utf8');
    throw makeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.', TypeError);
  }

  const DEFAULT_READABLE_HWM = (globalThis.process && globalThis.process.platform === 'win32') ? 16 * 1024 : 64 * 1024;

  // ---- IncomingMessage ----
  class IncomingMessage extends EventEmitter {
    constructor(socket) {
      super();
      this.socket = socket;
      this.httpVersionMajor = 1;
      this.httpVersionMinor = 1;
      this.httpVersion = '1.1';
      this.complete = false;
      this.headers = {};
      this.rawHeaders = [];
      this.trailers = {};
      this.rawTrailers = [];
      this.aborted = false;
      this.upgrade = false;
      this.url = '';
      this.method = null;
      this.statusCode = null;
      this.statusMessage = null;
      if (socket && typeof socket.readableHighWaterMark === 'number' && socket.readableHighWaterMark !== DEFAULT_READABLE_HWM) {
        this._readableHighWaterMark = socket.readableHighWaterMark;
      }
    }

    get signal() {
      if (!this._signalController && typeof globalThis.AbortController === 'function') {
        this._signalController = new globalThis.AbortController();
        if (this.aborted || (this.destroyed && !this.complete)) {
          this._signalController.abort();
        }
      }
      return this._signalController ? this._signalController.signal : undefined;
    }

    _abortSignal() {
      if (this._signalController && !this._signalController.signal.aborted) {
        this._signalController.abort();
      }
    }

    get headersDistinct() {
      if (!this._headersDistinct) this._headersDistinct = buildDistinctHeaders(this.rawHeaders);
      return this._headersDistinct;
    }
    set headersDistinct(v) { this._headersDistinct = v; }
    get trailersDistinct() {
      if (!this._trailersDistinct) this._trailersDistinct = buildDistinctHeaders(this.rawTrailers);
      return this._trailersDistinct;
    }
    set trailersDistinct(v) { this._trailersDistinct = v; }
    get connection() { return this.socket; }
    set connection(val) { this.socket = val; }
    get destroyed() { return this._destroyed; }
    set destroyed(v) { this._destroyed = Boolean(v); }
    get closed() { return this._closed; }
    set closed(v) { this._closed = Boolean(v); }
    get errored() { return this._errored; }
    set errored(v) { this._errored = v; }
    get readableEnded() { return this._readableEnded; }
    set readableEnded(v) { this._readableEnded = Boolean(v); }
    get readableHighWaterMark() { return this._readableHighWaterMark; }
    set readableHighWaterMark(v) { this._readableHighWaterMark = v; }
    get readableObjectMode() { return false; }
    get readableFlowing() { return this._flowing ? true : (this._paused ? false : null); }
    get readableEncoding() { return this._encoding; }
    get readableDidRead() { return this._didRead; }
    get readable() { return !this._destroyed && !this._readableEnded; }
    get readableAborted() { return Boolean(this.aborted || (this._destroyed && !this.complete)); }
    get readableLength() {
      if (!this._chunks) return 0;
      let total = 0;
      for (let i = 0; i < this._chunks.length; i++) total += this._chunks[i].byteLength;
      return total;
    }

    _addHeaderLine(field, value, dest) {
      const lower = String(field).toLowerCase();
      if (lower === 'set-cookie') {
        if (Array.isArray(dest[lower])) dest[lower].push(value);
        else dest[lower] = [value];
      } else if (lower === 'cookie') {
        dest[lower] = dest[lower] !== undefined ? `${dest[lower]}; ${value}` : value;
      } else if (FIRST_WINS_HEADERS.has(lower)) {
        if (dest[lower] === undefined) dest[lower] = value;
      } else {
        dest[lower] = dest[lower] !== undefined ? `${dest[lower]}, ${value}` : value;
      }
    }

    setEncoding(enc) {
      if (enc !== undefined && enc !== null) {
        if (typeof enc !== 'string' || !Buffer.isEncoding(enc)) {
          throw makeErr('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${enc}`, TypeError);
        }
      }
      this._encoding = enc || 'utf8';
      const SD = globalThis.__home_string_decoder;
      this._decoder = typeof SD === 'function' ? new SD(this._encoding) : null;
      return this;
    }

    _decodeBuf(buf) {
      if (!this._encoding) return buf;
      if (this._decoder) return this._decoder.write(buf);
      return buf.toString(this._encoding);
    }

    _scheduleReadable() {
      if (this._readableScheduled || this.destroyed || this.readableEnded) return;
      this._readableScheduled = true;
      queueMicrotask(() => {
        this._readableScheduled = false;
        if (!this.destroyed && !this.readableEnded && !this._flowing && this.listenerCount('readable') > 0) {
          this.emit('readable');
        }
      });
    }

    _pushChunk(buf) {
      if (this.destroyed || this._ended) return;
      if (buf === null) {
        this._ended = true;
        this.complete = true;
        if (this._flowing && !this._paused) {
          this._flushData();
        } else if (!this._chunks || this._chunks.length === 0) {
          if (this._sawEmptyRead && this.listenerCount('readable') > 0) {
            this._scheduleReadable();
          } else if (this._didRead) {
            queueMicrotask(() => {
              if (!this.destroyed && !this.aborted && !this.readableEnded && (!this._chunks || this._chunks.length === 0)) {
                this._emitEnd();
              }
            });
          } else if (this.listenerCount('readable') > 0) {
            this._scheduleReadable();
          }
        } else if (this._sawEmptyRead && this.listenerCount('readable') > 0) {
          this._needEofReadable = true;
        }
        return;
      }
      if (this.destroyed || this.aborted) return;
      if (buf.byteLength === 0) return;
      (this._chunks || (this._chunks = [])).push(buf);
      if (this._flowing && !this._paused) {
        this._flushData();
      } else if (this.listenerCount('readable') > 0) {
        this._scheduleReadable();
      }
    }

    _flushData() {
      if (this._paused || !this._flowing || this.destroyed || this.aborted) return;
      const run = () => {
        while (this._chunks && this._chunks.length > 0 && !this._paused && !this.destroyed && !this.aborted) {
          const buf = this._chunks.shift();
          const payload = this._decodeBuf(buf);
          if (payload !== '') {
            this.emit('data', payload);
            if (this._pipes) { for (const entry of this._pipes) entry.dest.write(payload); }
          }
        }
        if (this._ended && (!this._chunks || this._chunks.length === 0) && !this.readableEnded && !this.destroyed && !this.aborted) {
          this._emitEnd();
        }
      };
      const ah = globalThis.__home_async_hooks_internal;
      if (ah && this._asyncFrame !== undefined) {
        ah.runWithScope(this._asyncId || 0, this._asyncTriggerId || 0, this, this._asyncFrame, run, this, []);
      } else {
        run();
      }
    }

    _emitEnd() {
      if (this.readableEnded) return;
      const run = () => {
        if (this._decoder) {
          const tail = this._decoder.end();
          if (tail) {
            this.emit('data', tail);
            if (this._pipes) { for (const entry of this._pipes) entry.dest.write(tail); }
          }
        }
        this.readableEnded = true;
        this.complete = true;
        if (typeof this._beforeEndEmit === 'function') {
          const pre = this._beforeEndEmit;
          this._beforeEndEmit = null;
          pre();
        }
        this.emit('end');
        if (typeof this._onEndCleanup === 'function') {
          const fn = this._onEndCleanup;
          this._onEndCleanup = null;
          fn();
        }
        if (this._pipes) {
          for (const entry of this._pipes) {
            if (entry.end !== false && typeof entry.dest.end === 'function') entry.dest.end();
          }
        }
        if (!this._closeEmitted) {
          this._closeEmitted = true;
          this.closed = true;
          this.destroyed = true;
          this.emit('close');
        }
      };
      const ah = globalThis.__home_async_hooks_internal;
      if (ah && this._asyncFrame !== undefined) {
        ah.runWithScope(this._asyncId || 0, this._asyncTriggerId || 0, this, this._asyncFrame, run, this, []);
      } else {
        run();
      }
    }

    _read() {}

    on(ev, fn) {
      EventEmitter.prototype.on.call(this, ev, fn);
      if (ev === 'data') {
        if (!this._paused && this.listenerCount('readable') === 0) {
          this._flowing = true;
          queueMicrotask(() => this._flushData());
        }
      } else if (ev === 'readable') {
        this._paused = true;
        this._flowing = false;
        if ((this._chunks && this._chunks.length > 0) || (this._ended && !this.readableEnded)) {
          this._scheduleReadable();
        }
      }
      return this;
    }

    addListener(ev, fn) { return this.on(ev, fn); }

    read(size) {
      if (!this._chunks || this._chunks.length === 0) {
        if (this._ended && !this.readableEnded) {
          if (this._needEofReadable && this.listenerCount('readable') > 0) {
            this._needEofReadable = false;
            this._scheduleReadable();
          } else {
            queueMicrotask(() => this._emitEnd());
          }
        } else if (!this._ended) {
          this._sawEmptyRead = true;
        }
        return null;
      }
      const all = this._chunks.length === 1 ? this._chunks[0] : Buffer.concat(this._chunks);
      let decoded;
      if (typeof size === 'number' && size > 0 && size < all.byteLength) {
        this._didRead = true;
        const out = all.subarray(0, size);
        this._chunks = [all.subarray(size)];
        decoded = this._decodeBuf(out);
      } else {
        this._didRead = true;
        this._chunks = null;
        decoded = this._decodeBuf(all);
        if (this._ended && !this.readableEnded && !this._needEofReadable && this.listenerCount('readable') === 0) {
          queueMicrotask(() => this._emitEnd());
        }
      }
      if (decoded !== '' && this.listenerCount('data') > 0) {
        this.emit('data', decoded);
      }
      return decoded;
    }

    pause() { this._paused = true; this._flowing = false; return this; }
    resume() {
      this._paused = false;
      this._flowing = true;
      queueMicrotask(() => this._flushData());
      return this;
    }
    isPaused() { return this._paused; }
    pipe(dest, opts) {
      (this._pipes || (this._pipes = [])).push({ dest, end: !(opts && opts.end === false) });
      if (typeof dest.emit === 'function') dest.emit('pipe', this);
      this.resume();
      return dest;
    }
    unpipe(dest) {
      if (dest === undefined) {
        const prev = this._pipes ? this._pipes.slice() : [];
        this._pipes = null;
        for (const entry of prev) {
          if (typeof entry.dest.emit === 'function') entry.dest.emit('unpipe', this, { hasUnpiped: true });
        }
      } else {
        if (this._pipes) this._pipes = this._pipes.filter((entry) => {
          if (entry.dest === dest) {
            if (typeof entry.dest.emit === 'function') entry.dest.emit('unpipe', this, { hasUnpiped: true });
            return false;
          }
          return true;
        });
      }
      return this;
    }
    setTimeout(msecs, cb) {
      if (typeof msecs === 'number' && msecs > 2147483647) {
        if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          globalThis.process.emitWarning(
            `${msecs} does not fit into a 32-bit signed integer.\nTimeout duration was set to 1.`,
            'TimeoutOverflowWarning'
          );
        }
        msecs = 1;
      }
      if (typeof cb === 'function') this.once('timeout', cb);
      if (this.socket && typeof this.socket.setTimeout === 'function') {
        this.socket.setTimeout(msecs, () => this.emit('timeout'));
      }
      return this;
    }
    destroy(err) {
      if (this.destroyed) return this;
      this.destroyed = true;
      if (err) this.errored = err;
      if (!this.complete) this.aborted = true;
      this._abortSignal();
      const isActiveServerReq = Boolean(this._serverRes && !this._serverRes.writableEnded);
      const schedule = (globalThis.process && typeof globalThis.process.nextTick === 'function')
        ? globalThis.process.nextTick
        : queueMicrotask;
      if (err) {
        schedule(() => {
          if (!isActiveServerReq || this.listenerCount('error') > 0) {
            this.emit('error', err);
          }
        });
      }
      if (!this._serverRes && this.socket && !this.socket.destroyed && !this.complete) {
        this.socket.destroy();
      }
      schedule(() => {
        if (!this._closeEmitted) {
          this._closeEmitted = true;
          this.closed = true;
          this.emit('close');
        }
        if (this._serverRes && !this._serverRes.headersSent && !this._serverRes.writableEnded && this.socket && !this.socket.destroyed) {
          this.socket.destroy();
        }
      });
      return this;
    }
    async *[Symbol.asyncIterator]() {
      const q = [];
      let done = false;
      let err = null;
      let wake = null;
      const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
      const onData = (c) => { q.push(c); notify(); };
      const onEnd = () => { done = true; notify(); };
      const onClose = () => { done = true; notify(); };
      const onErr = (e) => { err = e; done = true; notify(); };
      this.on('data', onData);
      this.once('end', onEnd);
      this.once('close', onClose);
      this.once('error', onErr);
      try {
        while (true) {
          while (q.length > 0) yield q.shift();
          if (err) throw err;
          if (done) return;
          await new Promise(r => { wake = r; });
        }
      } finally {
        this.removeListener('data', onData);
        this.removeListener('end', onEnd);
        this.removeListener('close', onClose);
        this.removeListener('error', onErr);
      }
    }
  }
  if (typeof Readable === 'function' && Readable.prototype) {
    Object.setPrototypeOf(IncomingMessage.prototype, Readable.prototype);
    Object.setPrototypeOf(IncomingMessage, Readable);
  }
  Object.assign(IncomingMessage.prototype, {
    _isHttpWireStream: true,
    _headersDistinct: null,
    _trailersDistinct: null,
    _destroyed: false,
    _closed: false,
    _errored: null,
    _readableEnded: false,
    _readableHighWaterMark: DEFAULT_READABLE_HWM,
    _didRead: false,
    _sawEmptyRead: false,
    _needEofReadable: false,
    _readableScheduled: false,
    _chunks: null,
    _encoding: null,
    _decoder: null,
    _paused: false,
    _flowing: false,
    _ended: false,
    _pipes: null,
    _signalController: null,
  });

  // ---- OutgoingMessage base ----
  class OutgoingMessage extends EventEmitter {
    constructor() {
      super();
      this.socket = null;
      this.connection = null;
      this.headersSent = false;
      this.sendDate = true;
      this.chunkedEncoding = false;
      this.shouldKeepAlive = true;
      this.writableEnded = false;
      this.writableFinished = false;
      this.finished = false;
      this.writableObjectMode = false;
      this.outputData = [];
      this.outputSize = 0;
    }

    get destroyed() { return this._destroyed; }
    set destroyed(v) { this._destroyed = Boolean(v); }
    get closed() { return this._closed; }
    set closed(v) { this._closed = Boolean(v); }
    get errored() { return this._errored; }
    set errored(v) { this._errored = v; }
    get writable() { return !this._destroyed; }
    get writableAborted() { return !this.writableFinished && Boolean(this.destroyed || this.aborted); }
    get writableCorked() { return this._corked; }
    get writableNeedDrain() {
      return Boolean(this._needDrain || (this.socket && this.socket.writableNeedDrain));
    }
    get writableHighWaterMark() {
      return (this.socket && typeof this.socket.writableHighWaterMark === 'number') ? this.socket.writableHighWaterMark : 16384;
    }
    get writableLength() {
      return this.outputSize + (this._pendingWriteBytes || 0) + (this.socket && typeof this.socket.writableLength === 'number' ? this.socket.writableLength : 0);
    }

    _flushOutput(socket) {
      if (!socket || typeof socket.write !== 'function') return false;
      if (this.outputData.length === 0) return true;
      let ret = true;
      for (const item of this.outputData.splice(0)) {
        this.outputSize = Math.max(0, this.outputSize - (item.len || 0));
        if (item.data !== undefined && item.data !== null) {
          ret = socket.write(item.data, item.encoding, item.callback || undefined) && ret;
        } else if (typeof item.callback === 'function') {
          queueMicrotask(() => item.callback(null));
        }
      }
      return ret;
    }

    assignSocket(socket) {
      if (this.socket) {
        throw makeErr('ERR_HTTP_SOCKET_ASSIGNED', 'ServerResponse has already been assigned a socket');
      }
      this.socket = socket;
      this.connection = socket;
      if (socket) {
        socket._httpMessage = this;
        if (typeof socket.once === 'function') {
          const onSockClose = () => {
            this._assignedSockOnClose = null;
            if (!this._closeEmitted) {
              this._closeEmitted = true;
              this.closed = true;
              this.emit('close');
            }
          };
          this._assignedSockOnClose = onSockClose;
          socket.once('close', onSockClose);
        }
      }
      this._flushOutput(socket);
      this.emit('socket', socket);
    }

    detachSocket(socket) {
      if (socket && socket._httpMessage === this) socket._httpMessage = null;
      if (socket && this._assignedSockOnClose && typeof socket.removeListener === 'function') {
        socket.removeListener('close', this._assignedSockOnClose);
        this._assignedSockOnClose = null;
      }
      if (socket && this._onSockDrain && typeof socket.removeListener === 'function') {
        socket.removeListener('drain', this._onSockDrain);
        this._onSockDrain = null;
        this._sockDrainAttached = false;
      }
      if (this.socket === socket) {
        this.socket = null;
        this.connection = null;
      }
    }

    _implicitHeader() {
      throw makeErr('ERR_METHOD_NOT_IMPLEMENTED', 'The _implicitHeader() method is not implemented');
    }

    write(chunk, encoding, cb) {
      if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (this.destroyed) {
        const err = makeErr('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed');
        if (typeof cb === 'function') queueMicrotask(() => cb(err));
        return false;
      }
      if (!this.headersSent && !this._header) {
        this._implicitHeader();
      }
      if (chunk === null) {
        throw makeErr('ERR_STREAM_NULL_VALUES', 'May not write null values to stream', TypeError);
      }
      if (typeof chunk !== 'string' && !ArrayBuffer.isView(chunk)) {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "chunk" argument must be of type string, Buffer, or Uint8Array.${fmtHttpReceived(chunk)}`, TypeError);
      }
      const buf = toBuf(chunk, encoding);
      if (this.socket && typeof this.socket.write === 'function') {
        return this.socket.write(buf, cb);
      }
      this.outputData.push({ data: buf, encoding, callback: cb, len: buf.byteLength });
      this.outputSize += buf.byteLength;
      return this.outputSize < this.writableHighWaterMark;
    }

    end(chunk, encoding, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = undefined; encoding = undefined; }
      else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (this.writableEnded) {
        if (chunk !== undefined && chunk !== null) {
          const err = makeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
          if (typeof cb === 'function') queueMicrotask(() => cb(err));
          queueMicrotask(() => this.emit('error', err));
        } else if (typeof cb === 'function') {
          const err = makeErr('ERR_STREAM_ALREADY_FINISHED', 'Cannot call end after a stream was finished');
          queueMicrotask(() => cb(err));
        }
        return this;
      }
      if (!this.headersSent && typeof this._implicitHeader === 'function') {
        this._implicitHeader();
      }
      if (typeof cb === 'function') this.once('finish', cb);
      this.writableEnded = true;
      if (chunk !== undefined && chunk !== null) {
        const buf = toBuf(chunk, encoding);
        if (this.socket && typeof this.socket.write === 'function') {
          this.socket.write(buf);
          this.socket.write(Buffer.alloc(0));
        } else {
          this.outputData.push({ data: buf, encoding, callback: null, len: buf.byteLength });
          this.outputSize += buf.byteLength;
        }
      } else if (this.socket && typeof this.socket.write === 'function') {
        this.socket.write(Buffer.alloc(0));
      }
      while (this._corked > 0) this.uncork();
      this.writableFinished = true;
      this.finished = true;
      queueMicrotask(() => {
        if (!this._closeEmitted && !this.destroyed) {
          this.emit('finish');
        }
        if (!this._closeEmitted) {
          this._closeEmitted = true;
          this.closed = true;
          this.emit('close');
        }
      });
      return this;
    }

    destroy(err) {
      if (this.destroyed) return this;
      this.destroyed = true;
      if (err) this.errored = err;
      if (this.socket && typeof this.socket.destroy === 'function' && !this.socket.destroyed) {
        this.socket.destroy(err);
      }
      const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
      sched(() => {
        if (!this._closeEmitted) {
          this._closeEmitted = true;
          this.closed = true;
          this.emit('close');
        }
      });
      return this;
    }

    cork() {
      this._corked++;
      if (this.socket && typeof this.socket.cork === 'function') this.socket.cork();
    }

    uncork() {
      if (this._corked > 0) this._corked--;
      if (this.socket && typeof this.socket.uncork === 'function') this.socket.uncork();
    }

    [Symbol.for('nodejs.rejection')](err) {
      this.destroy(err);
    }

    setHeader(name, value) {
      if (this.headersSent || this._header) throw makeErr('ERR_HTTP_HEADERS_SENT', 'Cannot set headers after they are sent to the client');
      validateHeaderName(name);
      validateHeaderValue(name, value);
      const lower = name.toLowerCase();
      if (this._removedHeaders) this._removedHeaders.delete(lower);
      if (!this._hdrMap) this._hdrMap = new Map();
      this._hdrMap.set(lower, { name, value });
      return this;
    }

    setHeaders(headers) {
      if (this.headersSent) throw makeErr('ERR_HTTP_HEADERS_SENT', 'Cannot set headers after they are sent to the client');
      const isHeaders = typeof globalThis.Headers === 'function' && headers instanceof globalThis.Headers;
      const isMap = headers instanceof Map;
      if (!isHeaders && !isMap) {
        throw makeErr('ERR_INVALID_ARG_TYPE', 'The "headers" argument must be an instance of Headers or Map.', TypeError);
      }
      if (isHeaders && typeof headers.getSetCookie === 'function') {
        const cookies = headers.getSetCookie();
        if (cookies && cookies.length > 0) {
          this.setHeader('set-cookie', cookies.length === 1 ? cookies[0] : cookies);
        }
      }
      for (const [k, v] of headers.entries()) {
        if (isHeaders && String(k).toLowerCase() === 'set-cookie') continue;
        this.setHeader(k, v);
      }
      return this;
    }

    appendHeader(name, value) {
      const lower = String(name).toLowerCase();
      const existing = this._hdrMap ? this._hdrMap.get(lower) : undefined;
      if (!existing) return this.setHeader(name, value);
      const next = Array.isArray(existing.value) ? existing.value.concat(value) : [existing.value].concat(value);
      return this.setHeader(name, next);
    }

    getHeader(name) {
      if (typeof name !== 'string') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${fmtHttpReceived(name)}`, TypeError);
      }
      const entry = this._hdrMap ? this._hdrMap.get(name.toLowerCase()) : undefined;
      return entry ? entry.value : undefined;
    }

    getHeaders() {
      const out = Object.create(null);
      if (this._hdrMap) for (const [k, v] of this._hdrMap) out[k] = v.value;
      return out;
    }

    getHeaderNames() {
      return this._hdrMap ? Array.from(this._hdrMap.keys()) : [];
    }

    getRawHeaderNames() {
      return this._hdrMap ? Array.from(this._hdrMap.values()).map(v => v.name) : [];
    }

    hasHeader(name) {
      if (typeof name !== 'string') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${fmtHttpReceived(name)}`, TypeError);
      }
      return this._hdrMap ? this._hdrMap.has(name.toLowerCase()) : false;
    }

    removeHeader(name) {
      if (this.headersSent) throw makeErr('ERR_HTTP_HEADERS_SENT', 'Cannot remove headers after they are sent to the client');
      if (typeof name !== 'string') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${fmtHttpReceived(name)}`, TypeError);
      }
      validateHeaderName(name);
      const lower = name.toLowerCase();
      if (this._hdrMap) this._hdrMap.delete(lower);
      if (!this._removedHeaders) this._removedHeaders = new Set();
      this._removedHeaders.add(lower);
    }

    addTrailers(headers) {
      if (headers === null || typeof headers !== 'object') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "headers" argument must be of type object.${fmtHttpReceived(headers)}`, TypeError);
      }
      if (Array.isArray(headers)) {
        for (let i = 0; i + 1 < headers.length; i += 2) {
          validateHeaderName(headers[i], 'Trailer');
          validateHeaderValue(headers[i], headers[i + 1], 'trailer');
          if (!this._trailers) this._trailers = [];
          this._trailers.push([headers[i], String(headers[i + 1])]);
        }
        return;
      }
      if (headers instanceof Map || (typeof globalThis.Headers === 'function' && headers instanceof globalThis.Headers)) {
        for (const [k, v] of headers.entries()) {
          validateHeaderName(k, 'Trailer');
          validateHeaderValue(k, v, 'trailer');
          if (!this._trailers) this._trailers = [];
          this._trailers.push([k, String(v)]);
        }
        return;
      }
      for (const [k, v] of Object.entries(headers)) {
        validateHeaderName(k, 'Trailer');
        validateHeaderValue(k, v, 'trailer');
        if (!this._trailers) this._trailers = [];
        this._trailers.push([k, String(v)]);
      }
    }

    setTimeout(msecs, cb) {
      if (typeof msecs === 'number' && msecs > 2147483647) {
        if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          globalThis.process.emitWarning(
            `${msecs} does not fit into a 32-bit signed integer.\nTimeout duration was set to 1.`,
            'TimeoutOverflowWarning'
          );
        }
        msecs = 1;
      }
      if (typeof cb === 'function') this.once('timeout', cb);
      this._pendingTimeout = msecs;
      this._timeoutEmitted = false;
      if (this.socket && typeof this.socket.setTimeout === 'function') {
        if (!this._onSockTimeout) {
          this._onSockTimeout = () => {
            if (this._timeoutEmitted) return;
            this._timeoutEmitted = true;
            this.emit('timeout');
          };
        }
        const applyTimeout = () => {
          if (!this.socket || this.socket.destroyed || typeof this.socket.setTimeout !== 'function') return;
          if (!this._sockTimeoutAttached) {
            this._sockTimeoutAttached = true;
            if (typeof this.socket.on === 'function') this.socket.on('timeout', this._onSockTimeout);
          }
          this.socket.setTimeout(msecs);
        };
        if (this.socket.connecting && typeof this.socket.once === 'function') {
          this.socket.once('connect', () => { if (!this.destroyed) applyTimeout(); });
        } else {
          applyTimeout();
        }
      } else {
        this.once('socket', (sock) => {
          if (!this.destroyed && sock && typeof sock.setTimeout === 'function') {
            if (!this._onSockTimeout) {
              this._onSockTimeout = () => {
                if (this._timeoutEmitted) return;
                this._timeoutEmitted = true;
                this.emit('timeout');
              };
            }
            if (!this._sockTimeoutAttached) {
              this._sockTimeoutAttached = true;
              if (typeof sock.on === 'function') sock.on('timeout', this._onSockTimeout);
            }
            sock.setTimeout(msecs);
          }
        });
      }
      return this;
    }

    clearTimeout(cb) {
      if (typeof cb === 'function') this.removeListener('timeout', cb);
      this._pendingTimeout = 0;
      if (this.socket && typeof this.socket.setTimeout === 'function') {
        this.socket.setTimeout(0);
      }
      return this;
    }

    get _headers() {
      if (!OutgoingMessage._warnedHeaders && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
        OutgoingMessage._warnedHeaders = true;
        globalThis.process.emitWarning('OutgoingMessage.prototype._headers is deprecated', 'DeprecationWarning', 'DEP0066');
      }
      return this.getHeaders();
    }

    set _headers(val) {
      if (!OutgoingMessage._warnedHeaders && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
        OutgoingMessage._warnedHeaders = true;
        globalThis.process.emitWarning('OutgoingMessage.prototype._headers is deprecated', 'DeprecationWarning', 'DEP0066');
      }
      if (this._hdrMap) this._hdrMap.clear();
      if (val && typeof val === 'object') {
        for (const [k, v] of Object.entries(val)) {
          if (!this._hdrMap) this._hdrMap = new Map();
          this._hdrMap.set(k.toLowerCase(), { name: k, value: Array.isArray(v) ? v.map(String) : String(v) });
        }
      }
    }

    get _headerNames() {
      if (!OutgoingMessage._warnedHeaderNames && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
        OutgoingMessage._warnedHeaderNames = true;
        globalThis.process.emitWarning('OutgoingMessage.prototype._headerNames is deprecated', 'DeprecationWarning', 'DEP0066');
      }
      const out = Object.create(null);
      if (this._hdrMap) for (const [k, v] of this._hdrMap) out[k] = v.name;
      return out;
    }

    set _headerNames(val) {
      if (!OutgoingMessage._warnedHeaderNames && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
        OutgoingMessage._warnedHeaderNames = true;
        globalThis.process.emitWarning('OutgoingMessage.prototype._headerNames is deprecated', 'DeprecationWarning', 'DEP0066');
      }
      if (val && typeof val === 'object') {
        for (const [k, v] of Object.entries(val)) {
          const entry = this._hdrMap ? this._hdrMap.get(k.toLowerCase()) : undefined;
          if (entry) entry.name = String(v);
        }
      }
    }
  }
  if (typeof Stream === 'function' && Stream.prototype) {
    Object.setPrototypeOf(OutgoingMessage.prototype, Stream.prototype);
    Object.setPrototypeOf(OutgoingMessage, Stream);
  }
  Object.assign(OutgoingMessage.prototype, {
    _isHttpWireStream: true,
    _hdrMap: null,
    _removedHeaders: null,
    _trailers: null,
    _headSentToSocket: false,
    _corked: 0,
    _destroyed: false,
    _closed: false,
    _errored: undefined,
    _headerSentBytes: false,
    _onFinished: null,
    _rejectNonStandardBodyWrites: false,
    _bytesWritten: 0,
  });

  // ---- ServerResponse ----
  class ServerResponse extends OutgoingMessage {
    constructor(req, options) {
      super();
      this.req = req;
      this.socket = req ? req.socket : null;
      this.connection = this.socket;
      this.statusCode = 200;
      this.statusMessage = undefined;
      this._method = (req && req.method) || 'GET';
      this._httpVersionMinor = (req && typeof req.httpVersionMinor === 'number') ? req.httpVersionMinor : 1;
      this.strictContentLength = false;
      if (options && typeof options === 'object' && options.rejectNonStandardBodyWrites !== undefined) {
        this._rejectNonStandardBodyWrites = Boolean(options.rejectNonStandardBodyWrites);
      }
      if (req) {
        const rawConn = req.headers && req.headers.connection;
        const reqConn = rawConn ? String(rawConn).toLowerCase() : '';
        this.shouldKeepAlive = this._httpVersionMinor >= 1 ? reqConn !== 'close' : reqConn === 'keep-alive';
      }
    }

    writeContinue(cb) {
      this._sent100 = true;
      if (this.socket && !this.socket.destroyed) {
        this.socket.write('HTTP/1.1 100 Continue\r\n\r\n', cb);
      } else if (!this.socket) {
        this._enqueueOutput('HTTP/1.1 100 Continue\r\n\r\n', cb);
      } else if (typeof cb === 'function') {
        queueMicrotask(cb);
      }
    }

    writeProcessing() {
      if (this.socket && !this.socket.destroyed) {
        this.socket.write('HTTP/1.1 102 Processing\r\n\r\n');
      }
    }

    writeInformation(statusCode, headers, cb) {
      if (typeof headers === 'function') { cb = headers; headers = undefined; }
      if (typeof statusCode !== 'number') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "statusCode" argument must be of type number.${fmtHttpReceived(statusCode)}`, TypeError);
      }
      if (!Number.isInteger(statusCode) || statusCode < 100 || statusCode >= 200) {
        throw makeErr('ERR_OUT_OF_RANGE', `The value of "statusCode" is out of range. It must be >= 100 and <= 199. Received ${statusCode}`, RangeError);
      }
      if (statusCode === 101) {
        throw makeErr('ERR_HTTP_INVALID_STATUS_CODE', 'Invalid status code: 101', RangeError);
      }
      if (this.headersSent) {
        throw makeErr('ERR_HTTP_HEADERS_SENT', 'Cannot write headers after they are sent to the client');
      }
      const msg = STATUS_CODES[statusCode] || 'unknown';
      let head = `HTTP/1.1 ${statusCode} ${msg}\r\n`;
      if (headers !== undefined && headers !== null) {
        if (Array.isArray(headers)) {
          if (headers.length > 0 && Array.isArray(headers[0])) {
            for (const pair of headers) {
              validateHeaderName(pair[0]);
              validateHeaderValue(pair[0], pair[1]);
              head += `${pair[0]}: ${String(pair[1])}\r\n`;
            }
          } else {
            for (let i = 0; i + 1 < headers.length; i += 2) {
              validateHeaderName(headers[i]);
              validateHeaderValue(headers[i], headers[i + 1]);
              head += `${headers[i]}: ${String(headers[i + 1])}\r\n`;
            }
          }
        } else if (typeof headers === 'object') {
          for (const [k, v] of Object.entries(headers)) {
            validateHeaderName(k);
            const arr = Array.isArray(v) ? v : [v];
            for (const item of arr) {
              validateHeaderValue(k, item);
              head += `${k}: ${String(item)}\r\n`;
            }
          }
        } else {
          throw makeErr('ERR_INVALID_ARG_TYPE', `The "headers" argument must be of type object.${fmtHttpReceived(headers)}`, TypeError);
        }
      }
      head += '\r\n';
      if (this.socket && !this.socket.destroyed) {
        this.socket.write(head, cb);
      } else if (typeof cb === 'function') {
        queueMicrotask(cb);
      }
    }

    writeEarlyHints(hints, cb) {
      if (!hints || typeof hints !== 'object' || Array.isArray(hints)) {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "hints" argument must be of type object.${fmtHttpReceived(hints)}`, TypeError);
      }
      let lines = '';
      for (const [k, v] of Object.entries(hints)) {
        validateHeaderName(k);
        const arr = Array.isArray(v) ? v : [v];
        const isLink = k.toLowerCase() === 'link';
        for (const item of arr) {
          validateHeaderValue(k, item);
          const s = String(item);
          if (isLink && !/^<[^>]+>(?:;\s*[^;=\s]+(?:=(?:"[^"]*"|[^;\s]+))?)+$/.test(s)) {
            throw makeErr('ERR_INVALID_ARG_VALUE', `The property 'hints.link' is invalid. Received '${s}'`, TypeError);
          }
          lines += `${k}: ${s}\r\n`;
        }
      }
      if (!lines) {
        if (typeof cb === 'function') queueMicrotask(cb);
        return;
      }
      const head = `HTTP/1.1 103 Early Hints\r\n${lines}\r\n`;
      if (this.socket && !this.socket.destroyed) {
        this.socket.write(head, cb);
      } else if (typeof cb === 'function') {
        queueMicrotask(cb);
      }
    }

    writeHead(statusCode, statusMessage, headers) {
      if (this.headersSent) throw makeErr('ERR_HTTP_HEADERS_SENT', 'Cannot write headers after they are sent to the client');
      this._explicitWriteHead = true;
      let code = NaN;
      if (typeof statusCode === 'number') {
        code = statusCode;
      } else if (typeof statusCode === 'string' && /^\d+$/.test(statusCode.trim())) {
        code = Number(statusCode.trim());
      }
      if (!Number.isInteger(code) || code < 100 || code > 999) {
        const disp = typeof statusCode === 'string'
          ? statusCode
          : (typeof statusCode === 'object' && statusCode !== null
            ? (Array.isArray(statusCode) ? '[]' : (typeof globalThis.__home_util_inspect === 'function' ? globalThis.__home_util_inspect(statusCode) : String(statusCode)))
            : String(statusCode));
        throw makeErr('ERR_HTTP_INVALID_STATUS_CODE', `Invalid status code: ${disp}`, RangeError);
      }
      this.statusCode = code;
      if (typeof statusMessage === 'string') {
        if (hasInvalidHeaderChar(statusMessage)) {
          throw makeErr('ERR_INVALID_CHAR', 'Invalid character in statusMessage', TypeError);
        }
        this.statusMessage = statusMessage;
      } else {
        if (typeof this.statusMessage === 'string' && hasInvalidHeaderChar(this.statusMessage)) {
          throw makeErr('ERR_INVALID_CHAR', 'Invalid character in statusMessage', TypeError);
        }
        if (statusMessage !== undefined) {
          headers = statusMessage;
        }
        if (!this.statusMessage) {
          this.statusMessage = STATUS_CODES[code] || 'unknown';
        }
      }
      if (Array.isArray(headers)) {
        const seenInCall = new Set();
        if (headers.length > 0 && Array.isArray(headers[0])) {
          for (let i = 0; i < headers.length; i++) {
            const pair = headers[i];
            if (!Array.isArray(pair) || pair.length !== 2) {
              throw makeErr('ERR_INVALID_ARG_VALUE', 'The argument \'headers\' is invalid.', TypeError);
            }
            const k = pair[0];
            const lower = typeof k === 'string' ? k.toLowerCase() : '';
            if (seenInCall.has(lower)) this.appendHeader(k, pair[1]);
            else { this.setHeader(k, pair[1]); seenInCall.add(lower); }
          }
        } else {
          if (headers.length % 2 !== 0) {
            throw makeErr('ERR_INVALID_ARG_VALUE', `The argument 'headers' is invalid. Received an odd number of elements (${headers.length})`, TypeError);
          }
          for (let i = 0; i < headers.length; i += 2) {
            const k = headers[i];
            const lower = typeof k === 'string' ? k.toLowerCase() : '';
            if (seenInCall.has(lower)) this.appendHeader(k, headers[i + 1]);
            else { this.setHeader(k, headers[i + 1]); seenInCall.add(lower); }
          }
        }
      } else if (headers instanceof Map || (typeof globalThis.Headers === 'function' && headers instanceof globalThis.Headers)) {
        this.setHeaders(headers);
      } else if (headers && typeof headers === 'object') {
        for (const k in headers) {
          if (Object.prototype.hasOwnProperty.call(headers, k)) {
            this.setHeader(k, headers[k]);
          }
        }
      }
      if (this.hasHeader('trailer') && this.hasHeader('content-length')) {
        throw makeErr('ERR_HTTP_TRAILER_INVALID', 'Trailers are invalid with this transfer encoding');
      }
      this._lockedStatusCode = this.statusCode;
      this._lockedStatusMessage = this.statusMessage;
      this.headersSent = true;
      return this;
    }

    _implicitHeader() {
      this.writeHead(this.statusCode);
    }

    _hasBody() {
      if (this._method === 'HEAD') return false;
      const sc = this._lockedStatusCode !== undefined ? this._lockedStatusCode : this.statusCode;
      if (sc === 204 || sc === 304) return false;
      if (sc >= 100 && sc < 200) return false;
      return true;
    }

    _buildHead(knownLength) {
      const sc = this._lockedStatusCode !== undefined ? this._lockedStatusCode : this.statusCode;
      const sm = this._lockedStatusCode !== undefined ? this._lockedStatusMessage : this.statusMessage;
      const msg = sm !== undefined ? sm : (STATUS_CODES[sc] || 'unknown');
      if (sc === 200 && msg === 'OK' && typeof knownLength === 'number' && !this._explicitWriteHead &&
          (!this._hdrMap || this._hdrMap.size === 0) && (!this._removedHeaders || this._removedHeaders.size === 0) && this._method !== 'HEAD') {
        this._headSentToSocket = true;
        this.headersSent = true;
        this.chunkedEncoding = false;
        const dateLine = this.sendDate ? `Date: ${getHttpDateHeader()}\r\n` : '';
        const connLine = this.shouldKeepAlive ? 'Connection: keep-alive\r\n' : 'Connection: close\r\n';
        let kaLine = '';
        if (this.shouldKeepAlive) {
          const srv = this._server || (this.socket && this.socket.server);
          const kaMs = srv && typeof srv.keepAliveTimeout === 'number' ? srv.keepAliveTimeout : 0;
          const kaSec = Math.trunc(kaMs / 1000);
          if (kaSec > 0) {
            const maxReq = srv && typeof srv.maxRequestsPerSocket === 'number' && srv.maxRequestsPerSocket > 0 ? srv.maxRequestsPerSocket : 0;
            kaLine = maxReq > 0 ? `Keep-Alive: timeout=${kaSec}, max=${maxReq}\r\n` : `Keep-Alive: timeout=${kaSec}\r\n`;
          }
        }
        this._lastHeadWasAscii = true;
        return `HTTP/1.1 200 OK\r\n${dateLine}${connLine}${kaLine}Content-Length: ${knownLength}\r\n\r\n`;
      }
      if (typeof msg === 'string' && hasInvalidHeaderChar(msg)) {
        throw makeErr('ERR_INVALID_CHAR', 'Invalid character in statusMessage', TypeError);
      }
      this._headSentToSocket = true;
      this.headersSent = true;
      if (!this._hdrMap) this._hdrMap = new Map();
      const removed = this._removedHeaders;
      if (this.sendDate && !this.hasHeader('date') && (!removed || !removed.has('date'))) {
        this._hdrMap.set('date', { name: 'Date', value: getHttpDateHeader() });
      }
      const connHeader = this.getHeader('connection');
      if (connHeader !== undefined) {
        this.shouldKeepAlive = String(connHeader).toLowerCase() !== 'close';
      } else if (!removed || !removed.has('connection')) {
        this._hdrMap.set('connection', { name: 'Connection', value: this.shouldKeepAlive ? 'keep-alive' : 'close' });
      }
      if (this.shouldKeepAlive && !this.hasHeader('keep-alive') && (!removed || !removed.has('keep-alive'))) {
        const srv = this._server || (this.socket && this.socket.server);
        const kaMs = srv && typeof srv.keepAliveTimeout === 'number' ? srv.keepAliveTimeout : 0;
        const kaSec = Math.trunc(kaMs / 1000);
        if (kaSec > 0) {
          const maxReq = srv && typeof srv.maxRequestsPerSocket === 'number' && srv.maxRequestsPerSocket > 0 ? srv.maxRequestsPerSocket : 0;
          const kaVal = maxReq > 0 ? `timeout=${kaSec}, max=${maxReq}` : `timeout=${kaSec}`;
          this._hdrMap.set('keep-alive', { name: 'Keep-Alive', value: kaVal });
        }
      }
      const hasBody = this._hasBody();
      const teReq = this.req && this.req.headers ? this.req.headers.te : '';
      const clientAcceptsChunked = Boolean(teReq && String(teReq).toLowerCase().includes('chunked'));
      if (hasBody && !this.hasHeader('content-length') && !this.hasHeader('transfer-encoding')) {
        if (typeof knownLength === 'number' && !this._explicitWriteHead && (!removed || !removed.has('content-length'))) {
          this._hdrMap.set('content-length', { name: 'Content-Length', value: String(knownLength) });
          this.chunkedEncoding = false;
        } else if ((this._httpVersionMinor >= 1 || clientAcceptsChunked) && (!removed || !removed.has('transfer-encoding'))) {
          if (!this._hdrMap) this._hdrMap = new Map();
          this._hdrMap.set('transfer-encoding', { name: 'Transfer-Encoding', value: 'chunked' });
          this.chunkedEncoding = true;
        } else {
          // No Content-Length and no Transfer-Encoding: must close on EOF.
          this.chunkedEncoding = false;
          this.shouldKeepAlive = false;
          if (!removed || !removed.has('connection')) {
            this._hdrMap.set('connection', { name: 'Connection', value: 'close' });
          }
          this._hdrMap.delete('keep-alive');
        }
      } else if (hasBody && this.hasHeader('transfer-encoding') && String(this.getHeader('transfer-encoding')).toLowerCase().includes('chunked')) {
        this.chunkedEncoding = true;
      } else if (!hasBody && (sc === 204 || sc === 304) && this.hasHeader('transfer-encoding')) {
        this.chunkedEncoding = false;
        this.shouldKeepAlive = false;
        this._hdrMap.set('connection', { name: 'Connection', value: 'close' });
        this._hdrMap.delete('keep-alive');
      }

      let head = `HTTP/1.1 ${sc} ${msg}\r\n`;
      const uniqueSet = this._uniqueHeaders;
      for (const [lower, { name, value }] of this._hdrMap.entries()) {
        if (Array.isArray(value)) {
          if (uniqueSet && uniqueSet.has(lower)) {
            head += `${name}: ${value.join(lower === 'cookie' ? '; ' : ', ')}\r\n`;
          } else {
            for (const v of value) head += `${name}: ${v}\r\n`;
          }
        } else {
          head += `${name}: ${value}\r\n`;
        }
      }
      head += '\r\n';
      return head;
    }

    _enqueueOutput(data, cb) {
      const len = typeof data === 'string' ? Buffer.byteLength(data, 'utf8') : (data ? data.byteLength : 0);
      this.outputData.push({ data, callback: cb || null, len });
      this.outputSize += len;
    }

    _flushQueued(sock) {
      this._queued = false;
      const queued = this.outputData;
      this.outputData = [];
      this.outputSize = 0;
      if (sock && !sock.destroyed) {
        for (let i = 0; i < queued.length; i++) {
          const item = queued[i];
          if (item.data !== undefined && item.data !== null) {
            sock.write(item.data, item.callback || undefined);
          } else if (typeof item.callback === 'function') {
            queueMicrotask(() => item.callback(null));
          }
        }
      } else {
        for (let i = 0; i < queued.length; i++) {
          if (typeof queued[i].callback === 'function') queueMicrotask(() => queued[i].callback(null));
        }
      }
      if (this._queuedFinished) {
        this._queuedFinished = false;
        while (this._corked > 0) this.uncork();
        const sockClosed = Boolean(sock && (sock.destroyed || sock.writableEnded));
        if (!sockClosed) {
          this.writableFinished = true;
          this.finished = true;
        }
        this._pendingWriteBytes = 0;
        const done = this._onFinished;
        this._onFinished = null;
        if (typeof done === 'function') done(this.req, this);
        queueMicrotask(() => {
          if (!sockClosed && !this._closeEmitted && !this.destroyed) {
            this.emit('finish');
          }
          if (!this._closeEmitted) {
            this._closeEmitted = true;
            this.closed = true;
            this.emit('close');
          }
        });
      }
    }

    _sendHead(knownLength) {
      if (this._headSentToSocket) return;
      const head = this._buildHead(knownLength);
      const wireHead = /^[\x00-\x7f]*$/.test(head) ? head : toBuf(head, 'latin1');
      if (this._queued || !this.socket) {
        this._enqueueOutput(wireHead);
      } else if (!this.socket.destroyed) {
        this.socket.write(wireHead);
      }
    }

    flushHeaders() {
      this._sendHead(undefined);
    }

    _send(data, encoding, cb) {
      if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (!this._headSentToSocket) this._sendHead(undefined);
      if (data === '' || data === undefined || data === null) {
        if (typeof cb === 'function') queueMicrotask(() => cb(null));
        return true;
      }
      return this.write(data, encoding, cb);
    }

    write(chunk, encoding, cb) {
      if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (chunk === null) {
        throw makeErr('ERR_STREAM_NULL_VALUES', 'May not write null values to stream', TypeError);
      }
      if (typeof chunk !== 'string' && !ArrayBuffer.isView(chunk)) {
        throw makeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.', TypeError);
      }
      if (this.writableEnded) {
        const err = makeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
        if (typeof cb === 'function') queueMicrotask(() => cb(err));
        else queueMicrotask(() => this.emit('error', err));
        return false;
      }
      const buf = toBuf(chunk, encoding);
      if (!this._hasBody()) {
        if (this._rejectNonStandardBodyWrites && buf.byteLength > 0) {
          throw makeErr('ERR_HTTP_BODY_NOT_ALLOWED', 'Adding content for this request method or response status is not allowed.');
        }
        if (!this._headSentToSocket) this._sendHead(undefined);
        if (typeof cb === 'function') queueMicrotask(() => cb(null));
        return true;
      }
      if (this.strictContentLength && this.hasHeader('content-length')) {
        const expected = Number(this.getHeader('content-length'));
        if (Number.isFinite(expected) && this._bytesWritten + buf.byteLength > expected) {
          throw makeErr('ERR_HTTP_CONTENT_LENGTH_MISMATCH', `Response body's content-length of ${this._bytesWritten + buf.byteLength} byte(s) does not match the content-length of ${expected} byte(s) set in header`);
        }
      }
      if (!this._headSentToSocket) this._sendHead(undefined);
      if (buf.byteLength === 0) {
        if (typeof cb === 'function') {
          if (this.socket && !this.socket.destroyed && typeof this.socket.write === 'function') {
            this.socket.write(Buffer.alloc(0), cb);
          } else {
            queueMicrotask(() => cb(null));
          }
        }
        return true;
      }
      this._bytesWritten += buf.byteLength;
      if (this._queued || !this.socket) {
        if (this.chunkedEncoding) {
          this._enqueueOutput(`${buf.byteLength.toString(16)}\r\n`);
          this._enqueueOutput(buf);
          this._enqueueOutput('\r\n', cb);
        } else {
          this._enqueueOutput(buf, cb);
        }
        return this.outputSize < this.writableHighWaterMark;
      }
      if (this.socket && !this.socket.destroyed) {
        const beforeSockLen = typeof this.socket.writableLength === 'number' ? this.socket.writableLength : 0;
        let wireLen = buf.byteLength;
        let ret;
        if (this.chunkedEncoding) {
          const prefix = `${buf.byteLength.toString(16)}\r\n`;
          wireLen = prefix.length + buf.byteLength + 2;
          this.socket.write(prefix);
          this.socket.write(buf);
          ret = this.socket.write('\r\n', cb);
        } else {
          ret = this.socket.write(buf, cb);
        }
        const afterSockLen = typeof this.socket.writableLength === 'number' ? this.socket.writableLength : 0;
        const unaccounted = Math.max(0, wireLen - Math.max(0, afterSockLen - beforeSockLen));
        if (!ret) {
          this._needDrain = true;
          if (!this._sockDrainAttached && typeof this.socket.once === 'function') {
            this._sockDrainAttached = true;
            const onSockDrain = () => {
              this._sockDrainAttached = false;
              this._onSockDrain = null;
              if (this._needDrain && !this.destroyed && !this.writableFinished && this.writableLength < this.writableHighWaterMark) {
                this._needDrain = false;
                this.emit('drain');
              }
            };
            this._onSockDrain = onSockDrain;
            this.socket.once('drain', onSockDrain);
          }
        }
        if (unaccounted > 0) {
          this._pendingWriteBytes = (this._pendingWriteBytes || 0) + unaccounted;
          const needsDrain = this.writableLength >= this.writableHighWaterMark;
          if (needsDrain) this._needDrain = true;
          queueMicrotask(() => {
            this._pendingWriteBytes = Math.max(0, (this._pendingWriteBytes || 0) - unaccounted);
            if (this._needDrain && !this.destroyed && !this.writableFinished && this.writableLength < this.writableHighWaterMark) {
              this._needDrain = false;
              this.emit('drain');
            }
          });
          if (needsDrain) return false;
        }
        return ret;
      }
      if (typeof cb === 'function') queueMicrotask(() => cb(null));
      return true;
    }

    end(chunk, encoding, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = undefined; encoding = undefined; }
      else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (this.destroyed) {
        if (typeof cb === 'function') queueMicrotask(() => cb());
        return this;
      }
      if (chunk !== undefined && chunk !== null && typeof chunk !== 'string' && !ArrayBuffer.isView(chunk)) {
        throw makeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.', TypeError);
      }
      if (this.writableEnded) {
        if (chunk !== undefined && chunk !== null) {
          const err = makeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
          if (typeof cb === 'function') queueMicrotask(() => cb(err));
          queueMicrotask(() => this.emit('error', err));
        } else if (typeof cb === 'function') {
          const err = makeErr('ERR_STREAM_ALREADY_FINISHED', 'Cannot call end after a stream was finished');
          queueMicrotask(() => cb(err));
        }
        return this;
      }
      const isUtf8StringChunk = typeof chunk === 'string' && (!encoding || encoding === 'utf8' || encoding === 'utf-8');
      const buf = (chunk !== undefined && chunk !== null && !isUtf8StringChunk) ? toBuf(chunk, encoding) : null;
      const hasBody = this._hasBody();
      const needByteLen = !isUtf8StringChunk || !hasBody || this.strictContentLength || !this.hasHeader('content-length');
      const chunkByteLen = needByteLen
        ? (isUtf8StringChunk ? Buffer.byteLength(chunk, 'utf8') : (buf ? buf.byteLength : 0))
        : chunk.length;
      if (!hasBody && this._rejectNonStandardBodyWrites && chunkByteLen > 0) {
        throw makeErr('ERR_HTTP_BODY_NOT_ALLOWED', 'Adding content for this request method or response status is not allowed.');
      }
      if (hasBody && this.strictContentLength && this.hasHeader('content-length')) {
        const expected = Number(this.getHeader('content-length'));
        const total = this._bytesWritten + chunkByteLen;
        if (Number.isFinite(expected) && total !== expected) {
          throw makeErr('ERR_HTTP_CONTENT_LENGTH_MISMATCH', `Response body's content-length of ${total} byte(s) does not match the content-length of ${expected} byte(s) set in header`);
        }
      }
      if (!this._headSentToSocket) {
        const sm = this._lockedStatusCode !== undefined ? this._lockedStatusMessage : this.statusMessage;
        if (typeof sm === 'string' && hasInvalidHeaderChar(sm)) {
          throw makeErr('ERR_INVALID_CHAR', 'Invalid character in statusMessage', TypeError);
        }
      }
      let directEndCb = null;
      if (typeof cb === 'function') {
        if (!this._queued && this.listenerCount('finish') === 0) directEndCb = cb;
        else this.once('finish', cb);
      }
      if (this._queued) {
        this.writableEnded = true;
        if (chunkByteLen > 0 && hasBody) this._bytesWritten += chunkByteLen;
        if (!this._headSentToSocket) {
          const head = this._buildHead(chunkByteLen);
          this._enqueueOutput(this._lastHeadWasAscii || /^[\x00-\x7f]*$/.test(head) ? head : toBuf(head, 'latin1'));
        }
        if (hasBody) {
          const bodyBuf = isUtf8StringChunk ? toBuf(chunk, 'utf8') : buf;
          if (bodyBuf && bodyBuf.byteLength > 0) {
            if (this.chunkedEncoding) {
              this._enqueueOutput(`${bodyBuf.byteLength.toString(16)}\r\n`);
              this._enqueueOutput(bodyBuf);
              this._enqueueOutput('\r\n');
            } else {
              this._enqueueOutput(bodyBuf);
            }
          }
          if (this.chunkedEncoding) {
            let tail = '0\r\n';
            if (this._trailers) {
              for (const [k, v] of this._trailers) tail += `${k}: ${v}\r\n`;
            }
            tail += '\r\n';
            this._enqueueOutput(tail);
          }
        }
        this._queuedFinished = true;
        return this;
      }
      const sockAlreadyClosed = Boolean(this.socket && (this.socket.destroyed || this.socket.writableEnded));
      this.writableEnded = true;
      if (chunkByteLen > 0 && hasBody) this._bytesWritten += chunkByteLen;
      if (!this._headSentToSocket) {
        this._lastHeadWasAscii = false;
        const head = this._buildHead(chunkByteLen);
        const headIsAscii = this._lastHeadWasAscii || /^[\x00-\x7f]*$/.test(head);
        if (this.socket && !this.socket.destroyed && !sockAlreadyClosed) {
          if (hasBody && !this.chunkedEncoding && isUtf8StringChunk && headIsAscii) {
            // Single UTF-8 encode + single send() syscall for ASCII-header string responses.
            this.socket.write(head + chunk);
          } else if (hasBody && !this.chunkedEncoding && (isUtf8StringChunk || (buf && buf.byteLength > 0))) {
            // Coalesce latin1 response headers + small body into one socket write;
            // avoid copying large bodies (>= 4 KB) on every pipelined response.
            const bodyBytes = isUtf8StringChunk ? toBuf(chunk, 'utf8') : buf;
            if (bodyBytes.byteLength < 4096) {
              const headBytes = toBuf(head, 'latin1');
              const combined = new Uint8Array(headBytes.byteLength + bodyBytes.byteLength);
              combined.set(headBytes, 0);
              combined.set(bodyBytes, headBytes.byteLength);
              this.socket.write(combined);
            } else {
              this.socket.write(headIsAscii ? head : toBuf(head, 'latin1'));
              this.socket.write(bodyBytes);
            }
          } else {
            this.socket.write(headIsAscii ? head : toBuf(head, 'latin1'));
            if (hasBody) {
              const bodyBuf = isUtf8StringChunk ? toBuf(chunk, 'utf8') : buf;
              if (bodyBuf && bodyBuf.byteLength > 0) {
                if (this.chunkedEncoding) {
                  this.socket.write(`${bodyBuf.byteLength.toString(16)}\r\n`);
                  this.socket.write(bodyBuf);
                  this.socket.write('\r\n');
                } else {
                  this.socket.write(bodyBuf);
                }
              }
              if (this.chunkedEncoding) {
                let tail = '0\r\n';
                if (this._trailers) {
                  for (const [k, v] of this._trailers) tail += `${k}: ${v}\r\n`;
                }
                tail += '\r\n';
                this.socket.write(tail);
              }
            }
          }
          if (this.socket._fd === undefined && typeof this.socket.write === 'function' && !this.socket.destroyed) {
            this.socket.write(Buffer.alloc(0));
          }
        }
      } else if (hasBody && this.socket && !this.socket.destroyed && !sockAlreadyClosed) {
        const bodyBuf = isUtf8StringChunk ? toBuf(chunk, 'utf8') : buf;
        if (bodyBuf && bodyBuf.byteLength > 0) {
          if (this.chunkedEncoding) {
            this.socket.write(`${bodyBuf.byteLength.toString(16)}\r\n`);
            this.socket.write(bodyBuf);
            this.socket.write('\r\n');
          } else {
            this.socket.write(bodyBuf);
          }
        }
        if (this.chunkedEncoding) {
          let tail = '0\r\n';
          if (this._trailers) {
            for (const [k, v] of this._trailers) tail += `${k}: ${v}\r\n`;
          }
          tail += '\r\n';
          this.socket.write(tail);
        }
      }

      while (this._corked > 0) this.uncork();
      if (!sockAlreadyClosed) {
        this.writableFinished = true;
        this.finished = true;
      }
      this._pendingWriteBytes = 0;
      if (this.socket && this._onSockDrain && typeof this.socket.removeListener === 'function') {
        this.socket.removeListener('drain', this._onSockDrain);
        this._onSockDrain = null;
        this._sockDrainAttached = false;
      }
      if (this.socket && this.socket._httpMessage === this) this.socket._httpMessage = null;
      const done = this._onFinished;
      this._onFinished = null;
      if (typeof done === 'function') done(this.req, this);
      queueMicrotask(() => {
        if (!sockAlreadyClosed && !this._closeEmitted && !this.destroyed) {
          if (this.listenerCount('prefinish') > 0) this.emit('prefinish');
          if (this.listenerCount('finish') > 0) this.emit('finish');
          if (directEndCb) directEndCb.call(this);
        }
        if (!this._closeEmitted) {
          this._closeEmitted = true;
          this.closed = true;
          if (this.listenerCount('close') > 0) this.emit('close');
        }
      });
      return this;
    }

    destroy(err) {
      if (this.destroyed) return this;
      this.destroyed = true;
      if (err) this.errored = err;
      if (this.socket && this._onSockDrain && typeof this.socket.removeListener === 'function') {
        this.socket.removeListener('drain', this._onSockDrain);
        this._onSockDrain = null;
        this._sockDrainAttached = false;
      }
      if (this.socket && !this.socket.destroyed) this.socket.destroy(err);
      queueMicrotask(() => {
        if (!this._closeEmitted) {
          this._closeEmitted = true;
          this.closed = true;
          this.emit('close');
        }
      });
      return this;
    }
  }

  // ---- Streaming HTTP/1.1 body decoder (chunked / Content-Length / EOF) ----
  function createBodyDecoder(mode, contentLength, msg, onDone) {
    let remaining = contentLength;
    let chunkBuf = Buffer.alloc(0);
    let chunkState = 'size'; // size | data | crlf | trailers | done
    let chunkSize = 0;

    function finish() {
      if (chunkState === 'done') return Buffer.alloc(0);
      chunkState = 'done';
      if (typeof onDone === 'function') onDone();
      msg._pushChunk(null);
      return chunkBuf;
    }

    return {
      feed(buf) {
        if (chunkState === 'done' || msg.destroyed || msg.aborted) return buf;
        if (mode === 'none') {
          finish();
          return buf;
        }
        if (mode === 'length') {
          if (remaining === 0) {
            finish();
            return buf;
          }
          if (buf.byteLength <= remaining) {
            remaining -= buf.byteLength;
            msg._pushChunk(buf);
            if (remaining === 0) finish();
            return Buffer.alloc(0);
          }
          const take = buf.subarray(0, remaining);
          const rest = buf.subarray(remaining);
          remaining = 0;
          msg._pushChunk(take);
          finish();
          return rest;
        }
        if (mode === 'eof') {
          if (buf.byteLength > 0) msg._pushChunk(buf);
          return Buffer.alloc(0);
        }
        // mode === 'chunked'
        chunkBuf = chunkBuf.byteLength === 0 ? buf : Buffer.concat([chunkBuf, buf]);
        while (chunkState !== 'done' && !msg.destroyed && !msg.aborted) {
          if (chunkState === 'size') {
            const idx = chunkBuf.indexOf('\r\n');
            if (idx === -1) {
              if (chunkBuf.indexOf(0x0a) !== -1) {
                return { error: makeErr('HPE_LF_EXPECTED', 'Parse Error: Invalid character in chunk size') };
              }
              break;
            }
            const rawLine = chunkBuf.subarray(0, idx).toString('latin1');
            if (rawLine.indexOf('\r') !== -1 || rawLine.indexOf('\n') !== -1) {
              return { error: makeErr('HPE_LF_EXPECTED', 'Parse Error: Invalid character in chunk size') };
            }
            const semi = rawLine.indexOf(';');
            const hexPart = semi === -1 ? rawLine : rawLine.slice(0, semi);
            chunkBuf = chunkBuf.subarray(idx + 2);
            if (!/^[0-9a-fA-F]+[ \t]*$/.test(hexPart)) {
              return { error: makeErr('HPE_INVALID_CHUNK_SIZE', 'Parse Error: Invalid chunk size') };
            }
            const n = parseInt(hexPart.trim(), 16);
            if (!Number.isSafeInteger(n) || n < 0) return { error: makeErr('HPE_INVALID_CHUNK_SIZE', 'Parse Error: Invalid chunk size') };
            chunkSize = n;
            chunkState = n === 0 ? 'trailers' : 'data';
          } else if (chunkState === 'data') {
            if (chunkBuf.byteLength < chunkSize) break;
            msg._pushChunk(chunkBuf.subarray(0, chunkSize));
            chunkBuf = chunkBuf.subarray(chunkSize);
            chunkState = 'crlf';
          } else if (chunkState === 'crlf') {
            if (chunkBuf.byteLength < 2) break;
            if (chunkBuf[0] !== 0x0d || chunkBuf[1] !== 0x0a) {
              return { error: makeErr('HPE_INVALID_CHUNK_SIZE', 'Parse Error: Expected CRLF after chunk data') };
            }
            chunkBuf = chunkBuf.subarray(2);
            chunkState = 'size';
          } else if (chunkState === 'trailers') {
            if (chunkBuf.byteLength >= 2 && chunkBuf[0] === 0x0d && chunkBuf[1] === 0x0a) {
              chunkBuf = chunkBuf.subarray(2);
              return finish();
            }
            const endIdx = chunkBuf.indexOf('\r\n\r\n');
            if (endIdx === -1) {
              const bareLf = chunkBuf.indexOf(0x0a);
              if (bareLf !== -1 && (bareLf === 0 || chunkBuf[bareLf - 1] !== 0x0d)) {
                return { error: makeErr('HPE_LF_EXPECTED', 'Parse Error: Expected LF after CR') };
              }
              break;
            }
            const trailerText = chunkBuf.subarray(0, endIdx).toString('latin1');
            chunkBuf = chunkBuf.subarray(endIdx + 4);
            const parsed = parseHeaderLines(trailerText.split('\r\n'));
            if (!parsed) {
              return { error: makeErr('HPE_INVALID_HEADER_TOKEN', 'Parse Error: Invalid trailer header') };
            }
            if (parsed.error) {
              return { error: parsed.error };
            }
            msg.trailers = parsed.headers;
            msg._trailersDistinct = null;
            msg.rawTrailers = parsed.rawHeaders;
            return finish();
          }
        }
        return Buffer.alloc(0);
      },
      eof() {
        if (chunkState === 'done') return;
        if (mode === 'eof') {
          finish();
        } else {
          if (!msg.aborted) {
            msg.aborted = true;
            msg.emit('aborted');
          }
          if (!msg._closeEmitted) {
            msg._closeEmitted = true;
            msg.destroyed = true;
            msg.closed = true;
            msg.emit('close');
          }
        }
      },
      isDone() { return chunkState === 'done'; },
    };
  }

  const kConnectionsCheckingInterval = Symbol.for('http.server.connectionsCheckingInterval');

  // ---- HttpServer extends net.Server ----
  function parseHttpServerArgs(options, requestListener) {
    let opts = {};
    let listener = requestListener;
    if (typeof options === 'function') {
      listener = options;
    } else if (options !== undefined && options !== null) {
      if (typeof options !== 'object') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${fmtHttpReceived(options)}`, TypeError);
      }
      opts = options;
    }
    const validateNonNegInt = (val, name) => {
      if (val === undefined) return;
      if (typeof val !== 'number') throw makeErr('ERR_INVALID_ARG_TYPE', `The "options.${name}" property must be of type number.${fmtHttpReceived(val)}`, TypeError);
      if (!Number.isInteger(val) || val < 0) throw makeErr('ERR_OUT_OF_RANGE', `The value of "options.${name}" is out of range. Received ${val}`, RangeError);
    };
    validateNonNegInt(opts.keepAliveTimeout, 'keepAliveTimeout');
    validateNonNegInt(opts.headersTimeout, 'headersTimeout');
    validateNonNegInt(opts.requestTimeout, 'requestTimeout');
    validateNonNegInt(opts.maxRequestsPerSocket, 'maxRequestsPerSocket');
    validateNonNegInt(opts.connectionsCheckingInterval, 'connectionsCheckingInterval');
    return { opts, listener };
  }

  class HttpServerImpl extends net.Server {
    constructor(options, requestListener) {
      const { opts, listener } = parseHttpServerArgs(options, requestListener);
      super(Object.assign({ noDelay: opts.noDelay !== undefined ? Boolean(opts.noDelay) : true }, opts));
      this._initHttpServer(opts, listener);
    }

    _initHttpServer(opts, listener) {
      this.noDelay = opts.noDelay !== undefined ? Boolean(opts.noDelay) : true;
      if (opts.captureRejections !== undefined) this._captureRejections = Boolean(opts.captureRejections);
      this.maxHeadersCount = null;
      this.maxHeaderSize = typeof opts.maxHeaderSize === 'number' ? opts.maxHeaderSize : httpMod.maxHeaderSize;
      this.timeout = 0;
      this.keepAliveTimeout = opts.keepAliveTimeout !== undefined ? opts.keepAliveTimeout : 5000;
      this.keepAliveTimeoutBuffer = opts.keepAliveTimeoutBuffer !== undefined ? opts.keepAliveTimeoutBuffer : 1000;
      this.requestTimeout = opts.requestTimeout !== undefined ? opts.requestTimeout : 300000;
      this.headersTimeout = opts.headersTimeout !== undefined
        ? opts.headersTimeout
        : (this.requestTimeout > 0 ? Math.min(60000, this.requestTimeout) : 60000);
      if (this.headersTimeout > 0 && this.requestTimeout > 0 && this.headersTimeout > this.requestTimeout) {
        throw makeErr('ERR_OUT_OF_RANGE', `The value of "options.headersTimeout" is out of range. It must be <= ${this.requestTimeout}. Received ${this.headersTimeout}`, RangeError);
      }
      this.maxRequestsPerSocket = opts.maxRequestsPerSocket !== undefined ? opts.maxRequestsPerSocket : 0;
      this.requireHostHeader = opts.requireHostHeader !== false;
      this.joinDuplicateHeaders = Boolean(opts.joinDuplicateHeaders);
      this.optimizeEmptyRequests = Boolean(opts.optimizeEmptyRequests);
      this._highWaterMark = opts.highWaterMark;
      this._uniqueHeaders = Array.isArray(opts.uniqueHeaders)
        ? new Set(opts.uniqueHeaders.map((h) => String(h).toLowerCase()))
        : null;
      this[kConnectionsCheckingInterval] = { _destroyed: false };
      if (!builtins._httpPlainServerPorts) builtins._httpPlainServerPorts = new Set();
      this.on('listening', () => {
        if (this[kConnectionsCheckingInterval]) this[kConnectionsCheckingInterval]._destroyed = true;
        this[kConnectionsCheckingInterval] = { _destroyed: false };
        if (!this._isHttpsServer) {
          const addr = typeof this.address === 'function' ? this.address() : null;
          if (addr && addr.port) {
            this._plainHttpPort = addr.port;
            builtins._httpPlainServerPorts.add(addr.port);
          }
        }
      });
      this.on('close', () => {
        if (this._plainHttpPort && builtins._httpPlainServerPorts) {
          builtins._httpPlainServerPorts.delete(this._plainHttpPort);
          this._plainHttpPort = 0;
        }
      });
      this._idleSockets = new Set();
      this._allSockets = new Set();
      this._unrefed = false;
      this.httpAllowHalfOpen = false;
      this._rejectNonStandardBodyWrites = Boolean(opts.rejectNonStandardBodyWrites);
      this._IncomingMessage = opts.IncomingMessage || IncomingMessage;
      this._ServerResponse = opts.ServerResponse || ServerResponse;
      if (typeof listener === 'function') this.on('request', listener);
      this.on('connection', (sock) => this._handleConnection(sock));
    }

    unref() {
      this._unrefed = true;
      for (const s of this._idleSockets) {
        if (s && typeof s.unref === 'function') s.unref();
      }
      return super.unref();
    }

    ref() {
      this._unrefed = false;
      for (const s of this._idleSockets) {
        if (s && typeof s.ref === 'function') s.ref();
      }
      return super.ref();
    }

    setTimeout(msecs, cb) {
      this.timeout = msecs;
      if (typeof cb === 'function') this.on('timeout', cb);
      return this;
    }

    closeIdleConnections() {
      for (const s of Array.from(this._idleSockets)) s.destroy();
      this._idleSockets.clear();
    }

    closeAllConnections() {
      for (const s of Array.from(this._allSockets)) s.destroy();
      this._allSockets.clear();
      this._idleSockets.clear();
    }

    close(cb) {
      if (this[kConnectionsCheckingInterval]) this[kConnectionsCheckingInterval]._destroyed = true;
      this.closeIdleConnections();
      return super.close(cb);
    }

    [Symbol.for('nodejs.rejection')](err, event, req, res) {
      if (event === 'request' && res) {
        if (!res.headersSent && !res.writableEnded) {
          for (const k of res.getHeaderNames()) res.removeHeader(k);
          res.statusCode = 500;
          res.statusMessage = undefined;
          res.end('Internal Server Error');
        } else if (res.socket && !res.socket.destroyed) {
          res.socket.destroy();
        }
        return;
      }
      this.emit('error', err);
    }

    _handleConnection(socket) {
      this._allSockets.add(socket);
      this._idleSockets.add(socket);
      let rawBuf = EMPTY_BUF;
      let rawOff = 0;
      let activeDecoder = null;
      let activeReq = null;
      let activeRes = null;
      const responseQueue = [];
      let responsePending = false;
      let inProcessBuffer = false;
      let waitingDrain = false;
      let detached = false;
      let keepAliveAfter = true;
      let socketReqCount = 0;
      let idleTimer = null;
      let headersTimer = null;
      let requestTimer = null;

      const clearTimers = () => {
        if (idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
        if (headersTimer) { clearTimeout(headersTimer); headersTimer = null; }
        if (requestTimer) { clearTimeout(requestTimer); requestTimer = null; }
      };
      const armHeadersTimer = () => {
        if (headersTimer || this.headersTimeout <= 0 || socket.destroyed || detached) return;
        headersTimer = setTimeout(() => {
          headersTimer = null;
          if (!responsePending && !socket.destroyed && !detached) {
            socket.end('HTTP/1.1 408 Request Timeout\r\nConnection: close\r\n\r\n');
            socket.destroy();
          }
        }, this.headersTimeout);
        if (headersTimer && typeof headersTimer.unref === 'function') headersTimer.unref();
      };
      const armRequestTimer = () => {
        if (requestTimer) { clearTimeout(requestTimer); requestTimer = null; }
        if (this.requestTimeout > 0 && !socket.destroyed && !detached) {
          requestTimer = setTimeout(() => {
            requestTimer = null;
            if (responsePending && !socket.destroyed && !detached) {
              if (activeRes && !activeRes.headersSent) {
                socket.end('HTTP/1.1 408 Request Timeout\r\nConnection: close\r\n\r\n');
              }
              socket.destroy();
            }
          }, this.requestTimeout);
          if (requestTimer && typeof requestTimer.unref === 'function') requestTimer.unref();
        }
      };
      const armKeepAliveTimer = () => {
        if (idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
        if (this.keepAliveTimeout > 0 && !socket.destroyed && !detached) {
          idleTimer = setTimeout(() => {
            idleTimer = null;
            if (this._idleSockets.has(socket) && !responsePending && !socket.destroyed) {
              socket.destroy();
            }
          }, this.keepAliveTimeout);
          if (idleTimer && typeof idleTimer.unref === 'function') idleTimer.unref();
        }
      };

      if (this.timeout > 0 && typeof socket.setTimeout === 'function') {
        socket.setTimeout(this.timeout, () => {
          const reqHandled = activeReq && activeReq.emit('timeout', socket);
          const resHandled = activeRes && activeRes.emit('timeout', socket);
          const srvHandled = this.emit('timeout', socket);
          if (!reqHandled && !resHandled && !srvHandled && !socket.destroyed) {
            socket.destroy();
          }
        });
      }

      const onResponseFinished = (req, res) => {
        res._onFinished = null;
        if (requestTimer) { clearTimeout(requestTimer); requestTimer = null; }
        const perf = globalThis.performance;
        if (perf && typeof perf._recordEntry === 'function' && (typeof perf._hasObserversFor !== 'function' || perf._hasObserversFor('http'))) {
          const st = req._perfStart || 0;
          const now = typeof perf.now === 'function' ? perf.now() : st;
          perf._recordEntry({
            name: 'HttpRequest',
            entryType: 'http',
            startTime: st,
            duration: Math.max(0, now - st),
            detail: {
              req: { method: req.method || 'GET', url: req.url || '/', headers: req.headers || {} },
              res: { statusCode: res.statusCode, statusMessage: res.statusMessage || STATUS_CODES[res.statusCode] || '', headers: res.getHeaders() },
            },
          });
        }
        responsePending = false;
        activeReq = null;
        activeRes = null;
        if (req && !req._flowing && !req.readableEnded && !req.destroyed && req._ended && req.listenerCount('readable') === 0) {
          req.resume();
        }
        keepAliveAfter = res.shouldKeepAlive;
        if (responseQueue.length > 0 && keepAliveAfter && !socket.destroyed) {
          const nextItem = responseQueue.shift();
          activeReq = nextItem.req;
          activeRes = nextItem.res;
          responsePending = true;
          keepAliveAfter = nextItem.res.shouldKeepAlive;
          const wasQueuedFinished = nextItem.res._queuedFinished;
          nextItem.res._flushQueued(socket);
          if (!wasQueuedFinished && responsePending) armRequestTimer();
          return;
        }
        if (!keepAliveAfter || !this.listening) {
          if (this.listening && rawBuf.byteLength > rawOff && this.maxRequestsPerSocket > 0 && socketReqCount >= this.maxRequestsPerSocket) {
            queueMicrotask(processBuffer);
          } else {
            socket.end();
            if (!this.listening) {
              if (socket._writableFinished) {
                if (!socket.destroyed) socket.destroy();
              } else {
                socket.once('finish', () => { if (!socket.destroyed) socket.destroy(); });
              }
            }
          }
        } else if (rawBuf.byteLength > rawOff) {
          if (socket._writeQueue && socket._writeQueue.length > 0 && (socket._writeQueueBytes || 0) >= 262144 && !socket.destroyed) {
            if (!waitingDrain) {
              waitingDrain = true;
              socket._needDrain = true;
              socket.once('drain', () => {
                waitingDrain = false;
                processBuffer();
              });
            }
          } else if (!inProcessBuffer) {
            queueMicrotask(processBuffer);
          }
        } else if (!inProcessBuffer) {
          this._idleSockets.add(socket);
          if (this._unrefed && typeof socket.unref === 'function') socket.unref();
          armKeepAliveTimer();
        }
      
      };

      const onClose = () => {
        clearTimers();
        this._allSockets.delete(socket);
        this._idleSockets.delete(socket);
        if (activeDecoder) activeDecoder.eof();
        if (activeReq && activeRes && !activeRes.writableFinished && !activeReq.aborted) {
          activeReq.aborted = true;
          activeReq._abortSignal();
          activeReq.emit('aborted');
          if (activeReq.listenerCount('error') > 0) {
            activeReq.emit('error', makeErr('ECONNRESET', 'aborted'));
          }
          if (!activeReq._closeEmitted) {
            activeReq._closeEmitted = true;
            activeReq.emit('close');
          }
          if (!activeRes._closeEmitted) {
            activeRes._closeEmitted = true;
            activeRes.closed = true;
            activeRes.emit('close');
          }
        } else if (activeReq && !activeReq._closeEmitted) {
          activeReq._abortSignal();
        }
        if (activeRes && !activeRes._closeEmitted && !activeRes.writableFinished) {
          activeRes._closeEmitted = true;
          activeRes.closed = true;
          activeRes.emit('close');
        }
        activeReq = null;
        activeRes = null;
        responseQueue.length = 0;
      };
      socket.on('close', onClose);
      socket.on('end', () => {
        if (activeDecoder) activeDecoder.eof();
        if (!this.httpAllowHalfOpen && !detached && !socket.destroyed && !socket.writableEnded) {
          socket.end();
        }
      });
      let emittingClientErrorOnSock = false;
      let failed = false;
      // Whether the last word on this connection is out. Whatever still comes in is read, so that the client gets to see
      // that word, but nobody looks at it: an answer to it would fail, and the failure would ask for the next answer.
      let refused = false;
      socket.on('error', (err) => {
        if (!emittingClientErrorOnSock && !detached && !failed && socket.listenerCount('error') <= 1) {
          failed = true;
          handleClientError(err);
        }
      });

      const handleClientError = (err) => {
        if (this.listenerCount('clientError') > 0) {
          this.emit('clientError', err, socket);
        } else if (!socket.destroyed && !refused) {
          refused = true;
          if (err && err.code === 'HPE_HEADER_OVERFLOW') {
            socket.end('HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n');
            if (socket.listenerCount('error') > 1) {
              emittingClientErrorOnSock = true;
              try { socket.emit('error', err); } finally { emittingClientErrorOnSock = false; }
            }
          } else {
            socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n', () => {
              if (!socket.destroyed) socket.destroy();
            });
            if (err && socket.listenerCount('error') > 1) {
              emittingClientErrorOnSock = true;
              try { socket.emit('error', err); } finally { emittingClientErrorOnSock = false; }
            }
          }
        }
      };

      const processBuffer = () => {
        if (detached || socket.destroyed || waitingDrain || inProcessBuffer) return;
        if (refused) {
          rawBuf = EMPTY_BUF;
          return;
        }
        inProcessBuffer = true;
        try {
        while (!detached && !socket.destroyed && !waitingDrain) {
          if (activeDecoder) {
            if (rawBuf.byteLength === 0) break;
            const res = activeDecoder.feed(rawBuf);
            if (res && res.error) {
              activeDecoder = null;
              handleClientError(res.error);
              return;
            }
            rawBuf = res;
            if (!activeDecoder.isDone()) break;
            activeDecoder = null;
            if (responsePending) {
            if (!activeDecoder && rawBuf.byteLength > rawOff) {
              if (rawOff > 0) { rawBuf = rawBuf.subarray(rawOff); rawOff = 0; }
              while (rawBuf.byteLength >= 2 && rawBuf[0] === 0x0d && rawBuf[1] === 0x0a) {
                rawBuf = rawBuf.byteLength === 2 ? EMPTY_BUF : rawBuf.subarray(2);
              }
              if (rawBuf.byteLength === 0) break;
              const firstByte = rawBuf[0];
              if (firstByte < 0x41 || firstByte > 0x5a) {
                if (firstByte !== 0x0d || rawBuf.byteLength > 1) {
                  const pkt = rawBuf;
                  rawBuf = EMPTY_BUF;
                  const badErr = makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid method encountered');
                  badErr.bytesParsed = 0;
                  badErr.rawPacket = pkt;
                  handleClientError(badErr);
                  return;
                }
              }
              const canPipelineNow = !activeDecoder && keepAliveAfter && this.maxRequestsPerSocket <= 0 &&
                responseQueue.length < 64 && rawBuf.byteLength > 0 && rawBuf.indexOf(CRLF2_BUF) !== -1;
              if (canPipelineNow) continue;
              const nlIdx = rawBuf.indexOf(0x0a);
              if (nlIdx !== -1) {
                const peekLine = rawBuf.toString('latin1', 0, nlIdx).replace(/\r$/, '');
                const peekParts = peekLine.split(' ');
                if (peekParts.length !== 3 || !peekParts[2].startsWith('HTTP/')) {
                  handleClientError(makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid HTTP request line'));
                  return;
                }
              }
            }
            break;
          } // Wait until current response completes before next pipelined req
            continue;
          }

          if (responsePending) {
            while (rawBuf.byteLength - rawOff >= 2 && rawBuf[rawOff] === 0x0d && rawBuf[rawOff + 1] === 0x0a) {
              rawOff += 2;
            }
            if (rawOff >= rawBuf.byteLength) {
              rawBuf = EMPTY_BUF;
              rawOff = 0;
              break;
            }
            const canPipeline = !activeDecoder && keepAliveAfter && this.maxRequestsPerSocket <= 0 &&
              responseQueue.length < 64 && rawBuf.indexOf(CRLF2_BUF, rawOff) !== -1;
            if (!canPipeline) {
              if (!activeDecoder) {
                const firstByte = rawBuf[rawOff];
                if (firstByte < 0x41 || firstByte > 0x5a) {
                  if (firstByte !== 0x0d || (rawBuf.byteLength - rawOff) > 1) {
                    const pkt = rawOff > 0 ? rawBuf.subarray(rawOff) : rawBuf;
                    rawBuf = EMPTY_BUF;
                    rawOff = 0;
                    const badErr = makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid method encountered');
                    badErr.bytesParsed = 0;
                    badErr.rawPacket = pkt;
                    handleClientError(badErr);
                    return;
                  }
                }
                const nlIdx = rawBuf.indexOf(0x0a, rawOff);
                if (nlIdx !== -1) {
                  const endPeek = (nlIdx > rawOff && rawBuf[nlIdx - 1] === 0x0d) ? nlIdx - 1 : nlIdx;
                  const peekLine = rawBuf.toString('latin1', rawOff, endPeek);
                  const sp1 = peekLine.indexOf(' ');
                  const sp2 = sp1 !== -1 ? peekLine.indexOf(' ', sp1 + 1) : -1;
                  if (sp1 <= 0 || sp2 === -1 || peekLine.indexOf(' ', sp2 + 1) !== -1 || !peekLine.startsWith('HTTP/', sp2 + 1)) {
                    handleClientError(makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid HTTP request line'));
                    return;
                  }
                }
              }
              break;
            }
          }
          // RFC 7230 §3.5: ignore empty leading CRLF lines before request-line
          if (rawOff > 0 && rawOff >= rawBuf.byteLength) {
            rawBuf = EMPTY_BUF;
            rawOff = 0;
          }
          while (rawBuf.byteLength - rawOff >= 2 && rawBuf[rawOff] === 0x0d && rawBuf[rawOff + 1] === 0x0a) {
            rawOff += 2;
          }
          if (rawOff >= rawBuf.byteLength) {
            rawBuf = EMPTY_BUF;
            rawOff = 0;
            break;
          }
          if (rawBuf.byteLength - rawOff >= 24 && rawBuf[rawOff] === 0x50 && rawBuf[rawOff + 1] === 0x52 && rawBuf[rawOff + 2] === 0x49 && rawBuf[rawOff + 3] === 0x20 && rawBuf.toString('latin1', rawOff, rawOff + 24) === 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n') {
            const h2Err = makeErr('HPE_PAUSED_H2_UPGRADE', 'Parse Error: Pause on PRI/Upgrade');
            h2Err.bytesParsed = 24;
            h2Err.rawPacket = rawOff > 0 ? rawBuf.subarray(rawOff) : rawBuf;
            rawBuf = EMPTY_BUF;
            rawOff = 0;
            handleClientError(h2Err);
            return;
          }
          const headEnd = rawBuf.indexOf(CRLF2_BUF, rawOff);
          const headerLen = headEnd === -1 ? (rawBuf.byteLength - rawOff) : (headEnd - rawOff);
          if (headerLen > this.maxHeaderSize) {
            rawBuf = EMPTY_BUF;
            rawOff = 0;
            handleClientError(makeErr('HPE_HEADER_OVERFLOW', 'Parse Error: Header overflow'));
            return;
          }
          if (headEnd === -1) {
            if (rawOff > 0) {
              rawBuf = rawBuf.subarray(rawOff);
              rawOff = 0;
            }
            if (rawBuf.byteLength > 0) {
              const firstByte = rawBuf[0];
              if (firstByte < 0x41 || firstByte > 0x5a) {
                if (firstByte !== 0x0d || rawBuf.byteLength > 1) {
                  const pkt = rawBuf;
                  rawBuf = EMPTY_BUF;
                  const badErr = makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid method encountered');
                  badErr.bytesParsed = 0;
                  badErr.rawPacket = pkt;
                  handleClientError(badErr);
                  return;
                }
              }
              const nlIdx = rawBuf.indexOf(0x0a);
              if (nlIdx !== -1) {
                const peekLine = rawBuf.subarray(0, nlIdx).toString('latin1').replace(/\r$/, '');
                const peekParts = peekLine.split(' ');
                if (peekParts.length !== 3 || !peekParts[2].startsWith('HTTP/') || !METHODS.includes(peekParts[0])) {
                  const pkt = rawBuf;
                  rawBuf = EMPTY_BUF;
                  const badErr = makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid method encountered');
                  badErr.bytesParsed = 1;
                  badErr.rawPacket = pkt;
                  handleClientError(badErr);
                  return;
                }
              }
              armHeadersTimer();
            }
            break;
          }

          const headText = rawBuf.toString('latin1', rawOff, headEnd);
          rawOff = headEnd + 4;
          if (rawOff >= rawBuf.byteLength) {
            rawBuf = EMPTY_BUF;
            rawOff = 0;
          }
          const firstNl = headText.indexOf('\r\n');
          const reqLine = firstNl === -1 ? headText : headText.slice(0, firstNl);
          if (reqLine.indexOf('\r') !== -1 || reqLine.indexOf('\n') !== -1) {
            handleClientError(makeErr('HPE_LF_EXPECTED', 'Parse Error: Expected LF after CR'));
            return;
          }
          const sp1 = reqLine.indexOf(' ');
          const sp2 = sp1 !== -1 ? reqLine.indexOf(' ', sp1 + 1) : -1;
          if (sp1 <= 0 || sp2 === -1 || reqLine.indexOf(' ', sp2 + 1) !== -1) {
            handleClientError(makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid HTTP request line'));
            return;
          }
          const method = reqLine.slice(0, sp1);
          const url = reqLine.slice(sp1 + 1, sp2);
          const proto = reqLine.slice(sp2 + 1);
          if (!proto.startsWith('HTTP/')) {
            handleClientError(makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid HTTP request line'));
            return;
          }
          let major = 1;
          let minor = 1;
          if (proto !== 'HTTP/1.1') {
            if (proto === 'HTTP/1.0') {
              major = 1;
              minor = 0;
            } else {
              const verParts = proto.slice(5).split('.');
              major = Number(verParts[0]);
              minor = Number(verParts[1]);
              if (!Number.isInteger(major) || !Number.isInteger(minor)) {
                handleClientError(makeErr('HPE_INVALID_VERSION', 'Parse Error: Invalid HTTP version'));
                return;
              }
            }
          }

          const maxHdrs = this.maxHeadersCount === null ? 2000 : this.maxHeadersCount;
          const parsed = !this.insecureHTTPParser
            ? parseHeaderBlockStrict(headText, firstNl === -1 ? headText.length : firstNl + 2, maxHdrs, this.joinDuplicateHeaders)
            : parseHeaderLines(headText.split('\r\n'), 1, maxHdrs, this.joinDuplicateHeaders, true);
          if (!parsed) {
            handleClientError(makeErr('HPE_INVALID_HEADER_TOKEN', 'Parse Error: Invalid header'));
            return;
          }
          if (parsed.error) {
            handleClientError(parsed.error);
            return;
          }
          if (this.requireHostHeader && major === 1 && minor >= 1 && parsed.headers.host === undefined && !parsed.headers.upgrade && method !== 'CONNECT') {
            socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
            return;
          }
          if (parsed.dupCL) {
            handleClientError(makeErr('HPE_UNEXPECTED_CONTENT_LENGTH', 'Parse Error: Unexpected Content-Length'));
            return;
          }
          if (parsed.headers['transfer-encoding'] !== undefined && parsed.headers['content-length'] !== undefined) {
            handleClientError(makeErr('HPE_INVALID_TRANSFER_ENCODING', 'Parse Error: Invalid Transfer-Encoding'));
            return;
          }
          if (parsed.headers['transfer-encoding'] !== undefined) {
            const rawTeVals = parsed.teVals || [parsed.headers['transfer-encoding']];
            const teTokens = [];
            for (let ti = 0; ti < rawTeVals.length; ti++) {
              const parts = String(rawTeVals[ti]).split(',');
              for (let pi = 0; pi < parts.length; pi++) {
                const tok = parts[pi].trim().toLowerCase();
                if (!tok) continue;
                teTokens.push(tok);
              }
            }
            const validTe = new Set(['chunked', 'compress', 'deflate', 'gzip', 'identity', 'x-compress', 'x-gzip']);
            const chunkedIdx = teTokens.indexOf('chunked');
            const badTe = teTokens.length === 0 ||
              teTokens.some((t) => !validTe.has(t)) ||
              (chunkedIdx !== -1 && chunkedIdx !== teTokens.length - 1) ||
              (chunkedIdx !== -1 && teTokens.indexOf('chunked', chunkedIdx + 1) !== -1);
            if (badTe) {
              handleClientError(makeErr('HPE_INVALID_TRANSFER_ENCODING', 'Parse Error: Invalid Transfer-Encoding'));
              return;
            }
          }

          if (this._idleSockets.delete(socket)) {
            if (typeof socket.ref === 'function') socket.ref();
          }
          if (idleTimer || headersTimer || requestTimer) clearTimers();
          socketReqCount++;
          if (this.maxRequestsPerSocket > 0 && socketReqCount > this.maxRequestsPerSocket) {
            const dropReq = new this._IncomingMessage(socket);
            dropReq.method = method;
            dropReq.url = url;
            dropReq.headers = parsed.headers;
            this.emit('dropRequest', dropReq, socket);
            refused = true;
            rawBuf = EMPTY_BUF;
            socket.end('HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\n\r\n');
            return;
          }
          const req = new this._IncomingMessage(socket);
          const perf = globalThis.performance;
          req._perfStart = (perf && typeof perf.now === 'function' && (typeof perf._hasObserversFor !== 'function' || perf._hasObserversFor('http'))) ? perf.now() : 0;
          if (this._highWaterMark !== undefined) req.readableHighWaterMark = this._highWaterMark;
          req.method = method;
          req.url = url;
          req.httpVersionMajor = major;
          req.httpVersionMinor = minor;
          req.httpVersion = `${major}.${minor}`;
          req.headers = parsed.headers;
          req._headersDistinct = null;
          req.rawHeaders = parsed.rawHeaders;

          const isUpgrade = Boolean(req.headers.upgrade) || method === 'CONNECT';
          if (method === 'CONNECT' && this.listenerCount('connect') > 0) {
            req.upgrade = true;
            detached = true;
            const head = rawOff > 0 ? rawBuf.subarray(rawOff) : rawBuf;
            rawBuf = Buffer.alloc(0);
            rawOff = 0;
            socket.removeListener('data', onData);
            this.emit('connect', req, socket, head);
            return;
          }
          if (req.headers.upgrade && /(\b|^)upgrade(\b|$)/i.test(String(req.headers.connection || '')) && this.listenerCount('upgrade') > 0) {
            req.upgrade = true;
            detached = true;
            const head = rawOff > 0 ? rawBuf.subarray(rawOff) : rawBuf;
            rawBuf = Buffer.alloc(0);
            rawOff = 0;
            socket.removeListener('data', onData);
            this.emit('upgrade', req, socket, head);
            return;
          }
          if (this.requireHostHeader && major === 1 && minor >= 1 && parsed.headers.host === undefined && method !== 'CONNECT') {
            refused = true;
            socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
            return;
          }

          const res = new this._ServerResponse(req);
          req._serverRes = res;
          res._server = this;
          res._rejectNonStandardBodyWrites = this._rejectNonStandardBodyWrites;
          if (this._uniqueHeaders) res._uniqueHeaders = this._uniqueHeaders;
          if (this.maxRequestsPerSocket > 0 && socketReqCount >= this.maxRequestsPerSocket) {
            res.shouldKeepAlive = false;
          }
          if (responsePending) {
            res._queued = true;
            responseQueue.push({ req, res });
          } else {
            activeReq = req;
            activeRes = res;
            responsePending = true;
            keepAliveAfter = res.shouldKeepAlive;
          }

          let mode = 'none';
          let cl = 0;
          const rawTe = req.headers['transfer-encoding'];
          if (rawTe !== undefined && /chunked/i.test(String(rawTe))) {
            mode = 'chunked';
          } else if (req.headers['content-length'] !== undefined) {
            const n = Number(req.headers['content-length']);
            if (!Number.isInteger(n) || n < 0) {
              handleClientError(makeErr('HPE_INVALID_CONTENT_LENGTH', 'Parse Error: Invalid Content-Length'));
              return;
            }
            mode = n > 0 ? 'length' : 'none';
            cl = n;
          }

          res._onFinished = onResponseFinished;

          let deferredBodyErr = null;
          let deferEmptyEnd = false;
          if (mode === 'none') {
            activeDecoder = null;
            if (
              this.optimizeEmptyRequests &&
              !Object.prototype.hasOwnProperty.call(req.headers, 'content-length') &&
              !Object.prototype.hasOwnProperty.call(req.headers, 'transfer-encoding')
            ) {
              req._dumped = true;
              req._readableEnded = true;
              req._destroyed = true;
              req.complete = true;
            } else {
              deferEmptyEnd = true;
            }
          } else {
            if (rawOff > 0) { rawBuf = rawOff >= rawBuf.byteLength ? EMPTY_BUF : rawBuf.subarray(rawOff); rawOff = 0; }
            const dec = createBodyDecoder(mode, cl, req, null);
            activeDecoder = dec;
            if (rawBuf.byteLength > 0) {
              const rem = dec.feed(rawBuf);
              if (rem && rem.error) {
                activeDecoder = null;
                rawBuf = EMPTY_BUF;
                deferredBodyErr = rem.error;
              } else {
                rawBuf = rem;
                if (dec.isDone()) activeDecoder = null;
              }
            }
          }

          const rawExpect = req.headers.expect;
          if (rawExpect !== undefined) {
            const expectHdr = String(rawExpect).toLowerCase();
            if (expectHdr === '100-continue') {
              if (this.listenerCount('checkContinue') > 0) {
                this.emit('checkContinue', req, res);
              } else {
                res.writeContinue();
                this.emit('request', req, res);
              }
            } else if (expectHdr && this.listenerCount('checkExpectation') > 0) {
              this.emit('checkExpectation', req, res);
            } else if (expectHdr) {
              res.writeHead(417);
              res.end();
            } else {
              this.emit('request', req, res);
            }
          } else {
            this.emit('request', req, res);
          }

          if (deferEmptyEnd) {
            req._pushChunk(null);
          }

          if (deferredBodyErr) {
            handleClientError(deferredBodyErr);
            return;
          }

          if (responsePending) {
            if (!requestTimer && activeRes === res) armRequestTimer();
            while (rawBuf.byteLength - rawOff >= 2 && rawBuf[rawOff] === 0x0d && rawBuf[rawOff + 1] === 0x0a) {
              rawOff += 2;
            }
            if (rawOff >= rawBuf.byteLength) {
              rawBuf = EMPTY_BUF;
              rawOff = 0;
              break;
            }
            const canPipeline = !activeDecoder && keepAliveAfter && this.maxRequestsPerSocket <= 0 &&
              responseQueue.length < 64 && rawBuf.indexOf(CRLF2_BUF, rawOff) !== -1;
            if (!canPipeline) {
              if (!activeDecoder) {
                const firstByte = rawBuf[rawOff];
                if (firstByte < 0x41 || firstByte > 0x5a) {
                  if (firstByte !== 0x0d || (rawBuf.byteLength - rawOff) > 1) {
                    const pkt = rawOff > 0 ? rawBuf.subarray(rawOff) : rawBuf;
                    rawBuf = EMPTY_BUF;
                    rawOff = 0;
                    const badErr = makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid method encountered');
                    badErr.bytesParsed = 0;
                    badErr.rawPacket = pkt;
                    handleClientError(badErr);
                    return;
                  }
                }
                const nlIdx = rawBuf.indexOf(0x0a, rawOff);
                if (nlIdx !== -1) {
                  const endPeek = (nlIdx > rawOff && rawBuf[nlIdx - 1] === 0x0d) ? nlIdx - 1 : nlIdx;
                  const peekLine = rawBuf.toString('latin1', rawOff, endPeek);
                  const sp1 = peekLine.indexOf(' ');
                  const sp2 = sp1 !== -1 ? peekLine.indexOf(' ', sp1 + 1) : -1;
                  if (sp1 <= 0 || sp2 === -1 || peekLine.indexOf(' ', sp2 + 1) !== -1 || !peekLine.startsWith('HTTP/', sp2 + 1)) {
                    handleClientError(makeErr('HPE_INVALID_METHOD', 'Parse Error: Invalid HTTP request line'));
                    return;
                  }
                }
              }
              break;
            }
          }
        }
        } finally {
          if (rawOff > 0) { rawBuf = rawOff >= rawBuf.byteLength ? EMPTY_BUF : rawBuf.subarray(rawOff); rawOff = 0; }
          inProcessBuffer = false;
          if (!detached && !socket.destroyed && !responsePending && !activeDecoder && !waitingDrain && rawBuf.byteLength === 0 && keepAliveAfter && this.listening) {
            this._idleSockets.add(socket);
            if (this._unrefed && typeof socket.unref === 'function') socket.unref();
            armKeepAliveTimer();
          }
        }
      };

      const onData = (chunk) => {
        if (detached) return;
        const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        rawBuf = rawBuf.byteLength === 0 ? b : Buffer.concat([rawBuf, b]);
        processBuffer();
      };
      socket.on('data', onData);
    }
  }

  function HttpServer(options, requestListener) {
    if (!new.target && this && this instanceof HttpServerImpl) {
      const { opts, listener } = parseHttpServerArgs(options, requestListener);
      net.Server.call(this, Object.assign({ noDelay: opts.noDelay !== undefined ? Boolean(opts.noDelay) : true }, opts));
      this._initHttpServer(opts, listener);
      return this;
    }
    return Reflect.construct(HttpServerImpl, [options, requestListener], new.target || HttpServer);
  }
  HttpServer.prototype = HttpServerImpl.prototype;
  Object.setPrototypeOf(HttpServer, HttpServerImpl);

  // ---- Agent ----
  function validateAgentPositiveNumber(val, name) {
    if (val === undefined) return;
    if (typeof val !== 'number') {
      const e = new TypeError(`The "${name}" argument must be of type number. Received type ${typeof val} (${typeof val === 'string' ? `'${val}'` : String(val)})`);
      e.code = 'ERR_INVALID_ARG_TYPE';
      throw e;
    }
    if (Number.isNaN(val) || val <= 0) {
      const e = new RangeError(`The value of "${name}" is out of range. It must be > 0. Received ${val}`);
      e.code = 'ERR_OUT_OF_RANGE';
      throw e;
    }
  }
  function parseAndValidateProxyUrl(raw, asConfigError) {
    const failProxy = () => {
      if (asConfigError) {
        throw makeErr('ERR_PROXY_INVALID_CONFIG', `Invalid proxy URL: ${raw}`, TypeError);
      }
      throw makeErr('ERR_INVALID_URL', `Invalid URL: ${raw}`, TypeError);
    };
    if (typeof raw !== 'string' || raw.length === 0) return null;
    if (/[\r\n]/.test(raw)) failProxy();
    const schemeMatch = /^(https?):\/\/(.*)$/i.exec(raw);
    if (!schemeMatch) failProxy();
    const rest = schemeMatch[2];
    const slashIdx = rest.indexOf('/');
    const authAndHost = slashIdx >= 0 ? rest.slice(0, slashIdx) : rest;
    const atIdx = authAndHost.lastIndexOf('@');
    const hostPort = atIdx >= 0 ? authAndHost.slice(atIdx + 1) : authAndHost;
    if (!hostPort || hostPort.startsWith(':')) failProxy();
    if (!hostPort.startsWith('[')) {
      const colons = hostPort.split(':');
      if (colons.length > 2) failProxy();
      if (colons.length === 2 && !/^\d+$/.test(colons[1])) failProxy();
      const h = colons[0];
      if (/^\d+\.\d+\.\d+\.\d+$/.test(h)) {
        if (h.split('.').some((o) => Number(o) > 255)) failProxy();
      }
    }
    let u;
    try {
      u = new URL(raw);
    } catch {
      failProxy();
    }
    if (!u || !u.hostname || (u.protocol !== 'http:' && u.protocol !== 'https:')) failProxy();
    let auth = null;
    if (u.username || u.password) {
      let user = u.username || '';
      let pass = u.password || '';
      try { user = decodeURIComponent(user); } catch {}
      try { pass = decodeURIComponent(pass); } catch {}
      if (/[\r\n]/.test(user) || /[\r\n]/.test(pass)) failProxy();
      auth = 'Basic ' + Buffer.from(`${user}:${pass}`).toString('base64');
    }
    return {
      url: u,
      protocol: u.protocol,
      hostname: u.hostname.startsWith('[') && u.hostname.endsWith(']') ? u.hostname.slice(1, -1) : u.hostname,
      port: u.port ? Number(u.port) : (u.protocol === 'https:' ? 443 : 80),
      auth,
    };
  }

  function parseIpv4Uint32(str) {
    const parts = String(str).split('.');
    if (parts.length !== 4) return -1;
    let v = 0;
    for (let i = 0; i < 4; i++) {
      if (!/^\d{1,3}$/.test(parts[i])) return -1;
      const n = Number(parts[i]);
      if (n < 0 || n > 255) return -1;
      v = ((v << 8) | n) >>> 0;
    }
    return v;
  }

  function isProxyBypassed(noProxyStr, host, port) {
    if (typeof noProxyStr !== 'string' || !noProxyStr.trim()) return false;
    const h = String(host || '').toLowerCase().replace(/^\[|\]$/g, '');
    const hIp = parseIpv4Uint32(h);
    const p = String(port || '');
    const entries = noProxyStr.split(',');
    for (let i = 0; i < entries.length; i++) {
      let entry = entries[i].trim().toLowerCase();
      if (!entry) continue;
      if (entry === '*') return true;
      let entryHost = entry;
      let entryPort = '';
      if (entry.startsWith('[')) {
        const endBr = entry.indexOf(']');
        if (endBr > 0) {
          entryHost = entry.slice(1, endBr);
          if (entry[endBr + 1] === ':') entryPort = entry.slice(endBr + 2);
        }
      } else {
        const colon = entry.lastIndexOf(':');
        if (colon > 0 && /^\d+$/.test(entry.slice(colon + 1))) {
          entryHost = entry.slice(0, colon);
          entryPort = entry.slice(colon + 1);
        }
      }
      if (entryPort && entryPort !== p) continue;
      if (entryHost.startsWith('*.')) {
        entryHost = entryHost.slice(1);
      }
      if (hIp >= 0) {
        const dashIdx = entryHost.indexOf('-');
        if (dashIdx > 0) {
          const lo = parseIpv4Uint32(entryHost.slice(0, dashIdx));
          const hi = parseIpv4Uint32(entryHost.slice(dashIdx + 1));
          if (lo >= 0 && hi >= 0 && hIp >= lo && hIp <= hi) return true;
        }
        const slashIdx = entryHost.indexOf('/');
        if (slashIdx > 0) {
          const netIp = parseIpv4Uint32(entryHost.slice(0, slashIdx));
          const prefix = Number(entryHost.slice(slashIdx + 1));
          if (netIp >= 0 && Number.isInteger(prefix) && prefix >= 0 && prefix <= 32) {
            const mask = prefix === 0 ? 0 : (0xffffffff << (32 - prefix)) >>> 0;
            if (((hIp & mask) >>> 0) === ((netIp & mask) >>> 0)) return true;
          }
        }
      }
      if (entryHost.startsWith('.')) {
        if (h === entryHost.slice(1) || h.endsWith(entryHost)) return true;
      } else if (h === entryHost || h.endsWith('.' + entryHost)) {
        return true;
      }
    }
    return false;
  }

  function attachAgentRemoveListener(agent, sock, connOpts) {
    if (!sock._homeAgentRemoveListener) {
      sock._homeAgentRemoveListener = () => agent.removeSocket(sock, connOpts);
      sock.once('agentRemove', sock._homeAgentRemoveListener);
    }
  }

  function attachIdleSocketListeners(agent, sock, connOpts, includeTimeoutAndData) {
    if (!sock._homeIdleErrListener) {
      sock._homeIdleErrListener = () => {
        agent.removeSocket(sock, connOpts);
        if (!sock.destroyed) sock.destroy();
      };
      sock.on('error', sock._homeIdleErrListener);
    }
    if (!sock._homeIdleCloseListener) {
      sock._homeIdleCloseListener = () => agent.removeSocket(sock, connOpts);
      sock.once('close', sock._homeIdleCloseListener);
    }
    if (sock.listenerCount('end') === 0 && !sock._homeIdleEndListener) {
      sock._homeIdleEndListener = () => { if (!sock.destroyed) sock.destroy(); };
      sock.once('end', sock._homeIdleEndListener);
    }
    if (includeTimeoutAndData) {
      if (!sock._homeIdleTimeoutListener) {
        sock._homeIdleTimeoutListener = () => {
          agent.removeSocket(sock, connOpts);
          if (!sock.destroyed) sock.destroy();
        };
        sock.on('timeout', sock._homeIdleTimeoutListener);
      }

    }
  }

  class AgentImpl extends EventEmitter {
    constructor(options = {}) {
      super();
      if (options === null || typeof options !== 'object') options = {};
      if (options.proxyEnv !== undefined && options.proxyEnv !== null && typeof options.proxyEnv === 'object') {
        const pe = options.proxyEnv;
        for (const k of ['http_proxy', 'HTTP_PROXY', 'https_proxy', 'HTTPS_PROXY']) {
          if (typeof pe[k] === 'string' && pe[k].length > 0) {
            parseAndValidateProxyUrl(pe[k], true);
          }
        }
        this.proxyEnv = Object.assign({}, pe);
      } else {
        this.proxyEnv = null;
      }
      validateAgentPositiveNumber(options.maxSockets, 'maxSockets');
      validateAgentPositiveNumber(options.maxTotalSockets, 'maxTotalSockets');
      if (options.maxFreeSockets !== undefined) {
        if (typeof options.maxFreeSockets !== 'number') {
          const e = new TypeError(`The "maxFreeSockets" argument must be of type number.`);
          e.code = 'ERR_INVALID_ARG_TYPE';
          throw e;
        }
        if (Number.isNaN(options.maxFreeSockets) || options.maxFreeSockets < 0) {
          const e = new RangeError(`The value of "maxFreeSockets" is out of range.`);
          e.code = 'ERR_OUT_OF_RANGE';
          throw e;
        }
      }
      if (options.scheduling !== undefined && options.scheduling !== 'fifo' && options.scheduling !== 'lifo') {
        const e = new TypeError(`The argument 'scheduling' must be one of: 'fifo', 'lifo'. Received '${options.scheduling}'`);
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
      this.options = Object.assign({}, options);
      this.keepAlive = Boolean(options.keepAlive);
      this.keepAliveMsecs = options.keepAliveMsecs ?? 1000;
      this.agentKeepAliveTimeoutBuffer = (typeof options.agentKeepAliveTimeoutBuffer === 'number' && Number.isFinite(options.agentKeepAliveTimeoutBuffer) && options.agentKeepAliveTimeoutBuffer >= 0) ? options.agentKeepAliveTimeoutBuffer : 1000;
      this.scheduling = options.scheduling || 'lifo';
      this.maxSockets = options.maxSockets ?? Infinity;
      this.maxTotalSockets = options.maxTotalSockets ?? Infinity;
      this.maxFreeSockets = options.maxFreeSockets ?? 256;
      this.sockets = Object.create(null);
      this.freeSockets = Object.create(null);
      this.requests = Object.create(null);
      this.defaultPort = 80;
      this.protocol = 'http:';
    }
    get totalSocketCount() {
      let n = 0;
      for (const list of Object.values(this.sockets)) n += list.length;
      for (const list of Object.values(this.freeSockets)) n += list.length;
      return n;
    }
    _activeSocketCount() {
      let n = 0;
      for (const list of Object.values(this.sockets)) n += list.length;
      return n;
    }
    _popFreeSocket(key) {
      const list = this.freeSockets[key];
      if (!list || list.length === 0) return null;
      while (list.length > 0) {
        const candidate = this.scheduling === 'fifo' ? list.shift() : list.pop();
        if (list.length === 0) delete this.freeSockets[key];
        if (candidate && !candidate.destroyed) return candidate;
      }
      return null;
    }
    _canOpenSocket(key) {
      const perKey = this.sockets[key] ? this.sockets[key].length : 0;
      if (perKey >= this.maxSockets) return false;
      if (this._activeSocketCount() >= this.maxTotalSockets) return false;
      return true;
    }
    _drainQueue(preferKey) {
      const keys = Object.keys(this.requests);
      if (keys.length === 0) return;
      if (preferKey && this.requests[preferKey]) {
        const idx = keys.indexOf(preferKey);
        if (idx > 0) { keys.splice(idx, 1); keys.unshift(preferKey); }
      }
      for (const k of keys) {
        const queue = this.requests[k];
        while (queue && queue.length > 0) {
          const nextReq = queue[0];
          if (nextReq.destroyed) {
            queue.shift();
            if (queue.length === 0) delete this.requests[k];
            continue;
          }
          const freeSock = this._popFreeSocket(k);
          if (freeSock) {
            queue.shift();
            if (queue.length === 0) delete this.requests[k];
            this.reuseSocket(freeSock, nextReq);
            nextReq._attachQueuedSocket(freeSock);
            continue;
          }
          if (!this._canOpenSocket(k)) break;
          // Evict an idle free socket if totalSocketCount would exceed maxTotalSockets
          if (this.totalSocketCount >= this.maxTotalSockets) {
            for (const fk of Object.keys(this.freeSockets)) {
              const evicted = this._popFreeSocket(fk);
              if (evicted) { try { evicted.destroy(); } catch {} break; }
            }
          }
          queue.shift();
          if (queue.length === 0) delete this.requests[k];
          nextReq._fromDrainQueue = true;
          nextReq._openNewSocket();
        }
      }
    }
    getName(options = {}) {
      if (!options || typeof options !== 'object') options = {};
      let name = `${options.host || options.hostname || 'localhost'}:${options.port ? options.port : ''}:`;
      if (options.localAddress) name += options.localAddress;
      if (options.family === 4 || options.family === 6) name += `:${options.family}`;
      if (options.socketPath) name += `:${options.socketPath}`;
      return name;
    }
    createConnection(options, cb) {
      return net.createConnection(options, cb);
    }
    createSocket(req, options, cb) {
      const connOptions = Object.assign({}, options);
      if (this.keepAlive) {
        if (connOptions.keepAlive === undefined) connOptions.keepAlive = true;
        if (connOptions.keepAliveInitialDelay === undefined) connOptions.keepAliveInitialDelay = this.keepAliveMsecs;
      }
      const sock = this.createConnection(connOptions, (err, asyncSock) => {
        if (err) { if (typeof cb === 'function') cb(err); return; }
        if (asyncSock && typeof cb === 'function') cb(null, asyncSock);
      });
      if (sock && typeof sock.on === 'function') {
        if (typeof cb === 'function') cb(null, sock);
      }
      return sock;
    }
    keepSocketAlive(socket) {
      if (socket && typeof socket.setKeepAlive === 'function') socket.setKeepAlive(true, this.keepAliveMsecs);
      if (socket && typeof socket.setTimeout === 'function' && this.options && typeof this.options.timeout === 'number' && this.options.timeout > 0) {
        socket.setTimeout(this.options.timeout);
      }
      if (socket && typeof socket.unref === 'function') socket.unref();
      return true;
    }
    reuseSocket(socket, req) {
      if (socket && socket._homeIdleDataListener) {
        socket.removeListener('data', socket._homeIdleDataListener);
        socket._homeIdleDataListener = null;
      }
      if (socket && typeof socket.ref === 'function') socket.ref();
      if (req) req.reusedSocket = true;
    }
    removeSocket(s, options) {
      const name = (options && options._agentKey) ? options._agentKey : this.getName(options);
      for (const map of [this.sockets, this.freeSockets]) {
        if (map[name]) {
          const idx = map[name].indexOf(s);
          if (idx >= 0) map[name].splice(idx, 1);
          if (map[name].length === 0) delete map[name];
        }
      }
      if (s && s._homeIdleDataListener) {
        s.removeListener('data', s._homeIdleDataListener);
        s._homeIdleDataListener = null;
      }
      if (s && s._homeIdleErrListener) {
        s.removeListener('error', s._homeIdleErrListener);
        s._homeIdleErrListener = null;
      }
      if (s && s._homeIdleTimeoutListener) {
        s.removeListener('timeout', s._homeIdleTimeoutListener);
        s._homeIdleTimeoutListener = null;
      }
      if (s && s._homeAgentRemoveListener) {
        s.removeListener('agentRemove', s._homeAgentRemoveListener);
        s._homeAgentRemoveListener = null;
      }
      this._drainQueue(name);
    }
    addRequest(req, options) {
      if (typeof options === 'string') {
        options = { host: options, port: arguments[2], localAddress: arguments[3] };
      }
      const name = (options && options._agentKey) ? options._agentKey : this.getName(options);
      if (!this._canOpenSocket(name)) {
        if (!this.requests[name]) this.requests[name] = [];
        this.requests[name].push(req);
        return req;
      }
      if (req && typeof req._startWithAgent === 'function') req._startWithAgent(this, options);
      return req;
    }
    destroy() {
      for (const map of [this.sockets, this.freeSockets]) {
        for (const list of Object.values(map)) {
          for (const s of list) { try { s.destroy(); } catch {} }
        }
      }
      for (const list of Object.values(this.requests)) {
        for (const r of list) {
          try { if (r && typeof r.destroy === 'function') r.destroy(); } catch {}
        }
      }
      this.sockets = Object.create(null);
      this.freeSockets = Object.create(null);
      this.requests = Object.create(null);
    }
  }

  function Agent(options) {
    return Reflect.construct(AgentImpl, [options], new.target || Agent);
  }
  Agent.prototype = AgentImpl.prototype;
  Object.setPrototypeOf(Agent, AgentImpl);

  const globalAgent = new Agent({ keepAlive: true, scheduling: 'lifo', timeout: 5000 });

  // ---- ClientRequest ----
  class ClientRequest extends OutgoingMessage {
    constructor(input, options, cb) {
      super();
      const ah = globalThis.__home_async_hooks_internal;
      if (ah) {
        this._asyncFrame = ah.captureFrame();
        this._asyncId = ah.allocId();
        this._asyncTriggerId = ah.executionAsyncId();
      }
      const decodeUrlAuth = (u) => {
        if (!u.username && !u.password) return undefined;
        let user = u.username || '';
        let pass = u.password || '';
        try { user = decodeURIComponent(user); } catch {}
        try { pass = decodeURIComponent(pass); } catch {}
        return `${user}:${pass}`;
      };
      let opts = {};
      if (typeof input === 'string') {
        let u;
        try {
          u = new URL(input);
        } catch {
          throw makeErr('ERR_INVALID_URL', 'Invalid URL', TypeError);
        }
        if ((u.protocol === 'http:' || u.protocol === 'https:') && !u.hostname) {
          throw makeErr('ERR_INVALID_URL', 'Invalid URL', TypeError);
        }
        opts = {
          protocol: u.protocol,
          hostname: u.hostname,
          port: u.port ? Number(u.port) : (u.protocol === 'https:' ? 443 : 80),
          path: (u.pathname || '/') + (u.search || ''),
          auth: decodeUrlAuth(u),
        };
        if (typeof options === 'function') { cb = options; }
        else if (options && typeof options === 'object') { opts = Object.assign(opts, options); }
      } else if (input instanceof URL) {
        opts = Object.assign({}, input, {
          protocol: input.protocol,
          hostname: input.hostname,
          port: input.port ? Number(input.port) : undefined,
          path: (input.pathname || '/') + (input.search || ''),
          auth: decodeUrlAuth(input),
        });
        if (typeof options === 'function') { cb = options; }
        else if (options && typeof options === 'object') { opts = Object.assign(opts, options); }
      } else if (input && typeof input === 'object') {
        opts = Object.assign(Object.create(null), input);
        if (typeof options === 'function') cb = options;
      }

      if (opts.method !== undefined && opts.method !== null) {
        if (typeof opts.method !== 'string') {
          throw makeErr('ERR_INVALID_ARG_TYPE', `The "options.method" property must be of type string.${fmtHttpReceived(opts.method)}`, TypeError);
        }
        if (opts.method.length === 0) {
          this.method = 'GET';
        } else {
          for (let i = 0; i < opts.method.length; i++) {
            const c = opts.method.charCodeAt(i);
            if (c >= 128 || !TOKEN_CHAR[c]) {
              throw makeErr('ERR_INVALID_HTTP_TOKEN', `Method must be a valid HTTP token ["${opts.method}"]`, TypeError);
            }
          }
          this.method = opts.method.toUpperCase();
        }
      } else {
        this.method = 'GET';
      }
      this._path = '/';
      this.path = opts.path || '/';
      const expectedProtocol = opts._defaultProtocol || (opts.agent && opts.agent.protocol) || 'http:';
      this.protocol = opts.protocol || expectedProtocol;
      if (this.protocol !== expectedProtocol && !opts.createConnection) {
        const e = new TypeError(`Protocol "${this.protocol}" not supported. Expected "${expectedProtocol}"`);
        e.code = 'ERR_INVALID_PROTOCOL';
        throw e;
      }
      if (opts.hostname !== undefined && opts.hostname !== null && typeof opts.hostname !== 'string') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "options.hostname" property must be of type string, undefined, or null.${fmtHttpReceived(opts.hostname)}`, TypeError);
      }
      if (opts.host !== undefined && opts.host !== null && typeof opts.host !== 'string') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "options.host" property must be of type string, undefined, or null.${fmtHttpReceived(opts.host)}`, TypeError);
      }
      if ((typeof opts.host === 'string' && /[\r\n]/.test(opts.host)) ||
          (typeof opts.hostname === 'string' && /[\r\n]/.test(opts.hostname)) ||
          (typeof opts.port === 'string' && /[\r\n]/.test(opts.port))) {
        throw makeErr('ERR_INVALID_CHAR', 'Invalid character in host or port', TypeError);
      }
      const rawHost = opts.hostname || opts.host || 'localhost';
      const bareHost = typeof rawHost === 'string' && rawHost.startsWith('[') && rawHost.endsWith(']')
        ? rawHost.slice(1, -1)
        : String(rawHost);
      this.host = bareHost;
      this._socketPath = opts.socketPath;
      if (opts.agent !== undefined && opts.agent !== null && opts.agent !== false) {
        if (typeof opts.agent !== 'object' || typeof opts.agent.addRequest !== 'function') {
          throw makeErr('ERR_INVALID_ARG_TYPE', `The "options.agent" property must be of type Agent-like Object, undefined, or false.${fmtHttpReceived(opts.agent)}`, TypeError);
        }
      }
      this._agent = (opts.agent === false || (opts.createConnection && opts.agent === undefined)) ? null : (opts.agent || httpMod.globalAgent);
      this.agent = this._agent;
      this.joinDuplicateHeaders = Boolean(opts.joinDuplicateHeaders);
      if (opts.createConnection !== undefined && typeof opts.createConnection !== 'function') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "options.createConnection" property must be of type function.${fmtHttpReceived(opts.createConnection)}`, TypeError);
      }
      if (opts.timeout !== undefined && typeof opts.timeout !== 'number') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "timeout" argument must be of type number.${fmtHttpReceived(opts.timeout)}`, TypeError);
      }
      this._createConnection = opts.createConnection || (this._agent && typeof this._agent.createConnection === 'function' ? this._agent.createConnection.bind(this._agent) : net.createConnection);
      this._maxHeaderSize = typeof opts.maxHeaderSize === 'number' ? opts.maxHeaderSize : httpMod.maxHeaderSize;
      this._uniqueHeaders = Array.isArray(opts.uniqueHeaders)
        ? new Set(opts.uniqueHeaders.map((h) => String(h).toLowerCase()))
        : null;
      this._pendingNoDelay = undefined;
      this._pendingKeepAlive = null;
      const defaultPort = opts.defaultPort || (this._agent && this._agent.defaultPort) || (this.protocol === 'https:' ? 443 : 80);
      this._defaultPort = defaultPort;
      if (opts.port !== undefined && opts.port !== null && opts.port !== '') {
        if (typeof opts.port !== 'number' && typeof opts.port !== 'string') {
          throw makeErr('ERR_INVALID_ARG_TYPE', `The "options.port" property must be one of type number or string.${fmtHttpReceived(opts.port)}`, TypeError);
        }
        const pNum = typeof opts.port === 'number' ? opts.port : Number(opts.port);
        if (!Number.isInteger(pNum) || pNum < 0 || pNum > 65535) {
          throw makeErr('ERR_SOCKET_BAD_PORT', `Port should be >= 0 and < 65536. Received ${opts.port}.`, RangeError);
        }
        this._port = pNum;
      } else {
        this._port = defaultPort;
      }
      this.reusedSocket = false;
      this.aborted = false;
      this._aborted = false;
      this._pendingWrites = [];
      this._wantEnd = false;
      this._responseEmitted = false;

      if (opts.insecureHTTPParser !== undefined && typeof opts.insecureHTTPParser !== 'boolean') {
        throw makeErr('ERR_INVALID_ARG_TYPE', 'The "options.insecureHTTPParser" property must be of type boolean.', TypeError);
      }
      this.insecureHTTPParser = Boolean(opts.insecureHTTPParser);
      if (opts.signal !== undefined) {
        if (opts.signal === null || typeof opts.signal !== 'object' || typeof opts.signal.aborted !== 'boolean' || typeof opts.signal.addEventListener !== 'function') {
          throw makeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
      }
      if (opts.headers && typeof opts.headers === 'object' && !Array.isArray(opts.headers)) {
        for (const [k, v] of Object.entries(opts.headers)) {
          if (k.toLowerCase() === 'host' && Array.isArray(v)) {
            const e = new TypeError('The "headers.host" property must be of type string. Received an instance of Array');
            e.code = 'ERR_INVALID_ARG_TYPE';
            throw e;
          }
        }
      }

      this._setDefaultHeaders = opts.setDefaultHeaders !== false;
      this._rawArrayHeaders = null;
      const headersIsArray = Array.isArray(opts.headers);
      if (opts.headers && typeof opts.headers === 'object') {
        if (headersIsArray) {
          this._rawArrayHeaders = [];
          if (opts.headers.length > 0 && Array.isArray(opts.headers[0])) {
            for (const pair of opts.headers) {
              if (Array.isArray(pair) && pair.length >= 2) {
                const hk = String(pair[0]);
                this.appendHeader(hk, pair[1]);
                if (Array.isArray(pair[1])) {
                  for (const hv of pair[1]) this._rawArrayHeaders.push([hk, String(hv)]);
                } else {
                  this._rawArrayHeaders.push([hk, String(pair[1])]);
                }
              }
            }
          } else {
            for (let i = 0; i + 1 < opts.headers.length; i += 2) {
              const hk = String(opts.headers[i]);
              const hv = opts.headers[i + 1];
              this.appendHeader(hk, hv);
              if (Array.isArray(hv)) {
                for (const item of hv) this._rawArrayHeaders.push([hk, String(item)]);
              } else {
                this._rawArrayHeaders.push([hk, String(hv)]);
              }
            }
          }
        } else {
          for (const [k, v] of Object.entries(opts.headers)) {
            if (v !== undefined) this.setHeader(k, v);
          }
        }
      }
      const shouldSetHost = this._setDefaultHeaders
        ? (opts.setHost === undefined ? true : Boolean(opts.setHost))
        : Boolean(opts.setHost);
      if (!headersIsArray && shouldSetHost && !this.hasHeader('host')) {
        const isV6Host = typeof net.isIPv6 === 'function' ? net.isIPv6(bareHost) : (bareHost.indexOf(':') !== bareHost.lastIndexOf(':'));
        const hdrHost = isV6Host ? `[${bareHost}]` : bareHost;
        const omitPort = this._agent ? (this._port === this._defaultPort) : (this._port === 80 && !opts.createConnection);
        const hostHeader = (this._port && !omitPort) ? `${hdrHost}:${this._port}` : hdrHost;
        if (!this._hdrMap) this._hdrMap = new Map();
        this._hdrMap.set('host', { name: 'Host', value: hostHeader });
      }
      if (!headersIsArray && opts.auth && !this.hasHeader('authorization')) {
        if (!this._hdrMap) this._hdrMap = new Map();
        this._hdrMap.set('authorization', { name: 'Authorization', value: 'Basic ' + Buffer.from(opts.auth).toString('base64') });
      }
      this._defaultConnectionHeader = null;
      if (this._setDefaultHeaders && !this.hasHeader('connection')) {
        const useKeepAlive = Boolean(this._agent && (this._agent.keepAlive || this._agent.maxSockets < Infinity));
        this._defaultConnectionHeader = useKeepAlive ? 'keep-alive' : 'close';
      }

      if (typeof cb === 'function') this.once('response', cb);
      let preAbortedErr = null;
      if (opts.signal) {
        const makeAbortErr = () => {
          const e = makeErr('ABORT_ERR', 'The operation was aborted');
          e.name = 'AbortError';
          if (opts.signal.reason !== undefined) e.cause = opts.signal.reason;
          return e;
        };
        const onAbort = () => this.destroy(makeAbortErr());
        if (opts.signal.aborted) {
          preAbortedErr = makeAbortErr();
        } else {
          opts.signal.addEventListener('abort', onAbort, { once: true });
          this.once('close', () => opts.signal.removeEventListener('abort', onAbort));
        }
      }

      const isHttpsReq = this.protocol === 'https:';
      let activeProxy = null;
      if (!this._socketPath) {
        const agentProxyEnv = this._agent && this._agent.proxyEnv ? this._agent.proxyEnv : null;
        const envProxyEnabled = !agentProxyEnv && globalThis.process && (
          globalThis.process.env.NODE_USE_ENV_PROXY === '1' ||
          (Array.isArray(globalThis.process.execArgv) && globalThis.process.execArgv.includes('--use-env-proxy'))
        );
        const proxyEnvSrc = agentProxyEnv || (envProxyEnabled ? globalThis.process.env : null);
        if (proxyEnvSrc) {
          const noProxyVal = Object.prototype.hasOwnProperty.call(proxyEnvSrc, 'no_proxy')
            ? proxyEnvSrc.no_proxy
            : proxyEnvSrc.NO_PROXY;
          if (!isProxyBypassed(noProxyVal, this.host, this._port)) {
            const rawProxy = isHttpsReq
              ? (proxyEnvSrc.https_proxy || proxyEnvSrc.HTTPS_PROXY)
              : (proxyEnvSrc.http_proxy || proxyEnvSrc.HTTP_PROXY);
            if (typeof rawProxy === 'string' && rawProxy.length > 0) {
              activeProxy = parseAndValidateProxyUrl(rawProxy, Boolean(agentProxyEnv));
            }
          }
        }
      }
      // Through a proxy, HTTPS always goes into a tunnel; fetch can ask for one for HTTP as well.
      const tunnels = isHttpsReq || opts._proxyTunnel === true;
      this._activeProxy = activeProxy;
      this._proxyRequestTarget = null;
      if (activeProxy && !tunnels) {
        const hdrHost = bareHost.includes(':') ? `[${bareHost}]` : bareHost;
        const authority = (this._port && this._port !== 80) ? `${hdrHost}:${this._port}` : hdrHost;
        this._proxyRequestTarget = `http://${authority}${this._path}`;
        if (!this.hasHeader('proxy-connection')) {
          const useKa = Boolean(this._agent && (this._agent.keepAlive || this._agent.maxSockets < Infinity));
          if (!this._hdrMap) this._hdrMap = new Map();
          this._hdrMap.set('proxy-connection', { name: 'Proxy-Connection', value: useKa ? 'keep-alive' : 'close' });
        }
        if (activeProxy.auth && !this.hasHeader('proxy-authorization')) {
          if (!this._hdrMap) this._hdrMap = new Map();
          this._hdrMap.set('proxy-authorization', { name: 'Proxy-Authorization', value: activeProxy.auth });
        }
      }

      const connOpts = Object.create(null);
      if (this._socketPath) {
        connOpts.path = this._socketPath;
      } else if (activeProxy && !tunnels) {
        connOpts.host = activeProxy.hostname;
        connOpts.port = activeProxy.port;
        connOpts.noDelay = opts.noDelay !== undefined ? Boolean(opts.noDelay) : true;
      } else {
        connOpts.host = this.host;
        connOpts.port = this._port;
        connOpts.noDelay = opts.noDelay !== undefined ? Boolean(opts.noDelay) : true;
        if (opts.family !== undefined) connOpts.family = opts.family;
        if (opts.localAddress !== undefined) connOpts.localAddress = opts.localAddress;
        if (opts.localPort !== undefined) connOpts.localPort = opts.localPort;
        if (opts.lookup !== undefined) connOpts.lookup = opts.lookup;
        if (opts.autoSelectFamily !== undefined) connOpts.autoSelectFamily = opts.autoSelectFamily;
        if (opts.autoSelectFamilyAttemptTimeout !== undefined) connOpts.autoSelectFamilyAttemptTimeout = opts.autoSelectFamilyAttemptTimeout;
      }
      const agentOpts = (this._agent && this._agent.options) ? this._agent.options : null;
      const tlsKeys = [
        'ca', 'cert', 'key', 'pfx', 'passphrase', 'ciphers', 'rejectUnauthorized',
        'servername', 'minVersion', 'maxVersion', 'secureProtocol', 'crl',
        'honorCipherOrder', 'ecdhCurve', 'dhparam', 'secureOptions', 'sessionIdContext',
        'sigalgs', 'privateKeyIdentifier', 'privateKeyEngine', 'clientCertEngine',
        'checkServerIdentity', 'session', 'ALPNProtocols', 'secureContext',
      ];
      for (let i = 0; i < tlsKeys.length; i++) {
        const k = tlsKeys[i];
        if (opts[k] !== undefined) connOpts[k] = opts[k];
        else if (agentOpts && agentOpts[k] !== undefined) connOpts[k] = agentOpts[k];
      }
      if (opts._defaultProtocol !== undefined) connOpts._defaultProtocol = opts._defaultProtocol;
      this._highWaterMark = opts.highWaterMark;
      this.maxHeadersCount = null;
      this.strictContentLength = Boolean(opts.strictContentLength);
      this._bytesWritten = 0;
      this._connOpts = connOpts;
      const agentNameOpts = (activeProxy && !tunnels)
        ? Object.assign({}, connOpts, { host: this.host, port: this._port })
        : connOpts;
      this._agentKey = (this._agent && typeof this._agent.getName === 'function') ? this._agent.getName(agentNameOpts) : null;
      if (this._agentKey) connOpts._agentKey = this._agentKey;
      this._res = null;
      this.res = null;
      this._queuedBuffers = [];
      this._closeEmitted = false;
      this._socketReleased = false;
      this._responseDone = false;

      if (preAbortedErr) {
        this.destroy(preAbortedErr);
        return;
      }

      const expectHdr = this.getHeader('expect');
      const wantsContinue = typeof expectHdr === 'string' && /^100-continue$/i.test(expectHdr.trim());

      const attachSocket = (s) => {
        if (!s || this.socket) return;
        this.socket = s;
        this.connection = s;
        s._httpMessage = this;
        if (s._homeIdleErrListener) {
          s.removeListener('error', s._homeIdleErrListener);
          s._homeIdleErrListener = null;
        }
        if (s._homeIdleCloseListener) {
          s.removeListener('close', s._homeIdleCloseListener);
          s._homeIdleCloseListener = null;
        }
        if (s._homeIdleEndListener) {
          s.removeListener('end', s._homeIdleEndListener);
          s._homeIdleEndListener = null;
        }
        if (s._homeIdleTimeoutListener) {
          s.removeListener('timeout', s._homeIdleTimeoutListener);
          s._homeIdleTimeoutListener = null;
        }
        if (!this._onSockTimeout) {
          this._onSockTimeout = () => {
            if (this._timeoutEmitted) return;
            this._timeoutEmitted = true;
            this.emit('timeout');
          };
        }
        this.timeoutCb = this._onSockTimeout;
        const effectiveOptTimeout = opts.timeout || (this._agent && this._agent !== globalAgent && this._agent.options && this._agent.options.timeout);
        if (effectiveOptTimeout && typeof s.setTimeout === 'function') {
          if (!this._onSockBaseTimeout) {
            this._onSockBaseTimeout = function onTimeout() {};
          }
          if (!this._sockBaseTimeoutAttached) {
            this._sockBaseTimeoutAttached = true;
            s.on('timeout', this._onSockBaseTimeout);
          }
          this._sockTimeoutAttached = true;
          s.once('timeout', this._onSockTimeout);
          s.setTimeout(effectiveOptTimeout);
        }
        if (this._pendingTimeout !== undefined && typeof s.setTimeout === 'function') {
          const pendingMs = this._pendingTimeout;
          const applyPending = () => {
            if (this.destroyed || !this.socket || typeof this.socket.setTimeout !== 'function') return;
            if (!this._sockTimeoutAttached) {
              this._sockTimeoutAttached = true;
              this.socket.on('timeout', this._onSockTimeout);
            }
            this.socket.setTimeout(pendingMs);
          };
          if (opts.timeout && s.connecting) {
            s.once('connect', applyPending);
          } else {
            applyPending();
          }
        }
        if (this._pendingNoDelay !== undefined && typeof s.setNoDelay === 'function') {
          s.setNoDelay(this._pendingNoDelay);
        }
        if (this._pendingKeepAlive && typeof s.setKeepAlive === 'function') {
          s.setKeepAlive(this._pendingKeepAlive[0], this._pendingKeepAlive[1]);
        }
        if (this._agent && this._agentKey && this._agent.sockets) {
          if (!this._agent.sockets[this._agentKey]) this._agent.sockets[this._agentKey] = [];
          if (!this._agent.sockets[this._agentKey].includes(s)) this._agent.sockets[this._agentKey].push(s);
          if (typeof this._agent.removeSocket === 'function') attachAgentRemoveListener(this._agent, s, this._connOpts);
          if (this._fromDrainQueue) {
            this._fromDrainQueue = false;
            this._agent.emit('free', s, this._connOpts);
          }
        }
        this._attachResponseParser(s);
        const onErr = (err) => {
          if (!this._errorEmitted && (!this.destroyed || this.aborted)) {
            this._errorEmitted = true;
            this.emit('error', err);
          }
        };
        const onClose = () => {
          if (this._responseEmitted && this._res && !this._res.complete) {
            const res = this._res;
            if (!res.errored) {
              if (!res.aborted) {
                res.aborted = true;
                res.emit('aborted');
              }
              const err = makeErr('ECONNRESET', 'aborted');
              if (res.listenerCount('error') > 0) res.emit('error', err);
              if (!res._closeEmitted) {
                res._closeEmitted = true;
                res.closed = true;
                res.emit('close');
              }
            }
          } else if (!this._responseEmitted && !this._errorEmitted && !this.destroyed) {
            this._errorEmitted = true;
            this.emit('error', makeErr('ECONNRESET', 'socket hang up'));
          }
          if (this._agent && this._agentKey && typeof this._agent.removeSocket === 'function') this._agent.removeSocket(s, this._connOpts);
          this._emitCloseOnce();
        };
        this._sockOnErr = onErr;
        this._sockOnClose = onClose;
        s.on('error', onErr);
        s.on('close', onClose);
        if (this._queuedBuffers && this._queuedBuffers.length > 0) {
          for (const b of this._queuedBuffers.splice(0)) s.write(b);
          this._queuedBytes = 0;
          if (this._needDrain) {
            this._needDrain = false;
            queueMicrotask(() => { if (!this.destroyed && !this.writableFinished) this.emit('drain'); });
          }
        }
        if (wantsContinue && !this.headersSent) {
          this._sendHead(undefined);
        }
        queueMicrotask(() => {
          if (!this.destroyed || this._completedCleanly) this.emit('socket', s);
        });
      };
      this._attachQueuedSocket = attachSocket;
      this._attachSocket = attachSocket;
      this._openNewSocket = () => {
        if (this.destroyed || this.socket) return;
        if (this._activeProxy && tunnels) {
          const px = this._activeProxy;
          const hdrHost = bareHost.includes(':') ? `[${bareHost}]` : bareHost;
          const targetAuthority = `${hdrHost}:${this._port}`;
          const tlsMod = builtins.tls;
          const pxConnOpts = { host: px.hostname, port: px.port, noDelay: true };
          if (px.protocol === 'https:') {
            if (connOpts.ca !== undefined) pxConnOpts.ca = connOpts.ca;
            if (connOpts.rejectUnauthorized !== undefined) pxConnOpts.rejectUnauthorized = connOpts.rejectUnauthorized;
          }
          const pxSock = (px.protocol === 'https:' && tlsMod && typeof tlsMod.connect === 'function')
            ? tlsMod.connect(pxConnOpts)
            : net.createConnection(pxConnOpts);
          this._tunnelSocket = pxSock;
          let pxBuf = Buffer.alloc(0);
          let settledTunnel = false;
          let tunnelTimer = null;
          const clearTunnelTimer = () => {
            if (tunnelTimer !== null) {
              clearTimeout(tunnelTimer);
              tunnelTimer = null;
            }
          };
          const failTunnel = (err) => {
            if (settledTunnel) return;
            settledTunnel = true;
            clearTunnelTimer();
            this._tunnelSocket = null;
            try { pxSock.destroy(); } catch {}
            if (!this._errorEmitted && !this.destroyed) {
              this._errorEmitted = true;
              this.emit('error', err);
            }
            this.destroy();
          };
          pxSock.on('error', failTunnel);
          pxSock.on('close', () => {
            if (!settledTunnel) failTunnel(makeErr('ERR_PROXY_TUNNEL', 'Proxy tunnel closed before response headers completed'));
          });
          const tunnelTimeout = opts.timeout || (agentOpts && agentOpts.timeout) || this._pendingTimeout;
          if (typeof tunnelTimeout === 'number' && tunnelTimeout > 0) {
            tunnelTimer = setTimeout(() => {
              if (settledTunnel) return;
              settledTunnel = true;
              tunnelTimer = null;
              this._tunnelSocket = null;
              try { pxSock.destroy(); } catch {}
              const err = makeErr('ERR_PROXY_TUNNEL', `Connection to proxy timed out after ${tunnelTimeout}ms`);
              if (!this._errorEmitted) {
                this._errorEmitted = true;
                this.emit('error', err);
              }
              this.emit('timeout');
              if (!this.destroyed) this.destroy();
            }, tunnelTimeout);
            if (tunnelTimer && typeof tunnelTimer.unref === 'function') tunnelTimer.unref();
          }
          const useKaConnect = Boolean(this._agent && (this._agent.keepAlive || this._agent.maxSockets < Infinity));
          const sendConnect = () => {
            if (settledTunnel) return;
            let reqStr = `CONNECT ${targetAuthority} HTTP/1.1\r\nHost: ${targetAuthority}\r\n`;
            if (useKaConnect) reqStr += 'Proxy-Connection: keep-alive\r\n';
            if (px.auth) reqStr += `Proxy-Authorization: ${px.auth}\r\n`;
            reqStr += '\r\n';
            pxSock.write(reqStr);
          };
          if (px.protocol === 'https:') pxSock.once('secureConnect', sendConnect);
          else pxSock.once('connect', sendConnect);
          const onPxData = (chunk) => {
            if (settledTunnel) return;
            const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
            pxBuf = pxBuf.byteLength === 0 ? b : Buffer.concat([pxBuf, b]);
            const endIdx = pxBuf.indexOf(CRLF2_BUF);
            if (endIdx === -1) return;
            settledTunnel = true;
            clearTunnelTimer();
            this._tunnelSocket = null;
            pxSock.removeListener('data', onPxData);
            pxSock.removeListener('error', failTunnel);
            const headText = pxBuf.subarray(0, endIdx).toString('latin1');
            const firstLine = headText.split('\r\n')[0] || '';
            const m = /^HTTP\/\d+\.\d+\s+(\d{3})(?:\s+(.*))?$/.exec(firstLine);
            const stCode = m ? Number(m[1]) : 0;
            const stMsg = (m && m[2]) ? m[2] : '';
            if (stCode !== 200) {
              const err = makeErr('ERR_PROXY_TUNNEL', `Failed to establish tunnel: ${stCode} ${stMsg}`.trim());
              err.statusCode = stCode;
              try { pxSock.destroy(); } catch {}
              if (!this._errorEmitted && !this.destroyed) {
                this._errorEmitted = true;
                this.emit('error', err);
              }
              this.destroy();
              return;
            }
            const rest = pxBuf.subarray(endIdx + CRLF2_BUF.length);
            if (rest.length > 0) pxSock.unshift(rest);
            if (!isHttpsReq) return attachSocket(pxSock);
            // The proxy sees only what TLS makes of the request.
            const inner = { ...connOpts, socket: pxSock };
            let secured;
            try {
              secured = typeof this._agent?._cacheSession === 'function' ? this._agent.createConnection(inner) : tlsMod.connect(inner);
            } catch (error) {
              pxSock.destroy();
              return this.destroy(error);
            }
            // Nobody is left to take leave of, once the proxy hangs up on a connection that waits for its next request.
            pxSock.once('end', () => { if (!secured._httpMessage && !secured.destroyed) secured.destroy(); });
            attachSocket(secured);
          };
          pxSock.on('data', onPxData);
          return;
        }
        if (this._activeProxy && this._activeProxy.protocol === 'https:' && builtins.tls && typeof builtins.tls.connect === 'function') {
          const pxSock = builtins.tls.connect(connOpts);
          if (pxSock && typeof pxSock.on === 'function') attachSocket(pxSock);
          return;
        }
        if (this._agent && this._agent.keepAlive) {
          if (connOpts.keepAlive === undefined) connOpts.keepAlive = true;
          if (connOpts.keepAliveInitialDelay === undefined) connOpts.keepAliveInitialDelay = this._agent.keepAliveMsecs;
        }
        if (this._agent && typeof this._agent.createSocket === 'function' && this._agent.createSocket !== AgentImpl.prototype.createSocket) {
          this._agent.createSocket(this, connOpts, (err, asyncSock) => {
            if (err) { this.destroy(err); return; }
            if (asyncSock && !this.socket) attachSocket(asyncSock);
          });
          return;
        }
        const created = this._createConnection(connOpts, (err, asyncSock) => {
          if (err) { this.destroy(err); return; }
          if (asyncSock && !this.socket) attachSocket(asyncSock);
        });
        if (created && typeof created.on === 'function') {
          attachSocket(created);
        }
      };

      let sock = null;
      if (this._agent && typeof this._agent.addRequest === 'function' && this._agent.addRequest !== AgentImpl.prototype.addRequest) {
        this._startWithAgent = (_ag, o) => {
          if (o && o !== this._connOpts) Object.assign(this._connOpts, o);
          this._openNewSocket();
        };
        this._agent.addRequest(this, connOpts);
      } else {
        if (this._agent && this._agentKey) {
          sock = this._agent._popFreeSocket(this._agentKey);
          if (sock) this._agent.reuseSocket(sock, this);
        }
        if (sock) {
          const agent = this._agent;
          const key = this._agentKey;
          const connOptsRef = this._connOpts;
          if (!agent.sockets[key]) agent.sockets[key] = [];
          if (!agent.sockets[key].includes(sock)) agent.sockets[key].push(sock);
          const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function')
            ? globalThis.process.nextTick
            : queueMicrotask;
          sched(() => {
            if (this.destroyed) {
              if (agent.sockets[key]) {
                const idx = agent.sockets[key].indexOf(sock);
                if (idx >= 0) agent.sockets[key].splice(idx, 1);
                if (agent.sockets[key].length === 0) delete agent.sockets[key];
              }
              if (!sock.destroyed && agent.keepAlive) {
                if (!agent.freeSockets[key]) agent.freeSockets[key] = [];
                if (agent.freeSockets[key].length < agent.maxFreeSockets && !agent.freeSockets[key].includes(sock)) {
                  agent.keepSocketAlive(sock);
                  agent.freeSockets[key].push(sock);
                } else if (!agent.freeSockets[key].includes(sock)) {
                  sock.destroy();
                }
              }
              agent._drainQueue(key);
              return;
            }
            attachSocket(sock);
          });
        } else if (this._agent && this._agentKey && !this._agent._canOpenSocket(this._agentKey)) {
          if (!this._agent.requests[this._agentKey]) this._agent.requests[this._agentKey] = [];
          this._agent.requests[this._agentKey].push(this);
        } else {
          this._openNewSocket();
        }
      }
    }

    get path() {
      return this._path;
    }

    set path(val) {
      if (typeof val === 'string' && /[^\x21-\x7e\x80-\xff]/.test(val)) {
        const e = new TypeError('Request path contains unescaped characters');
        e.code = 'ERR_UNESCAPED_CHARACTERS';
        throw e;
      }
      this._path = val;
    }

    _emitCloseOnce() {
      if (this._closeEmitted) return;
      this._closeEmitted = true;
      this.closed = true;
      this.emit('close');
    }

    _releaseOrCloseSocket(sock, res) {
      if (this._socketReleased) return;
      this._socketReleased = true;
      const hasQueuedForKey = Boolean(
        this._agent && this._agentKey &&
        this._agent.requests[this._agentKey] &&
        this._agent.requests[this._agentKey].length > 0
      );
      const canReuse = Boolean(
        this._agent &&
        (this._agent.keepAlive || hasQueuedForKey) &&
        this._agentKey &&
        !sock.destroyed &&
        (!this.destroyed || this._completedCleanly) &&
        res &&
        String(res.headers.connection || '').toLowerCase() !== 'close' &&
        (res.httpVersionMinor >= 1 || String(res.headers.connection || '').toLowerCase() === 'keep-alive')
      );
      if (this._sockOnData) { sock.removeListener('data', this._sockOnData); this._sockOnData = null; }
      if (this._sockOnEnd) { sock.removeListener('end', this._sockOnEnd); this._sockOnEnd = null; }
      if (this._sockOnErr) { sock.removeListener('error', this._sockOnErr); this._sockOnErr = null; }
      if (this._sockOnClose) { sock.removeListener('close', this._sockOnClose); this._sockOnClose = null; }
      if (this._onSockBaseTimeout && this._sockBaseTimeoutAttached) { sock.removeListener('timeout', this._onSockBaseTimeout); this._sockBaseTimeoutAttached = false; }
      if (this._onSockTimeout && this._sockTimeoutAttached) { sock.removeListener('timeout', this._onSockTimeout); this._sockTimeoutAttached = false; }
      if (this._onResTimeout && this._resTimeoutAttached) { sock.removeListener('timeout', this._onResTimeout); this._resTimeoutAttached = false; }
      if (sock._httpMessage === this) sock._httpMessage = null;
      if ((this.writableFinished || this.writableEnded) && res && res.readableEnded) {
        this._completedCleanly = true;
        this.destroyed = true;
      }
      if (canReuse) {
        const agent = this._agent;
        const key = this._agentKey;
        const connOpts = this._connOpts;
        const finishFree = () => {
          if (sock.destroyed) {
            agent.removeSocket(sock, connOpts);
            this._emitCloseOnce();
            return;
          }
          if (agent.sockets[key]) {
            const idx = agent.sockets[key].indexOf(sock);
            if (idx >= 0) agent.sockets[key].splice(idx, 1);
            if (agent.sockets[key].length === 0) delete agent.sockets[key];
          }
          // Immediately hand off to a queued request on the same key if waiting
          if (agent.requests[key] && agent.requests[key].length > 0) {
            while (agent.requests[key] && agent.requests[key].length > 0) {
              const waiting = agent.requests[key].shift();
              if (agent.requests[key].length === 0) delete agent.requests[key];
              if (waiting && !waiting.destroyed) {
                agent.reuseSocket(sock, waiting);
                waiting._attachQueuedSocket(sock);
                this._emitCloseOnce();
                return;
              }
            }
          }
          if (!agent.keepAlive) {
            sock.destroy();
            agent._drainQueue(key);
            this._emitCloseOnce();
            return;
          }
          if (!agent.freeSockets[key]) agent.freeSockets[key] = [];
          if (agent.freeSockets[key].length < agent.maxFreeSockets) {
            const keep = agent.keepSocketAlive(sock);
            if (!keep) {
              if (agent.freeSockets[key] && agent.freeSockets[key].length === 0) delete agent.freeSockets[key];
              sock.destroy();
              this._emitCloseOnce();
              return;
            }
            agent.freeSockets[key].push(sock);
            attachIdleSocketListeners(agent, sock, connOpts, true);
            if (!this._sockFreeEmitted) {
              this._sockFreeEmitted = true;
              sock.emit('free');
            }
            agent.emit('free', sock, connOpts);
            if (sock.destroyed) {
              agent.removeSocket(sock, connOpts);
            }
          } else {
            sock.destroy();
          }
          agent._drainQueue(key);
          this._emitCloseOnce();
        };
        if (sock.writableLength > 0) {
          sock.once('drain', finishFree);
          this._emitCloseOnce();
        } else {
          finishFree();
        }
      } else {
        if (this._agent && this._agentKey) {
          if (!this._sockFreeEmitted && this._agent.keepAlive && !this._aborted) {
            this._sockFreeEmitted = true;
            sock.emit('free');
          }
          if (typeof this._agent.emit === 'function') this._agent.emit('free', sock, this._connOpts);
          if (typeof this._agent.removeSocket === 'function') this._agent.removeSocket(sock, this._connOpts);
        }
        if (!sock.destroyed) sock.destroy();
        this._emitCloseOnce();
      }
    }

    onSocket(socket, err) {
      if (err) {
        if (socket && !socket.destroyed && typeof socket.destroy === 'function') socket.destroy();
        this.destroy(err);
        return;
      }
      if (!socket) return;
      if (this.destroyed) {
        if (!socket.destroyed && typeof socket.destroy === 'function') socket.destroy();
        return;
      }
      if (typeof this._attachSocket === 'function' && !this.socket) {
        this._attachSocket(socket);
      }
    }

    _attachResponseParser(sock) {
      let rawBuf = EMPTY_BUF;
      let activeDecoder = null;
      let detached = false;

      const failParse = (err, packet, bytesParsed, reason) => {
        detached = true;
        if (reason) err.reason = reason;
        if (packet !== undefined) err.rawPacket = packet;
        if (typeof bytesParsed === 'number') err.bytesParsed = bytesParsed;
        if (this._sockOnData) { sock.removeListener('data', this._sockOnData); this._sockOnData = null; }
        if (this._sockOnEnd) { sock.removeListener('end', this._sockOnEnd); this._sockOnEnd = null; }
        this.destroy(err);
      };

      const isValidStatusPrefix = (buf) => {
        const s = buf.subarray(0, Math.min(buf.byteLength, 5)).toString('latin1');
        return 'HTTP/'.startsWith(s) || 'RTSP/'.startsWith(s) || 'ICE/'.startsWith(s) || s.startsWith('HTTP/') || s.startsWith('RTSP/') || s.startsWith('ICE/');
      };

      const parse = () => {
        if (detached || this.destroyed) return;
        while (!detached && !this.destroyed) {
          if (activeDecoder) {
            if (rawBuf.byteLength === 0) break;
            const packetSnap = rawBuf;
            const rem = activeDecoder.feed(rawBuf);
            if (rem && rem.error) {
              activeDecoder = null;
              failParse(rem.error, packetSnap, 0, rem.error.message.replace(/^Parse Error:\s*/, ''));
              return;
            }
            rawBuf = rem;
            if (!activeDecoder.isDone()) break;
            activeDecoder = null;
            if (rawBuf.byteLength > 0) {
              failParse(makeErr('HPE_INVALID_CONSTANT', 'Parse Error: Expected HTTP/, RTSP/ or ICE/'), rawBuf, 0, 'Expected HTTP/, RTSP/ or ICE/');
            }
            return;
          }

          if (rawBuf.byteLength > 0 && !isValidStatusPrefix(rawBuf)) {
            failParse(makeErr('HPE_INVALID_CONSTANT', 'Parse Error: Expected HTTP/, RTSP/ or ICE/'), rawBuf, 0, 'Expected HTTP/, RTSP/ or ICE/');
            return;
          }
          const headEnd = rawBuf.indexOf('\r\n\r\n');
          const respHeaderLen = headEnd === -1 ? rawBuf.byteLength : headEnd;
          if (this._maxHeaderSize > 0 && respHeaderLen > this._maxHeaderSize) {
            failParse(makeErr('HPE_HEADER_OVERFLOW', 'Parse Error: Header overflow'), rawBuf, respHeaderLen, 'Header overflow');
            return;
          }
          if (headEnd === -1) {
            break;
          }
          const packetSnap = rawBuf;
          const headText = rawBuf.subarray(0, headEnd).toString('latin1');
          rawBuf = rawBuf.subarray(headEnd + 4);
          const lines = headText.split('\r\n');
          const statusLine = lines[0];
          const m = /^HTTP\/(\d+)\.(\d+)\s+(\d{3})(?:\s+(.*))?$/.exec(statusLine);
          if (!m) {
            failParse(makeErr('HPE_INVALID_CONSTANT', 'Parse Error: Expected HTTP/, RTSP/ or ICE/'), packetSnap, 0, 'Expected HTTP/, RTSP/ or ICE/');
            return;
          }
          const major = Number(m[1]), minor = Number(m[2]), statusCode = Number(m[3]), statusMessage = m[4] || '';
          const parsed = parseHeaderLines(lines, 1, this.maxHeadersCount === null ? 2000 : this.maxHeadersCount, this.joinDuplicateHeaders, this.insecureHTTPParser);
          if (!parsed) {
            failParse(makeErr('HPE_INVALID_HEADER_TOKEN', 'Parse Error: Invalid header'), packetSnap, statusLine.length + 2, 'Invalid header');
            return;
          }
          if (parsed.error) {
            failParse(parsed.error, packetSnap, statusLine.length + 2, parsed.error.message.replace(/^Parse Error:\s*/, ''));
            return;
          }
          if (parsed.dupCL) {
            failParse(makeErr('HPE_UNEXPECTED_CONTENT_LENGTH', 'Parse Error: Unexpected Content-Length'), packetSnap, headEnd, 'Unexpected Content-Length');
            return;
          }
          if (parsed.headers['transfer-encoding'] !== undefined && parsed.headers['content-length'] !== undefined) {
            const reason = "Transfer-Encoding can't be present with Content-Length";
            const tePos = headText.toLowerCase().indexOf('transfer-encoding');
            failParse(makeErr('HPE_INVALID_TRANSFER_ENCODING', `Parse Error: ${reason}`), packetSnap, tePos >= 0 ? tePos : headEnd, reason);
            return;
          }

          if (statusCode === 100) {
            this.emit('continue');
            continue;
          }
          if (this.method === 'CONNECT') {
            this._responseEmitted = true;
            detached = true;
            if (this._sockOnData) { sock.removeListener('data', this._sockOnData); this._sockOnData = null; }
            if (this._sockOnEnd) { sock.removeListener('end', this._sockOnEnd); this._sockOnEnd = null; }
            if (this._sockOnErr) { sock.removeListener('error', this._sockOnErr); this._sockOnErr = null; }
            if (this._sockOnClose) { sock.removeListener('close', this._sockOnClose); this._sockOnClose = null; }
            if (this._agent && this._agentKey && typeof this._agent.removeSocket === 'function') this._agent.removeSocket(sock, this._connOpts);
            const res = new IncomingMessage(sock);
            res.httpVersionMajor = major; res.httpVersionMinor = minor; res.httpVersion = `${major}.${minor}`;
            res.statusCode = statusCode; res.statusMessage = statusMessage;
            res.headers = parsed.headers; res._headersDistinct = null; res.rawHeaders = parsed.rawHeaders;
            res.upgrade = true;
            const head = rawBuf;
            rawBuf = Buffer.alloc(0);
            if (this.listenerCount('connect') > 0) {
              this.emit('connect', res, sock, head);
            } else {
              sock.destroy();
            }
            queueMicrotask(() => this._emitCloseOnce());
            return;
          }
          if (statusCode === 101) {
            this._responseEmitted = true;
            detached = true;
            if (this._sockOnData) { sock.removeListener('data', this._sockOnData); this._sockOnData = null; }
            if (this._sockOnEnd) { sock.removeListener('end', this._sockOnEnd); this._sockOnEnd = null; }
            if (this._sockOnErr) { sock.removeListener('error', this._sockOnErr); this._sockOnErr = null; }
            if (this._sockOnClose) { sock.removeListener('close', this._sockOnClose); this._sockOnClose = null; }
            if (this._agent && this._agentKey && typeof this._agent.removeSocket === 'function') this._agent.removeSocket(sock, this._connOpts);
            if (this.listenerCount('upgrade') > 0) {
              const res = new IncomingMessage(sock);
              res.httpVersionMajor = major; res.httpVersionMinor = minor; res.httpVersion = `${major}.${minor}`;
              res.statusCode = statusCode; res.statusMessage = statusMessage;
              res.headers = parsed.headers; res._headersDistinct = null; res.rawHeaders = parsed.rawHeaders;
              res.upgrade = true;
              const head = rawBuf;
              rawBuf = Buffer.alloc(0);
              this.emit('upgrade', res, sock, head);
            } else {
              rawBuf = Buffer.alloc(0);
              sock.destroy();
            }
            queueMicrotask(() => this._emitCloseOnce());
            return;
          }
          if (statusCode > 100 && statusCode < 200) {
            this.emit('information', {
              statusCode, statusMessage, httpVersion: `${major}.${minor}`,
              httpVersionMajor: major, httpVersionMinor: minor,
              headers: parsed.headers, rawHeaders: parsed.rawHeaders,
            });
            continue;
          }

          let mode = 'eof';
          let cl = 0;
          if (this.method === 'HEAD' || statusCode === 204 || statusCode === 304) {
            mode = 'none';
          } else if (/chunked/i.test(String(parsed.headers['transfer-encoding'] || ''))) {
            mode = 'chunked';
          } else if (parsed.headers['content-length'] !== undefined) {
            const n = Number(parsed.headers['content-length']);
            mode = n > 0 ? 'length' : 'none';
            cl = Math.max(0, n);
          }

          if (mode === 'none' && rawBuf.byteLength > 0) {
            failParse(makeErr('HPE_INVALID_CONSTANT', 'Parse Error: Expected HTTP/, RTSP/ or ICE/'), packetSnap, headEnd + 4, 'Expected HTTP/, RTSP/ or ICE/');
            return;
          }

          this._responseEmitted = true;
          const resConn = String(parsed.headers.connection || '').toLowerCase();
          this.shouldKeepAlive = (major === 1 && minor >= 1) ? resConn !== 'close' : resConn === 'keep-alive';
          const res = new IncomingMessage(sock);
          if (this._highWaterMark !== undefined) res.readableHighWaterMark = this._highWaterMark;
          this._res = res;
          this.res = res;
          res.httpVersionMajor = major;
          res.httpVersionMinor = minor;
          res.httpVersion = `${major}.${minor}`;
          res.statusCode = statusCode;
          res.statusMessage = statusMessage;
          res.headers = parsed.headers;
          res._headersDistinct = null;
          res.rawHeaders = parsed.rawHeaders;
          res.req = this;
          res._asyncFrame = this._asyncFrame;
          res._asyncId = this._asyncId;
          res._asyncTriggerId = this._asyncTriggerId;
          const perf = globalThis.performance;
          if (perf && typeof perf._recordEntry === 'function' && (typeof perf._hasObserversFor !== 'function' || perf._hasObserversFor('http'))) {
            const st = this._perfStart || (typeof perf.now === 'function' ? perf.now() : 0);
            const now = typeof perf.now === 'function' ? perf.now() : st;
            perf._recordEntry({
              name: 'HttpClient',
              entryType: 'http',
              startTime: st,
              duration: Math.max(0, now - st),
              detail: {
                req: { method: this.method || 'GET', url: this._path || '/', headers: this.getHeaders() },
                res: { statusCode: res.statusCode, statusMessage: res.statusMessage || STATUS_CODES[res.statusCode] || '', headers: res.headers || {} },
              },
            });
          }
          res._beforeEndEmit = () => {
            if (this.writableFinished || this.writableEnded) {
              this._completedCleanly = true;
              this.destroyed = true;
            }
            const hasQueued = Boolean(
              this._agent && this._agentKey &&
              this._agent.requests && this._agent.requests[this._agentKey] &&
              this._agent.requests[this._agentKey].length > 0
            );
            if (
              !this._sockFreeEmitted &&
              this._agent && !this._agent.keepAlive && hasQueued &&
              this._agentKey && sock && !sock.destroyed &&
              String(res.headers.connection || '').toLowerCase() !== 'close' &&
              (res.httpVersionMinor >= 1 || String(res.headers.connection || '').toLowerCase() === 'keep-alive')
            ) {
              if (this._sockOnData) { sock.removeListener('data', this._sockOnData); this._sockOnData = null; }
              if (this._sockOnEnd) { sock.removeListener('end', this._sockOnEnd); this._sockOnEnd = null; }
              if (this._sockOnErr) { sock.removeListener('error', this._sockOnErr); this._sockOnErr = null; }
              if (this._sockOnClose) { sock.removeListener('close', this._sockOnClose); this._sockOnClose = null; }
              if (this._onSockBaseTimeout && this._sockBaseTimeoutAttached) { sock.removeListener('timeout', this._onSockBaseTimeout); this._sockBaseTimeoutAttached = false; }
              if (this._onSockTimeout && this._sockTimeoutAttached) { sock.removeListener('timeout', this._onSockTimeout); this._sockTimeoutAttached = false; }
              if (this._onResTimeout && this._resTimeoutAttached) { sock.removeListener('timeout', this._onResTimeout); this._resTimeoutAttached = false; }
              attachIdleSocketListeners(this._agent, sock, this._connOpts, false);
              this._sockFreeEmitted = true;
              sock.emit('free');
            }
          };
          res._onEndCleanup = () => {
            res._beforeEndEmit = null;
            res._onEndCleanup = null;
            if (this._responseDone) this._releaseOrCloseSocket(sock, res);
          };

          if (this._sockTimeoutAttached && !this._resTimeoutAttached && sock && typeof sock.once === 'function') {
            this._onResTimeout = function responseOnTimeout() {
              if (!res.destroyed) res.emit('timeout');
            };
            this._resTimeoutAttached = true;
            sock.once('timeout', this._onResTimeout);
          }

          const dec = createBodyDecoder(mode, cl, res, () => {
            this._responseDone = true;
            if (res.readableEnded) this._releaseOrCloseSocket(sock, res);
          });
          activeDecoder = dec;
          const hadResponseListener = this.listenerCount('response') > 0;
          const ah = globalThis.__home_async_hooks_internal;
          if (ah && this._asyncFrame !== undefined) {
            ah.runWithScope(this._asyncId || 0, this._asyncTriggerId || 0, this, this._asyncFrame, () => this.emit('response', res), this, []);
          } else {
            this.emit('response', res);
          }
          if (!hadResponseListener) {
            res.resume();
          }

          if (mode === 'none') {
            dec.feed(Buffer.alloc(0));
            activeDecoder = null;
            return;
          }
          if (rawBuf.byteLength > 0) {
            const bodySnap = rawBuf;
            const rem = dec.feed(rawBuf);
            if (rem && rem.error) { failParse(rem.error, bodySnap, 0, rem.error.message.replace(/^Parse Error:\s*/, '')); return; }
            rawBuf = rem;
            if (dec.isDone()) {
              activeDecoder = null;
              if (rawBuf.byteLength > 0) {
                failParse(makeErr('HPE_INVALID_CONSTANT', 'Parse Error: Expected HTTP/, RTSP/ or ICE/'), rawBuf, 0, 'Expected HTTP/, RTSP/ or ICE/');
              }
            }
          }
        }
      };

      const onData = (chunk) => {
        if (detached) return;
        const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        rawBuf = rawBuf.byteLength === 0 ? b : Buffer.concat([rawBuf, b]);
        parse();
      };
      const onEnd = () => {
        if (activeDecoder) activeDecoder.eof();
        else if (!detached && !this._responseEmitted && rawBuf.byteLength > 0) {
          failParse(makeErr('HPE_INVALID_CONSTANT', 'Parse Error: Expected HTTP/, RTSP/ or ICE/'));
        }
      };
      this._sockOnData = onData;
      this._sockOnEnd = onEnd;
      sock.on('data', onData);
      sock.on('end', onEnd);
    }

    _writeRaw(data, cb) {
      if (this.socket && !this.socket.destroyed) {
        const beforeSockLen = typeof this.socket.writableLength === 'number' ? this.socket.writableLength : 0;
        const wireLen = typeof data === 'string' ? data.length : (data ? data.byteLength : 0);
        const onWriteDone = (err) => {
          if (typeof cb === 'function') cb(err);
          if (err && !this.destroyed) {
            queueMicrotask(() => { if (!this.destroyed) this.destroy(err); });
          }
        };
        const ret = this.socket.write(data, onWriteDone);
        const afterSockLen = typeof this.socket.writableLength === 'number' ? this.socket.writableLength : 0;
        const unaccounted = Math.max(0, wireLen - Math.max(0, afterSockLen - beforeSockLen));
        if (unaccounted > 0) {
          this._pendingWriteBytes = (this._pendingWriteBytes || 0) + unaccounted;
          const needsDrain = this.writableLength >= this.writableHighWaterMark;
          if (needsDrain) this._needDrain = true;
          queueMicrotask(() => {
            this._pendingWriteBytes = Math.max(0, (this._pendingWriteBytes || 0) - unaccounted);
            if (this._needDrain && !this.destroyed && !this.writableFinished && this.writableLength < this.writableHighWaterMark) {
              this._needDrain = false;
              this.emit('drain');
            }
          });
          if (needsDrain) return false;
        }
        if (!ret) {
          this._needDrain = true;
          this.socket.once('drain', () => {
            if (this._needDrain && !this.destroyed && !this.writableFinished) {
              this._needDrain = false;
              this.emit('drain');
            }
          });
        }
        return ret;
      }
      if (!this.socket && !this.destroyed) {
        const b = typeof data === 'string' ? Buffer.from(data, 'latin1') : data;
        this._queuedBuffers.push(b);
        this._queuedBytes = (this._queuedBytes || 0) + b.byteLength;
        if (typeof cb === 'function') queueMicrotask(() => cb(null));
        if (this._queuedBytes >= this.writableHighWaterMark) {
          this._needDrain = true;
          return false;
        }
        return true;
      }
      if (typeof cb === 'function') queueMicrotask(() => cb(null));
      return false;
    }

    _sendHead(knownLength) {
      if (this.headersSent) return;
      this.headersSent = true;
      if (this._setDefaultHeaders && !this.hasHeader('content-length') && !this.hasHeader('transfer-encoding')) {
        if (typeof knownLength === 'number') {
          if (knownLength > 0 || (this.method !== 'GET' && this.method !== 'HEAD' && this.method !== 'DELETE' && this.method !== 'OPTIONS' && this.method !== 'TRACE')) {
            if (!this._hdrMap) this._hdrMap = new Map();
            this._hdrMap.set('content-length', { name: 'Content-Length', value: String(knownLength) });
          }
          this.chunkedEncoding = false;
        } else if (this.method !== 'GET' && this.method !== 'HEAD' && this.method !== 'OPTIONS' && this.method !== 'TRACE' && this.method !== 'CONNECT') {
          if (!this._hdrMap) this._hdrMap = new Map();
          this._hdrMap.set('transfer-encoding', { name: 'Transfer-Encoding', value: 'chunked' });
          this.chunkedEncoding = true;
        }
      } else if (/chunked/i.test(String(this.getHeader('transfer-encoding') || ''))) {
        this.chunkedEncoding = true;
      }

      let head = `${this.method} ${this._proxyRequestTarget || this.path} HTTP/1.1\r\n`;
      if (this._rawArrayHeaders) {
        const emittedLower = new Set();
        for (const [k, v] of this._rawArrayHeaders) {
          head += `${k}: ${v}\r\n`;
          emittedLower.add(k.toLowerCase());
        }
        if (this._hdrMap) for (const [lower, { name, value }] of this._hdrMap.entries()) {
          if (emittedLower.has(lower)) continue;
          if (Array.isArray(value)) {
            for (const v of value) head += `${name}: ${v}\r\n`;
          } else {
            head += `${name}: ${value}\r\n`;
          }
        }
      } else {
        const uniqueSet = this._uniqueHeaders;
        if (this._hdrMap) for (const [lower, { name, value }] of this._hdrMap.entries()) {
          if (Array.isArray(value)) {
            if (uniqueSet && uniqueSet.has(lower)) {
              head += `${name}: ${value.join(lower === 'cookie' ? '; ' : ', ')}\r\n`;
            } else {
              for (const v of value) head += `${name}: ${v}\r\n`;
            }
          } else {
            head += `${name}: ${value}\r\n`;
          }
        }
      }
      if (this._defaultConnectionHeader && !this.hasHeader('connection') && (!this._removedHeaders || !this._removedHeaders.has('connection')) && !(this._rawArrayHeaders && this._rawArrayHeaders.some(([k]) => k.toLowerCase() === 'connection'))) {
        head += `Connection: ${this._defaultConnectionHeader}\r\n`;
      }
      head += '\r\n';
      this._writeRaw(head);
    }

    flushHeaders() { this._sendHead(undefined); }
    _implicitHeader() { this._sendHead(undefined); }

    write(chunk, encoding, cb) {
      if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (chunk === null) {
        throw makeErr('ERR_STREAM_NULL_VALUES', 'May not write null values to stream', TypeError);
      }
      if (this.writableEnded) {
        const err = makeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
        if (typeof cb === 'function') queueMicrotask(() => cb(err));
        else queueMicrotask(() => this.emit('error', err));
        return false;
      }
      if (!this.headersSent) this._sendHead(undefined);
      const buf = toBuf(chunk, encoding);
      if (this.strictContentLength && this.hasHeader('content-length')) {
        const expected = Number(this.getHeader('content-length'));
        if (Number.isFinite(expected) && this._bytesWritten + buf.byteLength > expected) {
          throw makeErr('ERR_HTTP_CONTENT_LENGTH_MISMATCH', `Request body larger than content-length header`);
        }
      }
      if (buf.byteLength === 0) {
        if (typeof cb === 'function') {
          if (this.socket && !this.socket.destroyed && typeof this.socket.write === 'function') {
            this.socket.write(Buffer.alloc(0), cb);
          } else {
            queueMicrotask(() => cb(null));
          }
        }
        return true;
      }
      this._bytesWritten += buf.byteLength;
      if (this.chunkedEncoding) {
        this._writeRaw(`${buf.byteLength.toString(16)}\r\n`);
        this._writeRaw(buf);
        return this._writeRaw('\r\n', cb);
      }
      return this._writeRaw(buf, cb);
    }

    end(chunk, encoding, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = undefined; encoding = undefined; }
      else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (this.writableEnded) {
        if (chunk !== undefined && chunk !== null) {
          const err = makeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
          if (typeof cb === 'function') queueMicrotask(() => cb(err));
          queueMicrotask(() => this.emit('error', err));
        } else if (typeof cb === 'function') {
          const err = makeErr('ERR_STREAM_ALREADY_FINISHED', 'Cannot call end after a stream was finished');
          queueMicrotask(() => cb(err));
        }
        return this;
      }
      const buf = (chunk !== undefined && chunk !== null) ? toBuf(chunk, encoding) : null;
      const chunkLen = buf ? buf.byteLength : 0;
      if (this.strictContentLength && this.hasHeader('content-length')) {
        const expected = Number(this.getHeader('content-length'));
        if (Number.isFinite(expected) && this._bytesWritten + chunkLen !== expected) {
          throw makeErr('ERR_HTTP_CONTENT_LENGTH_MISMATCH', `Request body length does not match content-length header`);
        }
      }
      if (typeof cb === 'function') this.once('finish', cb);
      this.writableEnded = true;
      if (chunkLen > 0) this._bytesWritten += chunkLen;
      if (!this.headersSent) this._sendHead(chunkLen);
      if (buf && buf.byteLength > 0) {
        if (this.chunkedEncoding) {
          this._writeRaw(`${buf.byteLength.toString(16)}\r\n`);
          this._writeRaw(buf);
          this._writeRaw('\r\n');
        } else {
          this._writeRaw(buf);
        }
      }
      if (this.chunkedEncoding) {
        let tail = '0\r\n';
        if (this._trailers) {
          for (const [k, v] of this._trailers) tail += `${k}: ${v}\r\n`;
        }
        tail += '\r\n';
        this._writeRaw(tail);
      }
      this.finished = true;
      queueMicrotask(() => {
        this.writableFinished = true;
        this.emit('finish');
      });
      return this;
    }

    setNoDelay(noDelay) {
      this._pendingNoDelay = noDelay;
      if (this.socket && typeof this.socket.setNoDelay === 'function') this.socket.setNoDelay(noDelay);
      return this;
    }
    setSocketKeepAlive(enable, delay) {
      this._pendingKeepAlive = [enable, delay];
      if (this.socket && typeof this.socket.setKeepAlive === 'function') this.socket.setKeepAlive(enable, delay);
      return this;
    }

    abort() {
      if (this.aborted) return;
      this.aborted = true;
      if (this._res && !this._res.complete && !this._res.aborted) {
        this._res.aborted = true;
        this._res.emit('aborted');
        if (this._res.listenerCount('error') > 0) {
          this._res.emit('error', makeErr('ECONNRESET', 'aborted'));
        }
      }
      const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
      sched(() => this.emit('abort'));
      this.destroy();
    }

    destroy(err) {
      if (this.destroyed) return this;
      this.destroyed = true;
      if (this._tunnelSocket) {
        const ts = this._tunnelSocket;
        this._tunnelSocket = null;
        try { if (!ts.destroyed) ts.destroy(); } catch {}
      }
      if (err) this.errored = err;
      if (this._res && !this._res.destroyed) {
        this._res._abortSignal();
        if (!this.aborted && !this._res.complete && this._res.listenerCount('error') > 0) {
          this._res.destroy(makeErr('ECONNRESET', 'aborted'));
        } else {
          this._res.destroy();
        }
      }
      if (!this.aborted && this._agent && this._agentKey && this._agent.requests && this._agent.requests[this._agentKey]) {
        const q = this._agent.requests[this._agentKey];
        const qi = q.indexOf(this);
        if (qi >= 0) {
          q.splice(qi, 1);
          if (q.length === 0) delete this._agent.requests[this._agentKey];
        }
      }
      const abortSocketHangUp = Boolean(this.aborted && !this._responseEmitted && !this._completedCleanly && this.socket && !this.socket.connecting && (this.socket.remotePort > 0 || this.socket._fd >= 0) && this.listenerCount('error') > 0);
      const emitErr = err || (((this.socket || this.writableEnded) && !this._responseEmitted && !this.aborted && !this._completedCleanly) || abortSocketHangUp ? makeErr('ECONNRESET', 'socket hang up') : null);
      if (emitErr && !this.errored) this.errored = emitErr;
      if (this.socket) {
        const sock = this.socket;
        const savingConnectingForKeepAlive = Boolean(!err && this._agent && this._agent.keepAlive && this._agentKey && !sock.destroyed && sock.connecting && !this._responseEmitted);
        if (this._sockOnClose) { sock.removeListener('close', this._sockOnClose); this._sockOnClose = null; }
        if (this._sockOnErr && (!this.aborted || err || savingConnectingForKeepAlive)) { sock.removeListener('error', this._sockOnErr); this._sockOnErr = null; }
        if (this._sockOnData) { sock.removeListener('data', this._sockOnData); this._sockOnData = null; }
        if (this._sockOnEnd) { sock.removeListener('end', this._sockOnEnd); this._sockOnEnd = null; }
        if (this._onSockTimeout && this._sockTimeoutAttached) { sock.removeListener('timeout', this._onSockTimeout); this._sockTimeoutAttached = false; }
        if (sock._httpMessage === this) sock._httpMessage = null;
        if (savingConnectingForKeepAlive) {
          const agent = this._agent;
          const key = this._agentKey;
          const connOpts = this._connOpts;
          if (Array.isArray(sock._writeQueue)) { sock._writeQueue.length = 0; sock._writeOffset = 0; }
          if (agent.sockets[key]) {
            const idx = agent.sockets[key].indexOf(sock);
            if (idx >= 0) agent.sockets[key].splice(idx, 1);
            if (agent.sockets[key].length === 0) delete agent.sockets[key];
          }
          if (!agent.freeSockets[key]) agent.freeSockets[key] = [];
          if (agent.freeSockets[key].length < agent.maxFreeSockets) {
            agent.keepSocketAlive(sock);
            agent.freeSockets[key].push(sock);
            sock._homeIdleErrListener = () => {
              agent.removeSocket(sock, connOpts);
              if (!sock.destroyed) sock.destroy();
            };
            sock._homeIdleCloseListener = () => agent.removeSocket(sock, connOpts);
            sock.on('error', sock._homeIdleErrListener);
            sock.once('close', sock._homeIdleCloseListener);
          } else {
            sock.destroy();
          }
          agent._drainQueue(key);
        } else {
          if (sock.listenerCount('error') === 0) sock.on('error', () => {});
          if (this._agent && this._agentKey) {
            const agent = this._agent;
            const connOpts = this._connOpts;
            if (sock.destroyed) queueMicrotask(() => agent.removeSocket(sock, connOpts));
            else sock.once('close', () => agent.removeSocket(sock, connOpts));
          }
          if (!sock.destroyed) sock.destroy();
        }
      }
      const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
      sched(() => {
        if (emitErr && !this._errorEmitted) {
          this._errorEmitted = true;
          this.emit('error', emitErr);
        }
        this._emitCloseOnce();
      });
      return this;
    }
  }

  let emittedHttpDebugWarn = false;
  function maybeWarnHttpDebug() {
    if (emittedHttpDebugWarn) return;
    const raw = globalThis.process && globalThis.process.env && globalThis.process.env.NODE_DEBUG;
    if (typeof raw === 'string' && raw.split(/[,\s]+/).some((t) => t.toLowerCase() === 'http')) {
      emittedHttpDebugWarn = true;
      if (typeof globalThis.process.emitWarning === 'function') {
        globalThis.process.emitWarning(
          "Setting the NODE_DEBUG environment variable to 'http' can expose sensitive data (such as passwords, tokens and authentication headers) in the resulting log.",
          'SecurityWarning'
        );
      }
    }
  }

  function createServer(opts, listener) {
    maybeWarnHttpDebug();
    return new HttpServerImpl(opts, listener);
  }

  function request(input, options, cb) {
    maybeWarnHttpDebug();
    return new ClientRequest(input, options, cb);
  }

  function get(input, options, cb) {
    const req = request(input, options, cb);
    req.end();
    return req;
  }

  const parsersPool = { max: 1000 };

  const httpMod = {
    METHODS,
    STATUS_CODES,
    Agent,
    globalAgent,
    Server: HttpServer,
    ServerResponse,
    IncomingMessage,
    OutgoingMessage,
    ClientRequest,
    createServer,
    request,
    get,
    maxHeaderSize: (() => {
      let sz = 16384;
      const parseFlagList = (arr, isExecArgv) => {
        if (!Array.isArray(arr)) return;
        for (let i = 0; i < arr.length; i++) {
          const a = arr[i];
          if (typeof a === 'string' && a.startsWith('--max-http-header-size=')) {
            const rawVal = a.slice('--max-http-header-size='.length);
            const v = Number(rawVal);
            if (Number.isFinite(v) && v >= 0 && rawVal.trim().length > 0) sz = v;
            else if (isExecArgv && globalThis.process && typeof globalThis.process.exit === 'function') {
              try { globalThis.process.stderr.write(`bad option: ${a}\n`); } catch {}
              globalThis.process.exit(9);
            }
          } else if (a === '--max-http-header-size' && i + 1 < arr.length) {
            const rawVal = String(arr[i + 1]);
            const v = Number(rawVal);
            if (Number.isFinite(v) && v >= 0 && rawVal.trim().length > 0) sz = v;
            else if (isExecArgv && globalThis.process && typeof globalThis.process.exit === 'function') {
              try { globalThis.process.stderr.write(`bad option: --max-http-header-size=${rawVal}\n`); } catch {}
              globalThis.process.exit(9);
            }
          }
        }
      };
      const nodeOpts = globalThis.process && globalThis.process.env && typeof globalThis.process.env.NODE_OPTIONS === 'string'
        ? globalThis.process.env.NODE_OPTIONS.trim()
        : '';
      if (nodeOpts) parseFlagList(nodeOpts.split(/\s+/), false);
      const ea = globalThis.process && Array.isArray(globalThis.process.execArgv) ? globalThis.process.execArgv : null;
      if (ea) parseFlagList(ea, true);
      return sz;
    })(),
    setMaxIdleHTTPParsers(max) {
      if (typeof max !== 'number') {
        throw makeErr('ERR_INVALID_ARG_TYPE', `The "max" argument must be of type number.${fmtHttpReceived(max)}`, TypeError);
      }
      if (!Number.isInteger(max) || max < 1) {
        throw makeErr('ERR_OUT_OF_RANGE', `The value of "max" is out of range. It must be an integer >= 1. Received ${max}`, RangeError);
      }
      parsersPool.max = max;
    },
    validateHeaderName,
    validateHeaderValue,
    isValidHeaderName: checkIsHttpToken,
    isValidHeaderValue(val) {
      return typeof val === 'string' && !hasInvalidHeaderChar(val);
    },
    setGlobalProxyFromEnv(proxyEnv) {
      const envObj = proxyEnv === undefined ? (globalThis.process ? globalThis.process.env : {}) : proxyEnv;
      if (envObj === null || typeof envObj !== 'object' || Array.isArray(envObj)) {
        throw makeErr('ERR_INVALID_ARG_TYPE', 'The "proxyEnv" argument must be of type object.', TypeError);
      }
      for (const k of ['http_proxy', 'HTTP_PROXY', 'https_proxy', 'HTTPS_PROXY']) {
        if (typeof envObj[k] === 'string' && envObj[k].length > 0) {
          parseAndValidateProxyUrl(envObj[k], true);
        }
      }
      const prevHttpProxyEnv = httpMod.globalAgent ? httpMod.globalAgent.proxyEnv : null;
      const httpsModRef = builtins.https;
      const prevHttpsProxyEnv = (httpsModRef && httpsModRef.globalAgent) ? httpsModRef.globalAgent.proxyEnv : null;
      const copy = Object.assign({}, envObj);
      if (httpMod.globalAgent) httpMod.globalAgent.proxyEnv = copy;
      if (httpsModRef && httpsModRef.globalAgent) httpsModRef.globalAgent.proxyEnv = copy;
      return function restoreGlobalProxy() {
        if (httpMod.globalAgent) httpMod.globalAgent.proxyEnv = prevHttpProxyEnv;
        if (httpsModRef && httpsModRef.globalAgent) httpsModRef.globalAgent.proxyEnv = prevHttpsProxyEnv;
      };
    },
    get WebSocket() { return globalThis.WebSocket; },
    get CloseEvent() { return globalThis.CloseEvent; },
    get MessageEvent() { return globalThis.MessageEvent; },
    websocketMask(source, mask, output, offset, length) {
      if (!ArrayBuffer.isView(source) || !ArrayBuffer.isView(mask) || !ArrayBuffer.isView(output)) {
        const err = new TypeError('websocketMask requires Buffer or Uint8Array arguments.');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      const s = new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
      const m = new Uint8Array(mask.buffer, mask.byteOffset, mask.byteLength);
      const o = new Uint8Array(output.buffer, output.byteOffset, output.byteLength);
      const off = offset === undefined ? 0 : offset | 0;
      const len = length === undefined ? s.length : length | 0;
      for (let i = 0; i < len; i++) o[off + i] = s[i] ^ m[i & 3];
    },
    websocketUnmask(buffer, mask) {
      if (!ArrayBuffer.isView(buffer) || !ArrayBuffer.isView(mask)) {
        const err = new TypeError('websocketUnmask requires Buffer or Uint8Array arguments.');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      const b = new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength);
      const m = new Uint8Array(mask.buffer, mask.byteOffset, mask.byteLength);
      for (let i = 0; i < b.length; i++) b[i] ^= m[i & 3];
    },
  };
  if (builtins.http && typeof builtins.http === 'object') {
    const prevKeys = Object.keys(builtins.http);
    for (let i = 0; i < prevKeys.length; i++) {
      const k = prevKeys[i];
      if (!(k in httpMod)) httpMod[k] = builtins.http[k];
    }
  }

  builtins.http = httpMod;
  builtins['node:http'] = httpMod;
  builtins._http_agent = builtins['node:_http_agent'] = { Agent, globalAgent };
  builtins._http_common = builtins['node:_http_common'] = {
    methods: METHODS,
    CRLF: '\r\n',
    chunkExpression: /(?:^|\W)chunked(?:$|\W)/i,
    parsers: parsersPool,
    _checkIsHttpToken: checkIsHttpToken,
    _checkInvalidHeaderChar: checkInvalidHeaderChar,
  };
  builtins._http_client = builtins['node:_http_client'] = { ClientRequest };
  builtins._http_incoming = builtins['node:_http_incoming'] = { IncomingMessage };
  builtins._http_outgoing = builtins['node:_http_outgoing'] = { OutgoingMessage, validateHeaderName, validateHeaderValue };
  builtins._http_server = builtins['node:_http_server'] = { Server: HttpServer, ServerResponse, STATUS_CODES };
};
