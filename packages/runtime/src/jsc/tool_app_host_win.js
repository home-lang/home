// Home Standalone Application Runtime — Native Windows Host Bootstrap (`home.exe`).
// Wires Win32 filesystem, Winsock2 HTTP/1.1 server, std.http.Client TLS fetch,
// CreateProcessW + anonymous pipes, timers, native O(N) Buffer codecs, SQLite,
// crypto, and zlib into `Bun.*`, `Home.*`, and `node:*` built-in modules.
(function () {
  'use strict';

  globalThis.global = globalThis;

  const winNowMs = globalThis.__win_now_ms;
  const winWriteStd = globalThis.__win_write_std;
  const winExit = globalThis.__win_exit;
  const winCwd = globalThis.__win_cwd;
  const winChdir = globalThis.__win_chdir;
  const winOsInfo = globalThis.__win_os_info;
  const winKillPid = globalThis.__win_kill_pid;
  const winHttpServe = globalThis.__win_http_serve;
  const winHttpFinish = globalThis.__win_http_finish;
  const winHttpStreamStart = globalThis.__win_http_stream_start;
  const winHttpStreamChunk = globalThis.__win_http_stream_chunk;
  const winHttpStreamEnd = globalThis.__win_http_stream_end;
  const winHttpStreamOpen = globalThis.__win_http_stream_open;
  const winHttpStop = globalThis.__win_http_stop;
  const winListenOpen = globalThis.__win_listen_open;
  const winListenClose = globalThis.__win_listen_close;
  const winSecretGet = globalThis.__win_secret_get;
  const winSecretSet = globalThis.__win_secret_set;
  const winSecretDelete = globalThis.__win_secret_delete;
  const winFetchStart = globalThis.__win_fetch_start;
  const winFetchPoll = globalThis.__win_fetch_poll;
  const winFsStat = globalThis.__win_fs_stat;
  const winFsReaddir = globalThis.__win_fs_readdir;
  const winFsReadFile = globalThis.__win_fs_read_file;
  const winFsWriteFile = globalThis.__win_fs_write_file;
  const winFsMkdir = globalThis.__win_fs_mkdir;
  const winFsUnlink = globalThis.__win_fs_unlink;
  const winFsRmdir = globalThis.__win_fs_rmdir;
  const winFsRename = globalThis.__win_fs_rename;
  const winFsCopy = globalThis.__win_fs_copy;
  const winFsRealpath = globalThis.__win_fs_realpath;
  const winFsStatfs = globalThis.__win_fs_statfs;
  const winFsOpen = globalThis.__win_fs_open;
  const winFsPread = globalThis.__win_fs_pread;
  const winFsPwrite = globalThis.__win_fs_pwrite;
  const winFsClose = globalThis.__win_fs_close;
  const winSpawn = globalThis.__win_spawn;
  const winProcPoll = globalThis.__win_proc_poll;
  const winPipeRead = globalThis.__win_pipe_read;
  const winPipeWrite = globalThis.__win_pipe_write;
  const winBufIndexOf = globalThis.__win_buf_index_of;
  const winBufToString = globalThis.__win_buf_to_string;
  const winBufFromString = globalThis.__win_buf_from_string;
  const winGc = globalThis.__win_gc;
  const winSetEventTick = globalThis.__win_set_event_tick;
  const winSetExitHooks = globalThis.__win_set_exit_hooks;
  const rawArgvJson = globalThis.__win_argv_json || '[]';
  const rawEnvJson = globalThis.__win_env_json || '[]';

  const nativeRandomBytes = globalThis.__home_tool_random_bytes;
  const nativeSha256 = globalThis.__home_tool_sha256;
  const nativeCryptoHash = globalThis.__home_tool_crypto_hash;
  const nativeCryptoHmac = globalThis.__home_tool_crypto_hmac;
  const nativeCryptoPbkdf2 = globalThis.__home_tool_crypto_pbkdf2;
  const nativeCryptoHkdf = globalThis.__home_tool_crypto_hkdf;
  const nativeCryptoTimingSafeEqual = globalThis.__home_tool_crypto_timing_safe_equal;
  const nativeCryptoAesGcm = globalThis.__home_tool_crypto_aes_gcm;
  const nativeCryptoEd25519 = globalThis.__home_tool_crypto_ed25519;
  const nativeGzip = globalThis.__home_tool_gzip;
  const nativeMarkdown = globalThis.__home_tool_markdown_render;
  const nativeSqlite = globalThis.__home_tool_sqlite;
  const sqliteFactory = globalThis.__home_tool_sqlite_factory;

  const cleanupKeys = [
    '__win_now_ms', '__win_write_std', '__win_exit', '__win_cwd', '__win_chdir',
    '__win_os_info', '__win_kill_pid', '__win_http_serve', '__win_http_finish',
    '__win_http_stream_start', '__win_http_stream_chunk', '__win_http_stream_end', '__win_http_stream_open',
    '__win_http_stop', '__win_listen_open', '__win_listen_close',
    '__win_secret_get', '__win_secret_set', '__win_secret_delete',
    '__win_fetch_start', '__win_fetch_poll', '__win_fs_stat', '__win_fs_readdir', '__win_fs_read_file',
    '__win_fs_write_file', '__win_fs_mkdir', '__win_fs_unlink', '__win_fs_rmdir', '__win_fs_rename',
    '__win_fs_copy', '__win_fs_realpath', '__win_fs_statfs', '__win_fs_open', '__win_fs_pread',
    '__win_fs_pwrite', '__win_fs_close', '__win_spawn', '__win_proc_poll', '__win_pipe_read',
    '__win_pipe_write', '__win_buf_index_of', '__win_buf_to_string', '__win_buf_from_string',
    '__win_gc', '__win_set_event_tick', '__win_set_exit_hooks', '__win_argv_json', '__win_env_json',
    '__home_tool_random_bytes', '__home_tool_sha256', '__home_tool_crypto_hash',
    '__home_tool_crypto_hmac', '__home_tool_crypto_pbkdf2', '__home_tool_crypto_hkdf',
    '__home_tool_crypto_timing_safe_equal', '__home_tool_crypto_aes_gcm', '__home_tool_crypto_ed25519',
    '__home_tool_gzip', '__home_tool_markdown_render', '__home_tool_sqlite',
    '__home_tool_sqlite_factory',
  ];
  for (let i = 0; i < cleanupKeys.length; i++) {
    try { delete globalThis[cleanupKeys[i]]; } catch {}
  }

  // -------------------------------------------------------------------------
  // EventEmitter
  // -------------------------------------------------------------------------
  class EventEmitter {
    constructor() {
      this._events = Object.create(null);
      this._maxListeners = 10;
    }
    setMaxListeners(n) { this._maxListeners = n; return this; }
    getMaxListeners() { return this._maxListeners; }
    on(event, listener) {
      if (typeof listener !== 'function') throw new TypeError('listener must be a function');
      (this._events[event] || (this._events[event] = [])).push(listener);
      return this;
    }
    addListener(event, listener) { return this.on(event, listener); }
    prependListener(event, listener) {
      if (typeof listener !== 'function') throw new TypeError('listener must be a function');
      (this._events[event] || (this._events[event] = [])).unshift(listener);
      return this;
    }
    once(event, listener) {
      const wrapped = (...args) => {
        this.off(event, wrapped);
        listener.apply(this, args);
      };
      wrapped._orig = listener;
      return this.on(event, wrapped);
    }
    off(event, listener) {
      const list = this._events[event];
      if (!list) return this;
      this._events[event] = list.filter(fn => fn !== listener && fn._orig !== listener);
      if (this._events[event].length === 0) delete this._events[event];
      return this;
    }
    removeListener(event, listener) { return this.off(event, listener); }
    removeAllListeners(event) {
      if (event !== undefined) delete this._events[event];
      else this._events = Object.create(null);
      return this;
    }
    listeners(event) { return (this._events[event] || []).slice(); }
    listenerCount(event) { return (this._events[event] || []).length; }
    eventNames() { return Object.keys(this._events); }
    emit(event, ...args) {
      const list = this._events[event];
      if (!list || list.length === 0) {
        if (event === 'error') {
          const err = args[0] instanceof Error ? args[0] : new Error(String(args[0] || 'Unhandled error'));
          throw err;
        }
        return false;
      }
      const copy = list.slice();
      for (let i = 0; i < copy.length; i++) copy[i].apply(this, args);
      return true;
    }
  }
  EventEmitter.EventEmitter = EventEmitter;
  EventEmitter.default = EventEmitter;

  // -------------------------------------------------------------------------
  // Native O(N) Buffer
  // -------------------------------------------------------------------------
  function encToCode(enc, forgiving) {
    if (enc === undefined || (forgiving && (typeof enc !== 'string' || enc === ''))) return 0;
    if (typeof enc !== 'string') return -1;
    switch (enc.toLowerCase()) {
      case 'utf8': case 'utf-8': return 0;
      case 'hex': return 1;
      case 'base64': return 2;
      case 'base64url': return 3;
      case 'ascii': return 4;
      case 'latin1': case 'binary': return 5;
      case 'utf16le': case 'utf-16le': case 'ucs2': case 'ucs-2': return 6;
      default: return -1;
    }
  }

  class Buffer extends Uint8Array {
    static isBuffer(obj) { return obj instanceof Buffer; }
    static isEncoding(enc) { return encToCode(enc, false) >= 0; }
    static alloc(size, fill, enc) {
      const n = Math.max(0, Math.trunc(Number(size) || 0));
      const b = new Buffer(n);
      if (fill !== undefined && n > 0) b.fill(fill, 0, n, enc);
      return b;
    }
    static allocUnsafe(size) { return new Buffer(Math.max(0, Math.trunc(Number(size) || 0))); }
    static allocUnsafeSlow(size) { return Buffer.allocUnsafe(size); }
    static from(value, encodingOrOffset, length) {
      if (typeof value === 'string') {
        const code = encToCode(encodingOrOffset, true);
        const u8 = winBufFromString(value, code >= 0 ? code : 0);
        Object.setPrototypeOf(u8, Buffer.prototype);
        return u8;
      }
      if (value instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && value instanceof SharedArrayBuffer)) {
        const off = encodingOrOffset ? Math.trunc(Number(encodingOrOffset)) : 0;
        const len = length !== undefined ? Math.trunc(Number(length)) : value.byteLength - off;
        return new Buffer(value, off, len);
      }
      if (ArrayBuffer.isView(value)) {
        const out = new Buffer(value.byteLength);
        out.set(new Uint8Array(value.buffer, value.byteOffset, value.byteLength));
        return out;
      }
      if (Array.isArray(value) || (value && typeof value.length === 'number')) {
        const out = new Buffer(value.length);
        for (let i = 0; i < value.length; i++) out[i] = value[i] & 0xff;
        return out;
      }
      if (value && typeof value === 'object' && value.type === 'Buffer' && Array.isArray(value.data)) {
        return Buffer.from(value.data);
      }
      throw new TypeError('The first argument must be a string, Buffer, ArrayBuffer, Array, or TypedArray');
    }
    static byteLength(value, enc) {
      if (typeof value === 'string') {
        const code = encToCode(enc, true);
        if (code === 4 || code === 5) return value.length;
        if (code === 6) return value.length * 2;
        if (code === 1) return Math.floor(value.length / 2);
        return winBufFromString(value, code >= 0 ? code : 0).byteLength;
      }
      if (ArrayBuffer.isView(value) || value instanceof ArrayBuffer) return value.byteLength;
      return 0;
    }
    static concat(list, totalLength) {
      if (!Array.isArray(list)) throw new TypeError('list must be an Array');
      let len = totalLength;
      if (len === undefined) {
        len = 0;
        for (let i = 0; i < list.length; i++) len += list[i].byteLength;
      }
      const out = new Buffer(len);
      let off = 0;
      for (let i = 0; i < list.length && off < len; i++) {
        const c = list[i];
        const view = c instanceof Uint8Array ? c : new Uint8Array(c.buffer, c.byteOffset, c.byteLength);
        const take = Math.min(view.byteLength, len - off);
        out.set(view.subarray(0, take), off);
        off += take;
      }
      return out;
    }
    static compare(a, b) {
      const len = Math.min(a.byteLength, b.byteLength);
      for (let i = 0; i < len; i++) {
        if (a[i] !== b[i]) return a[i] < b[i] ? -1 : 1;
      }
      return a.byteLength === b.byteLength ? 0 : (a.byteLength < b.byteLength ? -1 : 1);
    }
    toString(enc, start, end) {
      const code = encToCode(enc, true);
      const s = start === undefined ? 0 : Math.max(0, Math.min(this.byteLength, Math.trunc(Number(start)) || 0));
      const e = end === undefined ? this.byteLength : Math.max(0, Math.min(this.byteLength, Math.trunc(Number(end)) || 0));
      if (e <= s) return '';
      return winBufToString(this, s, e, code >= 0 ? code : 0);
    }
    toJSON() { return { type: 'Buffer', data: Array.from(this) }; }
    write(str, offset, length, enc) {
      if (typeof offset === 'string') { enc = offset; offset = 0; length = this.byteLength; }
      else if (typeof length === 'string') { enc = length; length = this.byteLength - (offset || 0); }
      const off = Math.max(0, Math.trunc(Number(offset) || 0));
      const maxLen = Math.min(length === undefined ? this.byteLength - off : Math.max(0, Math.trunc(Number(length) || 0)), Math.max(0, this.byteLength - off));
      if (maxLen <= 0) return 0;
      const code = encToCode(enc, true);
      const bytes = winBufFromString(String(str), code >= 0 ? code : 0);
      const n = Math.min(bytes.byteLength, maxLen);
      this.set(bytes.subarray(0, n), off);
      return n;
    }
    copy(target, targetStart, sourceStart, sourceEnd) {
      const ts = Math.max(0, Math.trunc(Number(targetStart) || 0));
      const ss = Math.max(0, Math.trunc(Number(sourceStart) || 0));
      const se = sourceEnd === undefined ? this.byteLength : Math.min(this.byteLength, Math.trunc(Number(sourceEnd) || 0));
      const count = Math.max(0, Math.min(se - ss, target.byteLength - ts));
      if (count > 0) target.set(this.subarray(ss, ss + count), ts);
      return count;
    }
    equals(other) { return Buffer.compare(this, other) === 0; }
    compare(other) { return Buffer.compare(this, other); }
    subarray(start, end) {
      const s = super.subarray(start, end);
      Object.setPrototypeOf(s, Buffer.prototype);
      return s;
    }
    slice(start, end) { return this.subarray(start, end); }
    indexOf(value, byteOffset, enc) { return bufSearch(this, value, byteOffset, enc, false); }
    lastIndexOf(value, byteOffset, enc) { return bufSearch(this, value, byteOffset, enc, true); }
    includes(value, byteOffset, enc) { return bufSearch(this, value, byteOffset, enc, false) !== -1; }
    readUInt8(o = 0) { return this[o]; }
    readUInt16LE(o = 0) { return this[o] | (this[o + 1] << 8); }
    readUInt16BE(o = 0) { return (this[o] << 8) | this[o + 1]; }
    readUInt32LE(o = 0) { return (this[o] | (this[o + 1] << 8) | (this[o + 2] << 16) | (this[o + 3] << 24)) >>> 0; }
    readUInt32BE(o = 0) { return ((this[o] << 24) | (this[o + 1] << 16) | (this[o + 2] << 8) | this[o + 3]) >>> 0; }
    readInt32LE(o = 0) { return this[o] | (this[o + 1] << 8) | (this[o + 2] << 16) | (this[o + 3] << 24); }
    readInt32BE(o = 0) { return (this[o] << 24) | (this[o + 1] << 16) | (this[o + 2] << 8) | this[o + 3]; }
    writeUInt8(v, o = 0) { this[o] = v & 0xff; return o + 1; }
    writeUInt16LE(v, o = 0) { this[o] = v & 0xff; this[o + 1] = (v >>> 8) & 0xff; return o + 2; }
    writeUInt32LE(v, o = 0) { this[o] = v & 0xff; this[o + 1] = (v >>> 8) & 0xff; this[o + 2] = (v >>> 16) & 0xff; this[o + 3] = (v >>> 24) & 0xff; return o + 4; }
    writeUInt32BE(v, o = 0) { this[o] = (v >>> 24) & 0xff; this[o + 1] = (v >>> 16) & 0xff; this[o + 2] = (v >>> 8) & 0xff; this[o + 3] = v & 0xff; return o + 4; }
  }

  function bufSearch(haystack, value, byteOffset, enc, reverse) {
    if (typeof byteOffset === 'string') { enc = byteOffset; byteOffset = undefined; }
    let needle;
    if (typeof value === 'number') needle = new Uint8Array([value & 0xff]);
    else if (typeof value === 'string') needle = Buffer.from(value, enc || 'utf8');
    else if (ArrayBuffer.isView(value)) needle = value instanceof Uint8Array ? value : new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
    else return -1;
    let pos = byteOffset === undefined ? (reverse ? haystack.byteLength : 0) : +byteOffset;
    if (Number.isNaN(pos)) pos = reverse ? haystack.byteLength : 0;
    pos = Math.trunc(pos);
    if (pos < 0) pos += haystack.byteLength;
    if (pos < 0 && !reverse) pos = 0;
    return winBufIndexOf(haystack, needle, pos, reverse);
  }

  globalThis.Buffer = Buffer;

  function encodeUtf8(str) { return winBufFromString(String(str), 0); }
  function decodeUtf8(bytes) {
    if (!bytes || bytes.byteLength === 0) return '';
    const v = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    return winBufToString(v, 0, v.byteLength, 0);
  }
  function toUint8(val) {
    if (val === null || val === undefined) return new Uint8Array(0);
    if (val instanceof Uint8Array) return val;
    if (ArrayBuffer.isView(val)) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
    if (val instanceof ArrayBuffer) return new Uint8Array(val);
    if (typeof val === 'string') return encodeUtf8(val);
    return encodeUtf8(String(val));
  }
  function concatUint8(chunks) {
    let total = 0;
    for (let i = 0; i < chunks.length; i++) total += chunks[i].byteLength;
    const out = new Uint8Array(total);
    let off = 0;
    for (let i = 0; i < chunks.length; i++) {
      const c = chunks[i];
      out.set(c instanceof Uint8Array ? c : new Uint8Array(c.buffer, c.byteOffset, c.byteLength), off);
      off += c.byteLength;
    }
    return out;
  }

  if (typeof globalThis.TextEncoder !== 'function') {
    globalThis.TextEncoder = class TextEncoder {
      constructor() { this.encoding = 'utf-8'; }
      encode(input = '') { return encodeUtf8(String(input)); }
      encodeInto(src, dest) {
        const bytes = encodeUtf8(String(src));
        const n = Math.min(bytes.byteLength, dest.byteLength);
        dest.set(bytes.subarray(0, n));
        return { read: n, written: n };
      }
    };
  }
  if (typeof globalThis.TextDecoder !== 'function') {
    globalThis.TextDecoder = class TextDecoder {
      constructor(label = 'utf-8') { this.encoding = String(label || 'utf-8').toLowerCase(); }
      decode(input) {
        if (!input) return '';
        const u8 = input instanceof Uint8Array ? input : ArrayBuffer.isView(input) ? new Uint8Array(input.buffer, input.byteOffset, input.byteLength) : new Uint8Array(input);
        return decodeUtf8(u8);
      }
    };
  }

  if (typeof globalThis.atob !== 'function') {
    globalThis.atob = s => Buffer.from(String(s), 'base64').toString('latin1');
  }
  if (typeof globalThis.btoa !== 'function') {
    globalThis.btoa = s => Buffer.from(String(s), 'latin1').toString('base64');
  }

  // -------------------------------------------------------------------------
  // Timers & Event Loop Scheduling
  // -------------------------------------------------------------------------
  let nextTimerId = 1;
  const timers = new Map();
  const microQueue = [];
  const activeFetches = new Map();
  const activeProcs = new Set();

  function makeTimerHandle(id, ref) {
    return {
      _id: id,
      _ref: ref,
      ref() { const t = timers.get(id); if (t) t.ref = true; return this; },
      unref() { const t = timers.get(id); if (t) t.ref = false; return this; },
      hasRef() { const t = timers.get(id); return Boolean(t && t.ref); },
      [Symbol.toPrimitive]() { return id; },
    };
  }

  globalThis.setTimeout = function setTimeout(fn, delay, ...args) {
    const id = nextTimerId++;
    const ms = Math.max(0, Number(delay) || 0);
    timers.set(id, { id, fn, args, due: winNowMs() + ms, interval: 0, ref: true });
    return makeTimerHandle(id, true);
  };
  globalThis.clearTimeout = function clearTimeout(h) {
    const id = h && typeof h === 'object' ? h._id : Number(h);
    timers.delete(id);
  };
  globalThis.setInterval = function setInterval(fn, delay, ...args) {
    const id = nextTimerId++;
    const ms = Math.max(1, Number(delay) || 1);
    timers.set(id, { id, fn, args, due: winNowMs() + ms, interval: ms, ref: true });
    return makeTimerHandle(id, true);
  };
  globalThis.clearInterval = globalThis.clearTimeout;
  globalThis.setImmediate = function setImmediate(fn, ...args) {
    return Reflect.apply(globalThis.setTimeout, undefined, [fn, 0].concat(args));
  };
  globalThis.clearImmediate = globalThis.clearTimeout;
  if (typeof globalThis.queueMicrotask !== 'function') {
    globalThis.queueMicrotask = function queueMicrotask(fn) {
      Promise.resolve().then(fn);
    };
  }

  // -------------------------------------------------------------------------
  // Console & Process
  // -------------------------------------------------------------------------
  const startTimeMs = winNowMs();
  const osInfoBoot = winOsInfo() || {};
  const parsedArgv = (() => { try { return JSON.parse(rawArgvJson); } catch { return ['home.exe']; } })();
  const envValues = Object.create(null);
  try {
    const pairs = JSON.parse(rawEnvJson);
    for (let i = 0; i < pairs.length; i++) envValues[pairs[i][0]] = pairs[i][1];
  } catch {}
  // Windows variable names ignore case: the shell sets `Path`, scripts read `PATH`.
  function envKey(target, key) {
    if (typeof key !== 'string' || key in target) return key;
    const upper = key.toUpperCase();
    const found = Object.keys(target).find(name => name.toUpperCase() === upper);
    return found === undefined ? key : found;
  }
  const envObj = new Proxy(envValues, {
    get(target, key) { return target[envKey(target, key)]; },
    has(target, key) { return envKey(target, key) in target; },
    set(target, key, value) { target[envKey(target, key)] = String(value); return true; },
    deleteProperty(target, key) { delete target[envKey(target, key)]; return true; },
    getOwnPropertyDescriptor(target, key) {
      return Object.getOwnPropertyDescriptor(target, envKey(target, key));
    },
  });

  function formatArg(a) {
    if (typeof a === 'string') return a;
    if (a instanceof Error) return a.stack || `${a.name}: ${a.message}`;
    if (a === null) return 'null';
    if (a === undefined) return 'undefined';
    if (typeof a === 'object') {
      try { return JSON.stringify(a); } catch { return String(a); }
    }
    return String(a);
  }
  function formatArgs(args) { return args.map(formatArg).join(' '); }

  globalThis.console = {
    log(...args) { winWriteStd(1, formatArgs(args) + '\n'); },
    info(...args) { winWriteStd(1, formatArgs(args) + '\n'); },
    debug(...args) { winWriteStd(1, formatArgs(args) + '\n'); },
    warn(...args) { winWriteStd(2, formatArgs(args) + '\n'); },
    error(...args) { winWriteStd(2, formatArgs(args) + '\n'); },
    trace(...args) { winWriteStd(2, 'Trace: ' + formatArgs(args) + '\n' + (new Error().stack || '') + '\n'); },
    dir(obj) { winWriteStd(1, formatArg(obj) + '\n'); },
    time() {},
    timeEnd() {},
    assert(cond, ...args) { if (!cond) winWriteStd(2, 'Assertion failed: ' + formatArgs(args) + '\n'); },
  };

  const processEmitter = new EventEmitter();
  const procObj = Object.assign(processEmitter, {
    argv: parsedArgv,
    argv0: parsedArgv[0] || 'home.exe',
    execArgv: [],
    execPath: osInfoBoot.execPath || parsedArgv[0] || 'home.exe',
    pid: osInfoBoot.pid || 1,
    ppid: 1,
    platform: 'win32',
    arch: osInfoBoot.arch || 'x64',
    version: 'v22.0.0',
    versions: { node: '22.0.0', home: '0.2.0', v8: '0.0.0' },
    env: envObj,
    exitCode: undefined,
    cwd() { return winCwd(); },
    chdir(dir) {
      if (!winChdir(String(dir))) throw makeErrnoError('ENOENT', 'chdir', String(dir));
    },
    exit(code) {
      const c = code === undefined ? (Number(procObj.exitCode) || 0) : (Number(code) || 0);
      try { procObj.emit('exit', c); } catch {}
      winExit(c);
    },
    kill(pid, signal) {
      const sig = signal === 0 ? 0 : 15;
      const rc = winKillPid(Number(pid), sig);
      if (rc !== 0) throw makeErrnoError(rc === -3 ? 'ESRCH' : 'EPERM', 'kill', String(pid));
      return true;
    },
    nextTick(fn, ...args) {
      microQueue.push(() => fn(...args));
      Promise.resolve().then(drainMicroQueue);
    },
    uptime() { return (winNowMs() - startTimeMs) / 1000; },
    hrtime: Object.assign(function hrtime(prev) {
      const ms = winNowMs();
      let sec = Math.floor(ms / 1000);
      let ns = Math.floor((ms % 1000) * 1e6);
      if (prev) {
        sec -= prev[0];
        ns -= prev[1];
        if (ns < 0) { sec -= 1; ns += 1e9; }
      }
      return [sec, ns];
    }, { bigint() { return BigInt(Math.floor(winNowMs() * 1e6)); } }),
    memoryUsage() { return { rss: 0, heapTotal: 0, heapUsed: 0, external: 0, arrayBuffers: 0 }; },
    stdout: {
      isTTY: false,
      write(chunk) { winWriteStd(1, typeof chunk === 'string' ? chunk : toUint8(chunk)); return true; },
    },
    stderr: {
      isTTY: false,
      write(chunk) { winWriteStd(2, typeof chunk === 'string' ? chunk : toUint8(chunk)); return true; },
    },
    stdin: new EventEmitter(),
  });
  globalThis.process = procObj;
  globalThis.performance = globalThis.performance || {
    now() { return winNowMs() - startTimeMs; },
    timeOrigin: startTimeMs,
  };

  function drainMicroQueue() {
    while (microQueue.length > 0) {
      const fn = microQueue.shift();
      fn();
    }
  }

  function makeErrnoError(code, syscall, targetPath, msg) {
    const err = new Error(msg || `${code}: ${syscall}${targetPath ? ` '${targetPath}'` : ''}`);
    err.code = code;
    err.syscall = syscall;
    if (targetPath !== undefined) err.path = targetPath;
    return err;
  }

  function mimeForPath(p) {
    const idx = String(p || '').lastIndexOf('.');
    const ext = idx >= 0 ? p.slice(idx + 1).toLowerCase() : '';
    switch (ext) {
      case 'html': case 'htm': return 'text/html; charset=utf-8';
      case 'js': case 'mjs': case 'cjs': return 'application/javascript; charset=utf-8';
      case 'css': return 'text/css; charset=utf-8';
      case 'json': return 'application/json; charset=utf-8';
      case 'svg': return 'image/svg+xml';
      case 'png': return 'image/png';
      case 'jpg': case 'jpeg': return 'image/jpeg';
      case 'webp': return 'image/webp';
      case 'avif': return 'image/avif';
      case 'heic': return 'image/heic';
      case 'heif': return 'image/heif';
      case 'gif': return 'image/gif';
      case 'ico': return 'image/x-icon';
      case 'mp4': return 'video/mp4';
      case 'webm': return 'video/webm';
      case 'woff': return 'font/woff';
      case 'woff2': return 'font/woff2';
      case 'ttf': return 'font/ttf';
      case 'txt': case 'md': case 'log': return 'text/plain; charset=utf-8';
      case 'xml': return 'application/xml; charset=utf-8';
      case 'wasm': return 'application/wasm';
      case 'pdf': return 'application/pdf';
      case 'zip': return 'application/zip';
      default: return 'application/octet-stream';
    }
  }

  // -------------------------------------------------------------------------
  // URL / URLSearchParams (fallback if engine doesn't provide them)
  // -------------------------------------------------------------------------
  if (typeof globalThis.URLSearchParams !== 'function') {
    class URLSearchParams {
      constructor(init) {
        this._list = [];
        if (typeof init === 'string') {
          const s = init.startsWith('?') ? init.slice(1) : init;
          if (s.length > 0) {
            for (const part of s.split('&')) {
              const eq = part.indexOf('=');
              const k = decodeURIComponent((eq >= 0 ? part.slice(0, eq) : part).replace(/\+/g, ' '));
              const v = decodeURIComponent((eq >= 0 ? part.slice(eq + 1) : '').replace(/\+/g, ' '));
              this._list.push([k, v]);
            }
          }
        } else if (Array.isArray(init)) {
          for (const pair of init) this._list.push([String(pair[0]), String(pair[1])]);
        } else if (init && typeof init === 'object') {
          for (const k of Object.keys(init)) this._list.push([k, String(init[k])]);
        }
      }
      append(k, v) { this._list.push([String(k), String(v)]); }
      set(k, v) {
        const key = String(k);
        let replaced = false;
        this._list = this._list.filter(([ek]) => {
          if (ek !== key) return true;
          if (!replaced) { replaced = true; return false; }
          return false;
        });
        this._list.push([key, String(v)]);
      }
      get(k) { const f = this._list.find(([ek]) => ek === String(k)); return f ? f[1] : null; }
      getAll(k) { return this._list.filter(([ek]) => ek === String(k)).map(([, v]) => v); }
      has(k) { return this._list.some(([ek]) => ek === String(k)); }
      delete(k) { this._list = this._list.filter(([ek]) => ek !== String(k)); }
      entries() { return this._list[Symbol.iterator](); }
      keys() { return this._list.map(([k]) => k)[Symbol.iterator](); }
      values() { return this._list.map(([, v]) => v)[Symbol.iterator](); }
      forEach(cb, thisArg) { for (const [k, v] of this._list) cb.call(thisArg, v, k, this); }
      [Symbol.iterator]() { return this.entries(); }
      toString() {
        return this._list.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');
      }
    }
    globalThis.URLSearchParams = URLSearchParams;
  }

  if (typeof globalThis.URL !== 'function') {
    class URL {
      constructor(input, base) {
        let str = String(input);
        if (base !== undefined) {
          const b = base instanceof URL ? base : new URL(String(base));
          if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(str)) {
            if (str.startsWith('//')) str = b.protocol + str;
            else if (str.startsWith('/')) str = b.origin + str;
            else {
              const dir = b.pathname.slice(0, b.pathname.lastIndexOf('/') + 1);
              str = b.origin + dir + str;
            }
          }
        }
        const m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)(?:\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(str);
        if (!m) throw new TypeError(`Invalid URL: ${str}`);
        this.protocol = m[1].toLowerCase();
        const auth = m[2] || '';
        const at = auth.lastIndexOf('@');
        const hostport = at >= 0 ? auth.slice(at + 1) : auth;
        const colon = hostport.lastIndexOf(':');
        if (colon >= 0 && !hostport.endsWith(']')) {
          this.hostname = hostport.slice(0, colon);
          this.port = hostport.slice(colon + 1);
        } else {
          this.hostname = hostport;
          this.port = '';
        }
        this.host = this.port ? `${this.hostname}:${this.port}` : this.hostname;
        this.origin = this.protocol === 'file:' ? 'null' : `${this.protocol}//${this.host}`;
        this.pathname = m[3] || (this.host ? '/' : '');
        this.search = m[4] || '';
        this.hash = m[5] || '';
        this.searchParams = new globalThis.URLSearchParams(this.search);
      }
      get href() {
        const q = this.searchParams.toString();
        const qs = q ? `?${q}` : '';
        return `${this.protocol}${this.host ? `//${this.host}` : ''}${this.pathname}${qs}${this.hash}`;
      }
      toString() { return this.href; }
      toJSON() { return this.href; }
    }
    globalThis.URL = URL;
  }

  // -------------------------------------------------------------------------
  // Web Primitives: DOMException / AbortSignal / AbortController / Headers / ReadableStream / Blob / Request / Response
  // -------------------------------------------------------------------------
  if (typeof globalThis.DOMException !== 'function') {
    const DOM_EXCEPTION_CODES = {
      IndexSizeError: 1, HierarchyRequestError: 3, WrongDocumentError: 4,
      InvalidCharacterError: 5, NoModificationAllowedError: 7, NotFoundError: 8,
      NotSupportedError: 9, InvalidStateError: 11, SyntaxError: 12,
      InvalidModificationError: 13, NamespaceError: 14, InvalidAccessError: 15,
      SecurityError: 18, NetworkError: 19, AbortError: 20, URLMismatchError: 21,
      QuotaExceededError: 22, TimeoutError: 23, DataCloneError: 25,
    };
    class DOMException extends Error {
      constructor(message = '', name = 'Error') {
        super(String(message));
        this.name = String(name);
        this.code = DOM_EXCEPTION_CODES[this.name] || 0;
      }
    }
    globalThis.DOMException = DOMException;
  }
  if (typeof globalThis.AbortSignal !== 'function') {
    class AbortSignal extends EventEmitter {
      constructor() {
        super();
        this.aborted = false;
        this.reason = undefined;
        this.onabort = null;
      }
      addEventListener(type, fn, opts) { if (opts && opts.once) this.once(type, fn); else this.on(type, fn); }
      removeEventListener(type, fn) { this.off(type, fn); }
      throwIfAborted() { if (this.aborted) throw this.reason; }
      _abort(reason) {
        if (this.aborted) return;
        this.aborted = true;
        if (reason !== undefined) this.reason = reason;
        else this.reason = new globalThis.DOMException('The operation was aborted.', 'AbortError');
        const ev = { type: 'abort', target: this };
        if (typeof this.onabort === 'function') { try { this.onabort(ev); } catch {} }
        this.emit('abort', ev);
      }
      static abort(reason) { const s = new AbortSignal(); s._abort(reason); return s; }
      static timeout(ms) {
        const s = new AbortSignal();
        const t = setTimeout(() => {
          s._abort(new globalThis.DOMException(`The operation timed out after ${ms}ms`, 'TimeoutError'));
        }, Math.max(1, Number(ms) || 1));
        if (t && typeof t.unref === 'function') t.unref();
        return s;
      }
      static any(signals) {
        const list = Array.from(signals || []);
        const combined = new AbortSignal();
        for (let i = 0; i < list.length; i++) {
          if (list[i] && list[i].aborted) {
            combined._abort(list[i].reason);
            return combined;
          }
        }
        const cleanups = [];
        const onAbort = (src) => () => {
          for (let i = 0; i < cleanups.length; i++) cleanups[i]();
          cleanups.length = 0;
          combined._abort(src.reason);
        };
        for (let i = 0; i < list.length; i++) {
          const src = list[i];
          if (!src || typeof src.addEventListener !== 'function') continue;
          const fn = onAbort(src);
          src.addEventListener('abort', fn, { once: true });
          cleanups.push(() => {
            if (typeof src.removeEventListener === 'function') src.removeEventListener('abort', fn);
          });
        }
        return combined;
      }
    }
    globalThis.AbortSignal = AbortSignal;
  } else {
    if (typeof globalThis.AbortSignal.timeout !== 'function') {
      globalThis.AbortSignal.timeout = function (ms) {
        const c = new AbortController();
        const t = setTimeout(() => {
          c.abort(new globalThis.DOMException(`The operation timed out after ${ms}ms`, 'TimeoutError'));
        }, Math.max(1, Number(ms) || 1));
        if (t && typeof t.unref === 'function') t.unref();
        return c.signal;
      };
    }
    if (typeof globalThis.AbortSignal.any !== 'function') {
      globalThis.AbortSignal.any = function (signals) {
        const list = Array.from(signals || []);
        const c = new AbortController();
        for (let i = 0; i < list.length; i++) {
          if (list[i] && list[i].aborted) {
            c.abort(list[i].reason);
            return c.signal;
          }
        }
        const cleanups = [];
        const onAbort = (src) => () => {
          for (let i = 0; i < cleanups.length; i++) cleanups[i]();
          cleanups.length = 0;
          c.abort(src.reason);
        };
        for (let i = 0; i < list.length; i++) {
          const src = list[i];
          if (!src || typeof src.addEventListener !== 'function') continue;
          const fn = onAbort(src);
          src.addEventListener('abort', fn, { once: true });
          cleanups.push(() => {
            if (typeof src.removeEventListener === 'function') src.removeEventListener('abort', fn);
          });
        }
        return c.signal;
      };
    }
  }
  if (typeof globalThis.AbortController !== 'function') {
    globalThis.AbortController = class AbortController {
      constructor() { this.signal = new globalThis.AbortSignal(); }
      abort(reason) { this.signal._abort(reason); }
    };
  }

  class HomeHeaders {
    constructor(init) {
      this._map = new Map();
      this._cookies = [];
      if (!init) return;
      if (init instanceof HomeHeaders) {
        init.forEach((v, k) => this.append(k, v));
      } else if (Array.isArray(init)) {
        for (let i = 0; i < init.length; i++) {
          if (Array.isArray(init[i]) && init[i].length >= 2) this.append(init[i][0], init[i][1]);
        }
      } else if (typeof init === 'object') {
        for (const k of Object.keys(init)) this.append(k, init[k]);
      }
    }
    append(name, value) {
      const k = String(name).toLowerCase();
      const v = String(value);
      if (k === 'set-cookie') { this._cookies.push(v); return; }
      const existing = this._map.get(k);
      this._map.set(k, existing === undefined ? v : `${existing}, ${v}`);
    }
    set(name, value) {
      const k = String(name).toLowerCase();
      const v = String(value);
      if (k === 'set-cookie') { this._cookies = [v]; return; }
      this._map.set(k, v);
    }
    get(name) {
      const k = String(name).toLowerCase();
      if (k === 'set-cookie') return this._cookies.length ? this._cookies.join(', ') : null;
      const v = this._map.get(k);
      return v === undefined ? null : v;
    }
    getSetCookie() { return this._cookies.slice(); }
    has(name) {
      const k = String(name).toLowerCase();
      return k === 'set-cookie' ? this._cookies.length > 0 : this._map.has(k);
    }
    delete(name) {
      const k = String(name).toLowerCase();
      if (k === 'set-cookie') this._cookies = [];
      else this._map.delete(k);
    }
    forEach(cb, thisArg) {
      this._map.forEach((v, k) => cb.call(thisArg, v, k, this));
      for (let i = 0; i < this._cookies.length; i++) cb.call(thisArg, this._cookies[i], 'set-cookie', this);
    }
    entries() {
      const out = [];
      this._map.forEach((v, k) => out.push([k, v]));
      for (let i = 0; i < this._cookies.length; i++) out.push(['set-cookie', this._cookies[i]]);
      return out[Symbol.iterator]();
    }
    keys() { return Array.from(this.entries(), p => p[0])[Symbol.iterator](); }
    values() { return Array.from(this.entries(), p => p[1])[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
    toPairs() { return Array.from(this.entries()); }
  }
  globalThis.Headers = HomeHeaders;

  class HomeReadableStream {
    constructor(underlyingSource = {}) {
      this._queue = [];
      this._closed = false;
      this._errored = false;
      this._error = null;
      this._waiters = [];
      this._locked = false;
      this._source = underlyingSource;
      this._pulling = false;
      const controller = {
        enqueue: chunk => {
          if (this._closed || this._errored) return;
          if (this._waiters.length > 0) this._waiters.shift().resolve({ value: chunk, done: false });
          else this._queue.push(chunk);
        },
        close: () => {
          if (this._closed || this._errored) return;
          this._closed = true;
          while (this._waiters.length > 0) this._waiters.shift().resolve({ value: undefined, done: true });
        },
        error: err => {
          if (this._closed || this._errored) return;
          this._errored = true;
          this._error = err;
          while (this._waiters.length > 0) this._waiters.shift().reject(err);
        },
      };
      this._controller = controller;
      if (typeof underlyingSource.start === 'function') {
        try { Promise.resolve(underlyingSource.start(controller)).catch(e => controller.error(e)); }
        catch (e) { controller.error(e); }
      }
    }
    get locked() { return this._locked; }
    _triggerPull() {
      if (this._pulling || this._closed || this._errored || typeof this._source.pull !== 'function') return;
      this._pulling = true;
      Promise.resolve(this._source.pull(this._controller)).then(() => { this._pulling = false; }, e => { this._pulling = false; this._controller.error(e); });
    }
    _readNext() {
      if (this._queue.length > 0) return Promise.resolve({ value: this._queue.shift(), done: false });
      if (this._errored) return Promise.reject(this._error);
      if (this._closed) return Promise.resolve({ value: undefined, done: true });
      this._triggerPull();
      return new Promise((resolve, reject) => this._waiters.push({ resolve, reject }));
    }
    cancel(reason) {
      this._closed = true;
      this._queue.length = 0;
      while (this._waiters.length > 0) this._waiters.shift().resolve({ value: undefined, done: true });
      if (typeof this._source.cancel === 'function') {
        try { return Promise.resolve(this._source.cancel(reason)); } catch (e) { return Promise.reject(e); }
      }
      return Promise.resolve();
    }
    getReader() {
      if (this._locked) throw new TypeError('ReadableStream is locked');
      this._locked = true;
      const self = this;
      return {
        read() { return self._readNext(); },
        releaseLock() { self._locked = false; },
        cancel(reason) { self._locked = false; return self.cancel(reason); },
      };
    }
    [Symbol.asyncIterator]() {
      const reader = this.getReader();
      return {
        next() { return reader.read(); },
        return() { reader.releaseLock(); return Promise.resolve({ value: undefined, done: true }); },
        [Symbol.asyncIterator]() { return this; },
      };
    }
  }
  globalThis.ReadableStream = HomeReadableStream;

  class HomeBlob {
    constructor(parts = [], options = {}) {
      const chunks = [];
      for (let i = 0; i < parts.length; i++) {
        const p = parts[i];
        if (p instanceof HomeBlob) chunks.push(p._bytes);
        else chunks.push(toUint8(p));
      }
      this._bytes = concatUint8(chunks);
      this.type = options && options.type ? String(options.type).toLowerCase() : '';
    }
    get size() { return this._bytes.byteLength; }
    async arrayBuffer() { return this._bytes.slice().buffer; }
    async bytes() { return new Uint8Array(this._bytes); }
    async text() { return decodeUtf8(this._bytes); }
    stream() {
      const data = this._bytes;
      return new HomeReadableStream({ start(c) { if (data.byteLength > 0) c.enqueue(data); c.close(); } });
    }
  }
  globalThis.Blob = HomeBlob;

  class BunFile {
    constructor(filePath, options) {
      this._path = String(filePath);
      this._type = options && options.type ? String(options.type) : mimeForPath(this._path);
      this._isBunFile = true;
    }
    get name() { return this._path; }
    get type() { return this._type; }
    get size() {
      const st = winFsStat(this._path);
      return st && !st.error ? st.size : 0;
    }
    async exists() {
      const st = winFsStat(this._path);
      return Boolean(st && !st.error && st.isFile);
    }
    async bytes() { return fsMod.readFileSync(this._path); }
    async arrayBuffer() {
      const b = fsMod.readFileSync(this._path);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }
    async text() { return fsMod.readFileSync(this._path, 'utf8'); }
    async json() { return JSON.parse(await this.text()); }
    stream() {
      const p = this._path;
      return new HomeReadableStream({
        start(c) {
          try {
            const b = fsMod.readFileSync(p);
            if (b.byteLength > 0) c.enqueue(b);
            c.close();
          } catch (e) { c.error(e); }
        },
      });
    }
  }

  async function collectBodyBytes(body) {
    if (body === null || body === undefined) return new Uint8Array(0);
    if (typeof body === 'string') return encodeUtf8(body);
    if (body instanceof Uint8Array) return body;
    if (ArrayBuffer.isView(body)) return new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
    if (body instanceof ArrayBuffer) return new Uint8Array(body);
    if (body instanceof BunFile) return body.bytes();
    if (body instanceof HomeBlob) return body.bytes();
    if (body && typeof body.getReader === 'function') {
      const reader = body.getReader();
      const chunks = [];
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        if (value !== undefined && value !== null) chunks.push(toUint8(value));
      }
      return concatUint8(chunks);
    }
    return encodeUtf8(String(body));
  }

  class HomeRequest {
    constructor(input, init = {}) {
      if (input instanceof HomeRequest) {
        this.url = input.url;
        this.method = (init.method || input.method || 'GET').toUpperCase();
        this.headers = new HomeHeaders(init.headers || input.headers);
        this._body = init.body !== undefined ? init.body : input._body;
      } else {
        this.url = String(input);
        this.method = (init.method || 'GET').toUpperCase();
        this.headers = new HomeHeaders(init.headers);
        this._body = init.body !== undefined ? init.body : null;
      }
      this.signal = init.signal || null;
      this.bodyUsed = false;
    }
    get body() {
      if (this._body === null || this._body === undefined) return null;
      if (this._body && typeof this._body.getReader === 'function') return this._body;
      if (this._body instanceof BunFile) return this._body.stream();
      const bytes = toUint8(this._body);
      return new HomeReadableStream({ start(c) { if (bytes.byteLength > 0) c.enqueue(bytes); c.close(); } });
    }
    async bytes() { this.bodyUsed = true; return collectBodyBytes(this._body); }
    async arrayBuffer() { const b = await this.bytes(); return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength); }
    async text() { return decodeUtf8(await this.bytes()); }
    async json() { return JSON.parse(await this.text()); }
    async blob() { return new HomeBlob([await this.bytes()], { type: this.headers.get('content-type') || '' }); }
    async formData() { return parseFormDataBytesWin(await this.bytes(), this.headers.get('content-type') || ''); }
    clone() { return new HomeRequest(this.url, { method: this.method, headers: this.headers, body: this._body, signal: this.signal }); }
  }
  globalThis.Request = HomeRequest;

  class HomeFile extends HomeBlob {
    constructor(parts, name, opts = {}) {
      super(parts, opts);
      this.name = String(name ?? '');
      this.lastModified = opts.lastModified !== undefined ? Number(opts.lastModified) : Date.now();
    }
  }
  globalThis.File = HomeFile;

  class HomeFormData {
    constructor() { this._entries = []; }
    append(k, v, filename) {
      const val = (v instanceof HomeBlob && filename !== undefined) ? new HomeFile([v], filename, { type: v.type }) : (v instanceof HomeBlob ? v : String(v));
      this._entries.push([String(k), val]);
    }
    set(k, v, filename) {
      const key = String(k);
      this._entries = this._entries.filter(([ek]) => ek !== key);
      this.append(key, v, filename);
    }
    delete(k) { const key = String(k); this._entries = this._entries.filter(([ek]) => ek !== key); }
    get(k) { const key = String(k); const f = this._entries.find(([ek]) => ek === key); return f ? f[1] : null; }
    getAll(k) { const key = String(k); return this._entries.filter(([ek]) => ek === key).map(([, v]) => v); }
    has(k) { const key = String(k); return this._entries.some(([ek]) => ek === key); }
    entries() { return this._entries[Symbol.iterator](); }
    keys() { return this._entries.map(([k]) => k)[Symbol.iterator](); }
    values() { return this._entries.map(([, v]) => v)[Symbol.iterator](); }
    forEach(cb, thisArg) { for (const [k, v] of this._entries) cb.call(thisArg, v, k, this); }
    [Symbol.iterator]() { return this.entries(); }
  }
  // The engine's own FormData only accepts its own Blob and File, and would turn
  // the ones above into strings, so the three always come from here together.
  globalThis.FormData = HomeFormData;

  function serializeFormDataWin(fd) {
    const boundary = '----HomeFormBoundary' + Math.random().toString(36).slice(2) + Date.now().toString(36);
    const chunks = [];
    for (const [k, v] of fd.entries()) {
      const safeName = String(k).replace(/"/g, '%22');
      if (v && typeof v === 'object' && v._bytes instanceof Uint8Array) {
        const fname = String(v.name || 'blob').replace(/"/g, '%22');
        const ctype = v.type || 'application/octet-stream';
        chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${safeName}"; filename="${fname}"\r\nContent-Type: ${ctype}\r\n\r\n`));
        chunks.push(v._bytes);
        chunks.push(encodeUtf8('\r\n'));
      } else {
        chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${safeName}"\r\n\r\n${String(v)}\r\n`));
      }
    }
    chunks.push(encodeUtf8(`--${boundary}--\r\n`));
    return { bytes: concatUint8(chunks), contentType: `multipart/form-data; boundary=${boundary}` };
  }

  function parseFormDataBytesWin(bytes, contentType) {
    const fd = new globalThis.FormData();
    const ct = String(contentType || '');
    if (ct.toLowerCase().includes('application/x-www-form-urlencoded')) {
      const params = new URLSearchParams(decodeUtf8(bytes));
      for (const [k, v] of params.entries()) fd.append(k, v);
      return fd;
    }
    const bMatch = /boundary=(?:"([^"]+)"|([^;\s]+))/i.exec(ct);
    if (!bMatch) return fd;
    const boundary = bMatch[1] || bMatch[2];
    const delim = encodeUtf8('--' + boundary);
    const buf = Buffer.from(bytes);
    let pos = buf.indexOf(delim);
    while (pos !== -1) {
      let partStart = pos + delim.length;
      if (buf[partStart] === 45 && buf[partStart + 1] === 45) break;
      if (buf[partStart] === 13 && buf[partStart + 1] === 10) partStart += 2;
      else if (buf[partStart] === 10) partStart += 1;
      const nextPos = buf.indexOf(delim, partStart);
      if (nextPos === -1) break;
      let partEnd = nextPos;
      if (partEnd >= 2 && buf[partEnd - 2] === 13 && buf[partEnd - 1] === 10) partEnd -= 2;
      else if (partEnd >= 1 && buf[partEnd - 1] === 10) partEnd -= 1;
      const part = buf.subarray(partStart, partEnd);
      let hdrEnd = part.indexOf(Buffer.from('\r\n\r\n'));
      let sepLen = 4;
      if (hdrEnd === -1) { hdrEnd = part.indexOf(Buffer.from('\n\n')); sepLen = 2; }
      if (hdrEnd !== -1) {
        const hdrText = part.subarray(0, hdrEnd).toString('utf8');
        const bodySlice = part.subarray(hdrEnd + sepLen);
        const nameMatch = /name="([^"]*)"/i.exec(hdrText);
        if (nameMatch) {
          const fieldName = nameMatch[1];
          const fileMatch = /filename="([^"]*)"/i.exec(hdrText);
          if (fileMatch) {
            const typeMatch = /content-type:\s*([^\r\n]+)/i.exec(hdrText);
            fd.append(fieldName, new globalThis.File([bodySlice], fileMatch[1], { type: typeMatch ? typeMatch[1].trim() : 'application/octet-stream' }));
          } else {
            fd.append(fieldName, bodySlice.toString('utf8'));
          }
        }
      }
      pos = nextPos;
    }
    return fd;
  }

  class HomeResponse {
    constructor(body = null, init = {}) {
      this.status = init.status !== undefined ? Number(init.status) : 200;
      this.statusText = init.statusText !== undefined ? String(init.statusText) : '';
      this.headers = new HomeHeaders(init.headers);
      this.url = init.url ? String(init.url) : '';
      this.redirected = Boolean(init.redirected);
      this.type = 'basic';
      this.bodyUsed = false;
      this._body = body;
      if (body instanceof BunFile) {
        this._filePath = body._path;
        if (!this.headers.has('content-type') && body.type) this.headers.set('content-type', body.type);
      } else if (typeof body === 'string' && !this.headers.has('content-type')) {
        this.headers.set('content-type', 'text/plain; charset=utf-8');
      }
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    get body() {
      if (this._body === null || this._body === undefined) return null;
      if (this._body && typeof this._body.getReader === 'function') return this._body;
      if (this._body instanceof BunFile) return this._body.stream();
      const bytes = toUint8(this._body);
      return new HomeReadableStream({ start(c) { if (bytes.byteLength > 0) c.enqueue(bytes); c.close(); } });
    }
    async bytes() { this.bodyUsed = true; return collectBodyBytes(this._body); }
    async arrayBuffer() { const b = await this.bytes(); return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength); }
    async text() { return decodeUtf8(await this.bytes()); }
    async json() { return JSON.parse(await this.text()); }
    async blob() { return new HomeBlob([await this.bytes()], { type: this.headers.get('content-type') || '' }); }
    clone() { return new HomeResponse(this._body, { status: this.status, statusText: this.statusText, headers: this.headers, url: this.url }); }
    static json(data, init = {}) {
      const headers = new HomeHeaders(init.headers);
      if (!headers.has('content-type')) headers.set('content-type', 'application/json; charset=utf-8');
      return new HomeResponse(JSON.stringify(data), { ...init, headers });
    }
    static redirect(url, status = 302) {
      return new HomeResponse(null, { status, headers: { location: String(url) } });
    }
  }
  globalThis.Response = HomeResponse;

  // -------------------------------------------------------------------------
  // Native TLS fetch()
  // -------------------------------------------------------------------------
  globalThis.fetch = async function fetch(input, init = {}) {
    const req = input instanceof HomeRequest ? (init && Object.keys(init).length ? new HomeRequest(input, init) : input) : new HomeRequest(input, init);
    const signal = init.signal || req.signal || null;
    if (signal && signal.aborted) throw signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });

    const redirect = String((init && init.redirect) || req.redirect || 'follow').toLowerCase();
    const decompress = !(init && init.decompress === false);
    let bodyBytes = null;
    if (req._body !== null && req._body !== undefined) {
      if (req._body instanceof globalThis.FormData || (req._body && typeof req._body.entries === 'function' && typeof req._body.append === 'function' && !(req._body instanceof HomeHeaders))) {
        const ser = serializeFormDataWin(req._body);
        bodyBytes = ser.bytes;
        if (!req.headers.has('content-type')) req.headers.set('content-type', ser.contentType);
      } else {
        bodyBytes = await collectBodyBytes(req._body);
      }
    }
    const id = winFetchStart(req.method, req.url, JSON.stringify(req.headers.toPairs()), bodyBytes, redirect === 'follow', decompress);
    if (id < 0) throw new TypeError(`fetch failed to start for ${req.url}`);

    return new Promise((resolve, reject) => {
      const resolveWrapped = redirect === 'error'
        ? (resp) => {
            if (resp && resp.status >= 300 && resp.status < 400) {
              reject(new TypeError('fetch failed: redirect not allowed (redirect: error)'));
            } else {
              resolve(resp);
            }
          }
        : resolve;
      const entry = { id, resolve: resolveWrapped, reject, settled: false, onAbort: null };
      if (signal) {
        entry.onAbort = () => {
          if (entry.settled) return;
          entry.settled = true;
          activeFetches.delete(id);
          reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
        };
        signal.addEventListener('abort', entry.onAbort, { once: true });
      }
      activeFetches.set(id, entry);
    });
  };

  // -------------------------------------------------------------------------
  // node:path (win32 default + posix)
  // -------------------------------------------------------------------------
  function normalizeSlashes(p, sep) {
    return sep === '\\' ? p.replace(/\//g, '\\') : p.replace(/\\/g, '/');
  }
  function makePathMod(isWin) {
    const sep = isWin ? '\\' : '/';
    const delimiter = isWin ? ';' : ':';
    const isSep = ch => ch === '/' || (isWin && ch === '\\');

    function isAbsolute(p) {
      if (typeof p !== 'string' || p.length === 0) return false;
      if (isWin) {
        if (p.length >= 2 && /[a-zA-Z]/.test(p[0]) && p[1] === ':') return p.length === 2 || isSep(p[2]);
        return isSep(p[0]);
      }
      return p[0] === '/';
    }

    function normalize(p) {
      if (typeof p !== 'string') throw new TypeError('Path must be a string');
      if (p.length === 0) return '.';
      const s = normalizeSlashes(p, sep);
      let prefix = '';
      let rest = s;
      if (isWin) {
        if (s.startsWith('\\\\')) { prefix = '\\\\'; rest = s.slice(2); }
        else if (/^[a-zA-Z]:\\/.test(s)) { prefix = s.slice(0, 3); rest = s.slice(3); }
        else if (/^[a-zA-Z]:/.test(s)) { prefix = s.slice(0, 2); rest = s.slice(2); }
        else if (s.startsWith('\\')) { prefix = '\\'; rest = s.slice(1); }
      } else if (s.startsWith('/')) {
        prefix = '/';
        rest = s.slice(1);
      }
      const trailing = rest.length > 0 && rest.endsWith(sep);
      const parts = rest.split(sep);
      const stack = [];
      for (let i = 0; i < parts.length; i++) {
        const part = parts[i];
        if (!part || part === '.') continue;
        if (part === '..') {
          if (stack.length > 0 && stack[stack.length - 1] !== '..') stack.pop();
          else if (!prefix) stack.push('..');
        } else {
          stack.push(part);
        }
      }
      const joined = stack.join(sep);
      if (!prefix && !joined) return trailing ? `.${sep}` : '.';
      return prefix + joined + (trailing && joined ? sep : '');
    }

    function join(...paths) {
      const parts = [];
      for (let i = 0; i < paths.length; i++) {
        const p = paths[i];
        if (typeof p !== 'string') throw new TypeError('Path must be a string');
        if (p.length > 0) parts.push(p);
      }
      if (parts.length === 0) return '.';
      return normalize(parts.join(sep));
    }

    function resolve(...paths) {
      let resolved = '';
      for (let i = paths.length - 1; i >= 0; i--) {
        const p = paths[i];
        if (typeof p !== 'string') throw new TypeError('Path must be a string');
        if (!p) continue;
        resolved = resolved ? `${p}${sep}${resolved}` : p;
        if (isAbsolute(p)) break;
      }
      if (!isAbsolute(resolved)) {
        const cwd = isWin ? winCwd() : '/';
        resolved = resolved ? `${cwd}${sep}${resolved}` : cwd;
      }
      const norm = normalize(resolved);
      if (norm.length > 1 && norm.endsWith(sep) && !(isWin && /^[a-zA-Z]:\\$/.test(norm))) {
        return norm.slice(0, -1);
      }
      return norm;
    }

    function dirname(p) {
      if (typeof p !== 'string') throw new TypeError('Path must be a string');
      if (p.length === 0) return '.';
      let end = p.length;
      while (end > 1 && isSep(p[end - 1])) end--;
      if (isWin && end === 2 && /[a-zA-Z]/.test(p[0]) && p[1] === ':') return p.slice(0, 3);
      let idx = end - 1;
      while (idx >= 0 && !isSep(p[idx])) idx--;
      if (idx < 0) return '.';
      if (idx === 0) return p[0];
      if (isWin && idx === 2 && /[a-zA-Z]/.test(p[0]) && p[1] === ':') return p.slice(0, 3);
      return p.slice(0, idx);
    }

    function basename(p, ext) {
      if (typeof p !== 'string') throw new TypeError('Path must be a string');
      let end = p.length;
      while (end > 0 && isSep(p[end - 1])) end--;
      let start = end;
      while (start > 0 && !isSep(p[start - 1])) start--;
      let base = p.slice(start, end);
      if (ext && base.endsWith(ext)) base = base.slice(0, base.length - ext.length);
      return base;
    }

    function extname(p) {
      const b = basename(p);
      const idx = b.lastIndexOf('.');
      return idx <= 0 ? '' : b.slice(idx);
    }

    function relative(from, to) {
      const f = resolve(from);
      const t = resolve(to);
      if (isWin ? f.toLowerCase() === t.toLowerCase() : f === t) return '';
      const fParts = f.split(sep).filter(Boolean);
      const tParts = t.split(sep).filter(Boolean);
      let same = 0;
      while (same < fParts.length && same < tParts.length) {
        const a = isWin ? fParts[same].toLowerCase() : fParts[same];
        const b = isWin ? tParts[same].toLowerCase() : tParts[same];
        if (a !== b) break;
        same++;
      }
      if (isWin && same === 0 && /^[a-zA-Z]:/.test(f) && /^[a-zA-Z]:/.test(t)) return t;
      const up = [];
      for (let i = same; i < fParts.length; i++) up.push('..');
      return up.concat(tParts.slice(same)).join(sep);
    }

    function parse(p) {
      const dir = dirname(p);
      const base = basename(p);
      const ext = extname(base);
      const name = ext ? base.slice(0, -ext.length) : base;
      let root = '';
      if (isWin && /^[a-zA-Z]:[\\/]/.test(p)) root = p.slice(0, 3);
      else if (p.length > 0 && isSep(p[0])) root = p[0];
      return { root, dir, base, ext, name };
    }

    function format(obj) {
      const dir = obj.dir || obj.root || '';
      const base = obj.base || `${obj.name || ''}${obj.ext || ''}`;
      if (!dir) return base;
      return dir.endsWith(sep) ? `${dir}${base}` : `${dir}${sep}${base}`;
    }

    return { sep, delimiter, isAbsolute, normalize, join, resolve, dirname, basename, extname, relative, parse, format };
  }

  const posixPath = makePathMod(false);
  const win32Path = makePathMod(true);
  win32Path.posix = posixPath;
  win32Path.win32 = win32Path;
  posixPath.posix = posixPath;
  posixPath.win32 = win32Path;
  const pathMod = win32Path;
  const globPatterns = new Map();
  function globPattern(glob) {
    let regex = globPatterns.get(glob);
    if (regex) return regex;
    let source = '';
    for (let i = 0; i < glob.length; i++) {
      const ch = glob[i];
      if (ch === '*' && glob[i + 1] === '*') {
        i++;
        if (glob[i + 1] === '/') { i++; source += '(?:[^/]+/)*'; }
        else source += '.*';
      }
      else if (ch === '*') source += '[^/]*';
      else if (ch === '?') source += '[^/]';
      else source += ch.replace(/[.+^${}()|[\]\\]/g, '\\$&');
    }
    regex = new RegExp(`^${source}$`);
    globPatterns.set(glob, regex);
    return regex;
  }
  posixPath.matchesGlob = (file, glob) => globPattern(String(glob)).test(String(file));
  win32Path.matchesGlob = (file, glob) =>
    globPattern(String(glob).replace(/\\/g, '/')).test(String(file).replace(/\\/g, '/'));

  // -------------------------------------------------------------------------
  // node:fs & node:fs/promises
  // -------------------------------------------------------------------------
  function makeStats(raw) {
    const mtime = new Date(raw.mtimeMs || 0);
    const atime = new Date(raw.atimeMs || 0);
    const birthtime = new Date(raw.birthtimeMs || 0);
    return {
      size: raw.size || 0,
      mode: raw.isDir ? 0o40755 : 0o100644,
      mtimeMs: raw.mtimeMs || 0,
      atimeMs: raw.atimeMs || 0,
      ctimeMs: raw.mtimeMs || 0,
      birthtimeMs: raw.birthtimeMs || 0,
      mtime,
      atime,
      ctime: mtime,
      birthtime,
      dev: 0,
      ino: 0,
      nlink: 1,
      uid: 0,
      gid: 0,
      blksize: 4096,
      blocks: Math.ceil((raw.size || 0) / 512),
      isFile() { return Boolean(raw.isFile); },
      isDirectory() { return Boolean(raw.isDir); },
      isSymbolicLink() { return Boolean(raw.isSymlink); },
      isBlockDevice() { return false; },
      isCharacterDevice() { return false; },
      isFIFO() { return false; },
      isSocket() { return false; },
    };
  }

  function makeDirent(name, kind, parentPath) {
    return {
      name,
      parentPath,
      path: parentPath,
      isFile() { return kind === 1; },
      isDirectory() { return kind === 2; },
      isSymbolicLink() { return kind === 3; },
      isBlockDevice() { return false; },
      isCharacterDevice() { return false; },
      isFIFO() { return false; },
      isSocket() { return false; },
    };
  }

  function coerceFsPath(p) {
    if (p instanceof URL) return fileURLToPath(p);
    if (typeof p === 'string') return p;
    if (p && typeof p === 'object' && typeof p.href === 'string') return fileURLToPath(p);
    return String(p);
  }

  function statSync(p) {
    const fp = coerceFsPath(p);
    const raw = winFsStat(fp);
    if (!raw) throw makeErrnoError('ENOENT', 'stat', fp);
    if (raw.error) throw makeErrnoError(raw.error, 'stat', fp);
    return makeStats(raw);
  }

  function readdirSync(p, opts) {
    const fp = coerceFsPath(p);
    const st = winFsStat(fp);
    if (!st || st.error) throw makeErrnoError((st && st.error) || 'ENOENT', 'scandir', fp);
    if (!st.isDir) throw makeErrnoError('ENOTDIR', 'scandir', fp);
    const raw = winFsReaddir(fp);
    if (typeof raw !== 'string') throw makeErrnoError('EIO', 'scandir', fp);
    if (raw.startsWith('ERR:')) throw makeErrnoError(raw.slice(4), 'scandir', fp);
    const entries = JSON.parse(raw);
    const withTypes = Boolean(opts && typeof opts === 'object' && opts.withFileTypes);
    if (withTypes) return entries.map(([name, kind]) => makeDirent(name, kind, fp));
    return entries.map(([name]) => name);
  }

  // fs.watch by polling: directories report `rename` with the entry's name,
  // files report `change`, as on the other platforms.
  class FSWatcher extends EventEmitter {
    constructor(target, opts) {
      super();
      this._path = target;
      this._last = statSync(target);
      this._entries = this._list();
      this._timer = setInterval(() => this._poll(), Math.max(50, Number(opts.interval) || 250));
      if (opts.persistent === false) this._timer.unref();
      if (opts.signal) {
        if (opts.signal.aborted) this.close();
        else opts.signal.addEventListener('abort', () => this.close(), { once: true });
      }
    }
    _list() {
      if (!this._last.isDirectory()) return null;
      try { return new Set(readdirSync(this._path)); } catch { return null; }
    }
    _poll() {
      let now;
      try { now = statSync(this._path); }
      catch {
        this.emit('change', 'rename', pathMod.basename(this._path));
        this.close();
        return;
      }
      const changed = now.mtimeMs !== this._last.mtimeMs || now.size !== this._last.size;
      this._last = now;
      if (!this._entries) {
        if (changed) this.emit('change', 'change', pathMod.basename(this._path));
        return;
      }
      const before = this._entries;
      const after = this._list();
      if (!after) return;
      this._entries = after;
      for (const name of after) if (!before.has(name)) this.emit('change', 'rename', name);
      for (const name of before) if (!after.has(name)) this.emit('change', 'rename', name);
    }
    ref() { if (this._timer) this._timer.ref(); return this; }
    unref() { if (this._timer) this._timer.unref(); return this; }
    close() {
      if (!this._timer) return;
      clearInterval(this._timer);
      this._timer = null;
      this.emit('close');
    }
  }
  function watch(p, opts, listener) {
    const callback = typeof opts === 'function' ? opts : listener;
    const watcher = new FSWatcher(coerceFsPath(p), opts && typeof opts === 'object' ? opts : {});
    if (typeof callback === 'function') watcher.on('change', callback);
    return watcher;
  }

  function opendirSync(p) {
    const fp = coerceFsPath(p);
    const entries = readdirSync(fp, { withFileTypes: true });
    let idx = 0;
    let closed = false;
    return {
      path: fp,
      readSync() {
        if (closed) throw makeErrnoError('ERR_DIR_CLOSED', 'readdir', fp);
        return idx < entries.length ? entries[idx++] : null;
      },
      async read() { return this.readSync(); },
      closeSync() { closed = true; },
      async close() { closed = true; },
      [Symbol.asyncIterator]() {
        const self = this;
        return {
          async next() {
            const val = self.readSync();
            if (val === null) { self.closeSync(); return { value: undefined, done: true }; }
            return { value: val, done: false };
          },
          [Symbol.asyncIterator]() { return this; },
        };
      },
    };
  }

  function readFileSync(p, opts) {
    const fp = coerceFsPath(p);
    const res = winFsReadFile(fp);
    if (typeof res === 'string' && res.startsWith('ERR:')) {
      throw makeErrnoError(res.slice(4), 'open', fp);
    }
    if (!res) throw makeErrnoError('ENOENT', 'open', fp);
    const buf = Buffer.from(res);
    const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
    return enc ? buf.toString(enc) : buf;
  }

  function writeFileSync(p, data, opts) {
    const fp = coerceFsPath(p);
    const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
    const bytes = typeof data === 'string' ? Buffer.from(data, enc || 'utf8') : toUint8(data);
    const err = winFsWriteFile(fp, bytes, false);
    if (err) throw makeErrnoError(err, 'open', fp);
  }

  function appendFileSync(p, data, opts) {
    const fp = coerceFsPath(p);
    const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
    const bytes = typeof data === 'string' ? Buffer.from(data, enc || 'utf8') : toUint8(data);
    const err = winFsWriteFile(fp, bytes, true);
    if (err) throw makeErrnoError(err, 'open', fp);
  }

  function mkdirSync(p, opts) {
    const fp = coerceFsPath(p);
    const recursive = Boolean(opts && typeof opts === 'object' && opts.recursive);
    const err = winFsMkdir(fp, recursive);
    if (err && !(recursive && err === 'EEXIST')) throw makeErrnoError(err, 'mkdir', fp);
    return recursive ? fp : undefined;
  }

  function unlinkSync(p) {
    const fp = coerceFsPath(p);
    const err = winFsUnlink(fp);
    if (err) throw makeErrnoError(err, 'unlink', fp);
  }

  function rmdirSync(p) {
    const fp = coerceFsPath(p);
    const err = winFsRmdir(fp);
    if (err) throw makeErrnoError(err, 'rmdir', fp);
  }

  function rmSync(p, opts = {}) {
    const fp = coerceFsPath(p);
    const st = winFsStat(fp);
    if (!st || st.error) {
      if (opts.force) return;
      throw makeErrnoError((st && st.error) || 'ENOENT', 'rm', fp);
    }
    if (st.isDir) {
      if (opts.recursive) {
        const items = readdirSync(fp, { withFileTypes: true });
        for (let i = 0; i < items.length; i++) {
          rmSync(pathMod.join(fp, items[i].name), opts);
        }
      }
      rmdirSync(fp);
    } else {
      unlinkSync(fp);
    }
  }

  function renameSync(src, dst) {
    const err = winFsRename(coerceFsPath(src), coerceFsPath(dst));
    if (err) throw makeErrnoError(err, 'rename', coerceFsPath(src));
  }

  function copyFileSync(src, dst) {
    const err = winFsCopy(coerceFsPath(src), coerceFsPath(dst));
    if (err) throw makeErrnoError(err, 'copyfile', coerceFsPath(src));
  }

  function realpathSync(p) {
    const fp = coerceFsPath(p);
    const res = winFsRealpath(fp);
    if (!res) throw makeErrnoError('ENOENT', 'realpath', fp);
    return res;
  }

  function statfsSync(p) {
    const fp = coerceFsPath(p);
    const target = fp === '/' ? (winCwd().slice(0, 3) || 'C:\\') : fp;
    const res = winFsStatfs(target);
    if (!res) throw makeErrnoError('ENOENT', 'statfs', fp);
    return res;
  }

  function openSync(p, flags = 'r') {
    const fp = coerceFsPath(p);
    const fd = winFsOpen(fp, String(flags || 'r'));
    if (fd < 0) throw makeErrnoError('ENOENT', 'open', fp);
    return fd;
  }

  function readSync(fd, buffer, offset, length, position) {
    const pos = position === null || position === undefined ? -1 : Number(position);
    const n = winFsPread(fd, buffer, Number(offset) || 0, Number(length) || 0, pos);
    if (n < 0) throw makeErrnoError('EIO', 'read');
    return n;
  }

  function writeSync(fd, buffer, offset, length, position) {
    const bytes = typeof buffer === 'string' ? Buffer.from(buffer, 'utf8') : buffer;
    const off = offset === undefined ? 0 : Number(offset);
    const len = length === undefined ? bytes.byteLength - off : Number(length);
    const pos = position === null || position === undefined ? -1 : Number(position);
    const n = winFsPwrite(fd, bytes, off, len, pos);
    if (n < 0) throw makeErrnoError('EIO', 'write');
    return n;
  }

  function closeSync(fd) { winFsClose(fd); }

  function createReadStream(filePath, options = {}) {
    const fp = coerceFsPath(filePath);
    const hwm = Math.max(1024, Number(options.highWaterMark) || 64 * 1024);
    const enc = typeof options === 'string' ? options : options.encoding;
    const ee = new EventEmitter();
    ee.path = fp;
    ee.readable = true;
    ee.destroyed = false;
    ee._encoding = enc || null;
    ee.setEncoding = function (e) { ee._encoding = e; return ee; };
    ee.destroy = function (err) {
      if (ee.destroyed) return ee;
      ee.destroyed = true;
      if (err) ee.emit('error', err);
      ee.emit('close');
      return ee;
    };
    setTimeout(() => {
      if (ee.destroyed) return;
      let fd = -1;
      try {
        fd = openSync(fp, 'r');
        let pos = Number(options.start) || 0;
        const end = options.end !== undefined ? Number(options.end) : Infinity;
        const buf = Buffer.allocUnsafe(hwm);
        const pump = () => {
          if (ee.destroyed) { if (fd >= 0) closeSync(fd); return; }
          try {
            const want = Math.min(hwm, end === Infinity ? hwm : Math.max(0, end - pos + 1));
            if (want <= 0) {
              closeSync(fd); fd = -1;
              ee.emit('end');
              ee.emit('close');
              return;
            }
            const n = readSync(fd, buf, 0, want, pos);
            if (n <= 0) {
              closeSync(fd); fd = -1;
              ee.emit('end');
              ee.emit('close');
              return;
            }
            pos += n;
            const chunk = Buffer.from(buf.subarray(0, n));
            ee.emit('data', ee._encoding ? chunk.toString(ee._encoding) : chunk);
            setTimeout(pump, 0);
          } catch (e) {
            if (fd >= 0) { closeSync(fd); fd = -1; }
            ee.emit('error', e);
            ee.emit('close');
          }
        };
        pump();
      } catch (e) {
        if (fd >= 0) closeSync(fd);
        ee.emit('error', e);
        ee.emit('close');
      }
    }, 0);
    return ee;
  }

  function createWriteStream(filePath, options = {}) {
    const fp = coerceFsPath(filePath);
    const flags = (options && options.flags) || 'w';
    const ee = new EventEmitter();
    ee.path = fp;
    ee.writable = true;
    ee.destroyed = false;
    let fd = -1;
    try {
      fd = openSync(fp, flags);
    } catch (e) {
      setTimeout(() => ee.emit('error', e), 0);
    }
    ee.write = function (chunk, encoding, cb) {
      if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (fd < 0) return false;
      try {
        const bytes = typeof chunk === 'string' ? Buffer.from(chunk, encoding || 'utf8') : toUint8(chunk);
        if (bytes.byteLength > 0) writeSync(fd, bytes, 0, bytes.byteLength, -1);
        if (typeof cb === 'function') cb(null);
      } catch (e) {
        ee.emit('error', e);
        if (typeof cb === 'function') cb(e);
      }
      return true;
    };
    ee.end = function (chunk, encoding, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
      else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
      if (chunk !== undefined && chunk !== null) ee.write(chunk, encoding);
      if (fd >= 0) { closeSync(fd); fd = -1; }
      ee.writable = false;
      setTimeout(() => {
        if (typeof cb === 'function') cb();
        ee.emit('finish');
        ee.emit('close');
      }, 0);
      return ee;
    };
    ee.destroy = function (err) {
      if (fd >= 0) { closeSync(fd); fd = -1; }
      ee.destroyed = true;
      if (err) ee.emit('error', err);
      ee.emit('close');
      return ee;
    };
    return ee;
  }

  const fsPromises = {
    async stat(p) { return statSync(p); },
    async lstat(p) { return statSync(p); },
    async readdir(p, opts) { return readdirSync(p, opts); },
    async opendir(p) { return opendirSync(p); },
    async readFile(p, opts) { return readFileSync(p, opts); },
    async writeFile(p, data, opts) { return writeFileSync(p, data, opts); },
    async appendFile(p, data, opts) { return appendFileSync(p, data, opts); },
    async mkdir(p, opts) { return mkdirSync(p, opts); },
    async unlink(p) { return unlinkSync(p); },
    async rmdir(p) { return rmdirSync(p); },
    async rm(p, opts) { return rmSync(p, opts); },
    async rename(s, d) { return renameSync(s, d); },
    async copyFile(s, d) { return copyFileSync(s, d); },
    async realpath(p) { return realpathSync(p); },
    async statfs(p) { return statfsSync(p); },
    async access(p) { statSync(p); },
    async chmod() {},
    async open(p, flags = 'r') {
      const fd = openSync(p, flags);
      const fp = coerceFsPath(p);
      let closed = false;
      return {
        fd,
        async read(buffer, offset = 0, length = buffer.byteLength, position = null) {
          if (closed) throw makeErrnoError('EBADF', 'read', fp);
          const bytesRead = readSync(fd, buffer, offset, length, position);
          return { bytesRead, buffer };
        },
        async write(buffer, offset = 0, length = buffer.byteLength, position = null) {
          if (closed) throw makeErrnoError('EBADF', 'write', fp);
          const bytesWritten = writeSync(fd, buffer, offset, length, position);
          return { bytesWritten, buffer };
        },
        async stat() { return statSync(fp); },
        async sync() {},
        async close() { if (!closed) { closed = true; closeSync(fd); } },
      };
    },
  };

  const fsMod = {
    constants: { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 },
    existsSync(p) { const st = winFsStat(coerceFsPath(p)); return Boolean(st && !st.error); },
    statSync,
    lstatSync: statSync,
    readdirSync,
    opendirSync,
    watch,
    FSWatcher,
    readFileSync,
    writeFileSync,
    appendFileSync,
    mkdirSync,
    unlinkSync,
    rmdirSync,
    rmSync,
    linkSync(src, dst) {
      const s = coerceFsPath(src);
      const d = coerceFsPath(dst);
      if (existsSync(d)) throw makeErrnoError('EEXIST', 'link', d);
      copyFileSync(s, d);
    },
    renameSync,
    copyFileSync,
    realpathSync,
    statfsSync,
    accessSync(p) { statSync(p); },
    chmodSync() {},
    utimesSync() {},
    truncateSync(p, len = 0) {
      const cur = readFileSync(p);
      writeFileSync(p, cur.subarray(0, Math.max(0, Number(len) || 0)));
    },
    symlinkSync() { throw makeErrnoError('EPERM', 'symlink'); },
    readlinkSync(p) { throw makeErrnoError('EINVAL', 'readlink', coerceFsPath(p)); },
    openSync,
    readSync,
    writeSync,
    closeSync,
    createReadStream,
    createWriteStream,
    promises: fsPromises,
  };
  fsMod.default = fsMod;
  fsPromises.default = fsPromises;

  // -------------------------------------------------------------------------
  // node:os
  // -------------------------------------------------------------------------
  const osMod = {
    EOL: '\r\n',
    platform() { return 'win32'; },
    arch() { return 'x64'; },
    type() { return 'Windows_NT'; },
    release() { return '10.0.22631'; },
    version() { return 'Windows 11'; },
    endianness() { return 'LE'; },
    homedir() { return envObj.USERPROFILE || (envObj.HOMEDRIVE && envObj.HOMEPATH ? `${envObj.HOMEDRIVE}${envObj.HOMEPATH}` : 'C:\\Users\\Default'); },
    tmpdir() { return envObj.TEMP || envObj.TMP || pathMod.join(osMod.homedir(), 'AppData', 'Local', 'Temp'); },
    hostname() { return (winOsInfo() || {}).hostname || envObj.COMPUTERNAME || 'localhost'; },
    totalmem() { return (winOsInfo() || {}).totalmem || 0; },
    freemem() { return (winOsInfo() || {}).freemem || 0; },
    uptime() { return (winOsInfo() || {}).uptime || 0; },
    loadavg() { return [0, 0, 0]; },
    cpus() {
      const n = Math.max(1, (winOsInfo() || {}).cpus || 4);
      const out = [];
      for (let i = 0; i < n; i++) out.push({ model: 'x86_64', speed: 2400, times: { user: 0, nice: 0, sys: 0, idle: 0, irq: 0 } });
      return out;
    },
    networkInterfaces() {
      return {
        Loopback: [{ address: '127.0.0.1', netmask: '255.0.0.0', family: 'IPv4', mac: '00:00:00:00:00:00', internal: true, cidr: '127.0.0.1/8' }],
      };
    },
    userInfo() { return { username: envObj.USERNAME || 'user', uid: -1, gid: -1, shell: null, homedir: osMod.homedir() }; },
  };
  osMod.default = osMod;

  // -------------------------------------------------------------------------
  // Subprocess Pipes (Bun.spawn / Bun.spawnSync / node:child_process)
  // -------------------------------------------------------------------------
  const pipeScratch = new Uint8Array(64 * 1024);

  function createPipeStream(fd) {
    let closed = false;
    let controllerRef = null;
    const stream = new HomeReadableStream({
      start(c) { controllerRef = c; },
      cancel() {
        if (!closed && fd >= 0) { closed = true; winFsClose(fd); }
      },
    });
    stream._fd = fd;
    stream._poll = function () {
      if (closed || fd < 0) return false;
      let progressed = false;
      while (true) {
        const n = winPipeRead(fd, pipeScratch);
        if (n > 0) {
          progressed = true;
          const copy = new Uint8Array(n);
          copy.set(pipeScratch.subarray(0, n));
          if (controllerRef) controllerRef.enqueue(copy);
        } else if (n === 0) {
          closed = true;
          winFsClose(fd);
          if (controllerRef) controllerRef.close();
          progressed = true;
          break;
        } else {
          break; // -1 would block
        }
      }
      return progressed;
    };
    stream._isClosed = () => closed;
    return stream;
  }

  function createChildPipeEmitter(fd) {
    const ee = new EventEmitter();
    ee._encoding = null;
    ee._closed = false;
    ee._fd = fd;
    ee.setEncoding = function (enc) { ee._encoding = enc; return ee; };
    ee.pause = function () { return ee; };
    ee.resume = function () { return ee; };
    ee.destroy = function () {
      if (!ee._closed && fd >= 0) { ee._closed = true; winFsClose(fd); }
      return ee;
    };
    ee._poll = function () {
      if (ee._closed || fd < 0) return false;
      let progressed = false;
      while (true) {
        const n = winPipeRead(fd, pipeScratch);
        if (n > 0) {
          progressed = true;
          const chunk = Buffer.from(pipeScratch.subarray(0, n));
          ee.emit('data', ee._encoding ? chunk.toString(ee._encoding) : chunk);
        } else if (n === 0) {
          ee._closed = true;
          winFsClose(fd);
          ee.emit('end');
          ee.emit('close');
          progressed = true;
          break;
        } else {
          break;
        }
      }
      return progressed;
    };
    return ee;
  }

  function bunSpawn(cmd, opts = {}) {
    const argv = Array.isArray(cmd) ? cmd.map(String) : [String(cmd)];
    const normMode = m => (m === 'inherit' || m === 'ignore' || m === 'pipe') ? m : 'pipe';
    const rawStdin = opts.stdin !== undefined ? opts.stdin : (Array.isArray(opts.stdio) ? opts.stdio[0] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
    const rawStdout = opts.stdout !== undefined ? opts.stdout : (Array.isArray(opts.stdio) ? opts.stdio[1] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
    const rawStderr = opts.stderr !== undefined ? opts.stderr : (Array.isArray(opts.stdio) ? opts.stdio[2] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
    const isStdinData = rawStdin !== undefined && rawStdin !== null
      && rawStdin !== 'ignore' && rawStdin !== 'pipe' && rawStdin !== 'inherit' && rawStdin !== 'null'
      && (rawStdin instanceof Uint8Array || rawStdin instanceof ArrayBuffer || ArrayBuffer.isView(rawStdin)
        || typeof rawStdin.arrayBuffer === 'function' || typeof rawStdin.bytes === 'function');
    const spawnOpts = {
      cwd: opts.cwd || '',
      stdin: isStdinData ? 'pipe' : (rawStdin ? normMode(rawStdin) : 'ignore'),
      stdout: rawStdout ? normMode(rawStdout) : 'pipe',
      stderr: rawStderr ? normMode(rawStderr) : 'pipe',
      detached: Boolean(opts.detached),
      windowsHide: opts.windowsHide !== false,
      env: opts.env || null,
    };
    const res = winSpawn(JSON.stringify(argv), JSON.stringify(spawnOpts));
    if (!res) throw makeErrnoError('ENOENT', 'spawn', argv[0]);

    const stdout = res.stdoutFd >= 0 ? createPipeStream(res.stdoutFd) : null;
    const stderr = res.stderrFd >= 0 ? createPipeStream(res.stderrFd) : null;
    let stdinClosed = res.stdinFd < 0;
    const stdin = res.stdinFd >= 0 ? {
      write(data) {
        if (stdinClosed) return 0;
        const b = toUint8(data);
        return winPipeWrite(res.stdinFd, b);
      },
      flush() {},
      end() {
        if (!stdinClosed) { stdinClosed = true; winFsClose(res.stdinFd); }
      },
    } : null;

    if (isStdinData && stdin) {
      Promise.resolve(collectBodyBytes(rawStdin)).then(
        bytes => { if (bytes.byteLength > 0) stdin.write(bytes); stdin.end(); },
        () => stdin.end()
      );
    }

    let resolveExit;
    const exited = new Promise(r => { resolveExit = r; });
    const entry = {
      pid: res.pid,
      procHandle: res.procHandle,
      stdout,
      stderr,
      stdin,
      stdinFd: res.stdinFd,
      exitCode: null,
      exited,
      killed: false,
      refed: true,
      kill() {
        entry.killed = true;
        winKillPid(res.pid, 9);
      },
      unref() { entry.refed = false; },
      ref() { entry.refed = true; },
      _poll() {
        let progressed = false;
        if (stdout && stdout._poll()) progressed = true;
        if (stderr && stderr._poll()) progressed = true;
        if (entry.exitCode === null) {
          const code = winProcPoll(res.procHandle, 0);
          if (code !== null) {
            entry.exitCode = code;
            if (!stdinClosed && res.stdinFd >= 0) { stdinClosed = true; winFsClose(res.stdinFd); }
            if (stdout) stdout._poll();
            if (stderr) stderr._poll();
            resolveExit(code);
            progressed = true;
          }
        }
        const pipesDone = (!stdout || stdout._isClosed()) && (!stderr || stderr._isClosed());
        if (entry.exitCode !== null && pipesDone) activeProcs.delete(entry);
        return progressed;
      },
    };
    activeProcs.add(entry);
    return entry;
  }

  function bunSpawnSync(cmd, opts = {}) {
    const argv = Array.isArray(cmd) ? cmd.map(String) : [String(cmd)];
    const normMode = m => (m === 'inherit' || m === 'ignore' || m === 'pipe') ? m : 'pipe';
    const spawnOpts = {
      cwd: opts.cwd || '',
      stdin: opts.stdin ? normMode(opts.stdin) : 'ignore',
      stdout: opts.stdout ? normMode(opts.stdout) : 'pipe',
      stderr: opts.stderr ? normMode(opts.stderr) : 'pipe',
      detached: false,
      windowsHide: opts.windowsHide !== false,
      env: opts.env || null,
    };
    const res = winSpawn(JSON.stringify(argv), JSON.stringify(spawnOpts));
    if (!res) return { stdout: Buffer.alloc(0), stderr: Buffer.alloc(0), exitCode: 1, success: false, pid: 0 };

    if (res.stdinFd >= 0) {
      if (opts.stdin && typeof opts.stdin !== 'string') {
        const b = toUint8(opts.stdin);
        if (b.byteLength > 0) winPipeWrite(res.stdinFd, b);
      }
      winFsClose(res.stdinFd);
    }

    const outChunks = [];
    const errChunks = [];
    let outOpen = res.stdoutFd >= 0;
    let errOpen = res.stderrFd >= 0;
    let exitCode = null;
    const deadline = opts.timeout ? winNowMs() + Number(opts.timeout) : Infinity;

    while (exitCode === null || outOpen || errOpen) {
      let any = false;
      if (outOpen) {
        const n = winPipeRead(res.stdoutFd, pipeScratch);
        if (n > 0) { outChunks.push(Buffer.from(pipeScratch.subarray(0, n))); any = true; }
        else if (n === 0) { outOpen = false; winFsClose(res.stdoutFd); any = true; }
      }
      if (errOpen) {
        const n = winPipeRead(res.stderrFd, pipeScratch);
        if (n > 0) { errChunks.push(Buffer.from(pipeScratch.subarray(0, n))); any = true; }
        else if (n === 0) { errOpen = false; winFsClose(res.stderrFd); any = true; }
      }
      if (exitCode === null) {
        const c = winProcPoll(res.procHandle, any ? 0 : 10);
        if (c !== null) exitCode = c;
        else if (winNowMs() > deadline) {
          winKillPid(res.pid, 9);
          exitCode = 124;
          break;
        }
      } else if (!any) {
        break;
      }
    }
    if (outOpen) winFsClose(res.stdoutFd);
    if (errOpen) winFsClose(res.stderrFd);

    const stdout = Buffer.concat(outChunks);
    const stderr = Buffer.concat(errChunks);
    return { stdout, stderr, exitCode: exitCode || 0, success: exitCode === 0, pid: res.pid };
  }

  function cpSpawn(command, args, opts) {
    if (args && !Array.isArray(args)) { opts = args; args = []; }
    const argv = [String(command)].concat((args || []).map(String));
    const options = opts || {};
    const stdio = Array.isArray(options.stdio) ? options.stdio : [options.stdio || 'pipe', options.stdio || 'pipe', options.stdio || 'pipe'];
    const norm = m => (m === 'inherit' || m === 'ignore' || m === 'pipe') ? m : 'pipe';

    const child = new EventEmitter();
    child.pid = 0;
    child.killed = false;
    child.exitCode = null;
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;

    const finalArgv = options.shell ? ['cmd.exe', '/d', '/s', '/c', argv.join(' ')] : argv;
    const res = winSpawn(JSON.stringify(finalArgv), JSON.stringify({
      cwd: options.cwd || '',
      stdin: norm(stdio[0]),
      stdout: norm(stdio[1]),
      stderr: norm(stdio[2]),
      detached: Boolean(options.detached),
      windowsHide: options.windowsHide !== false,
      env: options.env || null,
    }));

    if (!res) {
      setTimeout(() => child.emit('error', makeErrnoError('ENOENT', 'spawn', command)), 0);
      return child;
    }

    child.pid = res.pid;
    let stdinClosed = res.stdinFd < 0;
    if (res.stdinFd >= 0) {
      child.stdin = {
        write(d, enc, cb) {
          if (typeof enc === 'function') { cb = enc; enc = undefined; }
          if (!stdinClosed) winPipeWrite(res.stdinFd, typeof d === 'string' ? Buffer.from(d, enc || 'utf8') : toUint8(d));
          if (typeof cb === 'function') cb();
          return true;
        },
        end(d, enc, cb) {
          if (typeof d === 'function') { cb = d; d = undefined; }
          if (d !== undefined) this.write(d, enc);
          if (!stdinClosed) { stdinClosed = true; winFsClose(res.stdinFd); }
          if (typeof cb === 'function') cb();
        },
      };
    }
    if (res.stdoutFd >= 0) child.stdout = createChildPipeEmitter(res.stdoutFd);
    if (res.stderrFd >= 0) child.stderr = createChildPipeEmitter(res.stderrFd);

    child.kill = function () { child.killed = true; winKillPid(res.pid, 9); return true; };
    let refed = true;
    child.unref = function () { refed = false; };
    child.ref = function () { refed = true; };

    let emittedExit = false;
    const tracker = {
      get refed() { return refed; },
      _poll() {
        let progressed = false;
        if (child.stdout && child.stdout._poll()) progressed = true;
        if (child.stderr && child.stderr._poll()) progressed = true;
        if (!emittedExit) {
          const code = winProcPoll(res.procHandle, 0);
          if (code !== null) {
            emittedExit = true;
            child.exitCode = code;
            if (!stdinClosed && res.stdinFd >= 0) { stdinClosed = true; winFsClose(res.stdinFd); }
            if (child.stdout) child.stdout._poll();
            if (child.stderr) child.stderr._poll();
            child.emit('exit', code, null);
            progressed = true;
          }
        }
        const pipesDone = (!child.stdout || child.stdout._closed) && (!child.stderr || child.stderr._closed);
        if (emittedExit && pipesDone) {
          activeProcs.delete(tracker);
          child.emit('close', child.exitCode, null);
        }
        return progressed;
      },
    };
    activeProcs.add(tracker);
    return child;
  }

  const cpMod = {
    spawn: cpSpawn,
    spawnSync(command, args, opts) {
      if (args && !Array.isArray(args)) { opts = args; args = []; }
      const options = opts || {};
      const argv = options.shell ? ['cmd.exe', '/d', '/s', '/c', [command].concat(args || []).join(' ')] : [command].concat(args || []);
      const r = bunSpawnSync(argv, options);
      const enc = options.encoding;
      return {
        pid: r.pid,
        status: r.exitCode,
        signal: null,
        stdout: enc ? r.stdout.toString(enc) : r.stdout,
        stderr: enc ? r.stderr.toString(enc) : r.stderr,
        output: [null, r.stdout, r.stderr],
      };
    },
    execFileSync(file, args, opts) {
      if (args && !Array.isArray(args)) { opts = args; args = []; }
      const r = cpMod.spawnSync(file, args, opts);
      if (r.status !== 0) {
        const err = new Error(`Command failed: ${file}`);
        err.status = r.status; err.stdout = r.stdout; err.stderr = r.stderr;
        throw err;
      }
      return r.stdout;
    },
    execSync(cmd, opts = {}) {
      return cpMod.execFileSync('cmd.exe', ['/d', '/s', '/c', String(cmd)], opts);
    },
    execFile(file, args, opts, cb) {
      if (typeof args === 'function') { cb = args; args = []; opts = {}; }
      else if (typeof opts === 'function') { cb = opts; opts = {}; }
      const child = cpSpawn(file, args, opts);
      const out = []; const err = [];
      if (child.stdout) child.stdout.on('data', d => out.push(toUint8(d)));
      if (child.stderr) child.stderr.on('data', d => err.push(toUint8(d)));
      child.on('error', e => { if (typeof cb === 'function') cb(e, '', ''); });
      child.on('close', code => {
        const enc = (opts && opts.encoding) || 'utf8';
        const stdout = enc === 'buffer' ? Buffer.concat(out) : Buffer.concat(out).toString(enc);
        const stderr = enc === 'buffer' ? Buffer.concat(err) : Buffer.concat(err).toString(enc);
        if (typeof cb === 'function') {
          if (code !== 0) { const e = new Error(`Command failed: ${file}`); e.code = code; cb(e, stdout, stderr); }
          else cb(null, stdout, stderr);
        }
      });
      return child;
    },
    exec(cmd, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = {}; }
      return cpMod.execFile('cmd.exe', ['/d', '/s', '/c', String(cmd)], opts, cb);
    },
  };
  cpMod.default = cpMod;

  // -------------------------------------------------------------------------
  // Bun.serve (HTTP/1.1 server over Winsock2 with chunked streaming)
  // -------------------------------------------------------------------------
  const activeHttpStreams = new Set();

  function bunServe(options = {}) {
    const hostname = options.hostname || '127.0.0.1';
    const port = options.port !== undefined ? Number(options.port) : 3000;
    const handler = options.fetch;
    if (typeof handler !== 'function') throw new TypeError('Bun.serve requires a fetch(request) handler');

    const actualPort = winHttpServe(hostname, port, (reqId, method, url, headersJson, bodyU8) => {
      let hdrPairs = [];
      try { hdrPairs = JSON.parse(headersJson); } catch {}
      const reqAbort = new globalThis.AbortController();
      const req = new HomeRequest(url, { method, headers: hdrPairs, body: bodyU8, signal: reqAbort.signal });
      Promise.resolve().then(() => handler(req)).then(async resp => {
        const r = resp instanceof HomeResponse ? resp : new HomeResponse(resp);
        const pairs = r.headers.toPairs();
        const hdrJson = JSON.stringify(pairs);
        if (r._filePath) {
          winHttpFinish(reqId, r.status, hdrJson, null, r._filePath);
          return;
        }
        if (r._body && typeof r._body.getReader === 'function' && typeof winHttpStreamStart === 'function') {
          if (!winHttpStreamStart(reqId, r.status, hdrJson)) {
            reqAbort.abort();
            if (typeof r._body.cancel === 'function') {
              try { Promise.resolve(r._body.cancel()).catch(() => {}); } catch {}
            }
            return;
          }
          const reader = r._body.getReader();
          let streamDone = false;
          const entry = {
            reqId,
            abort() {
              if (streamDone) return;
              streamDone = true;
              reqAbort.abort();
              try { Promise.resolve(reader.cancel()).catch(() => {}); } catch {}
            },
          };
          activeHttpStreams.add(entry);
          const cleanup = () => { streamDone = true; activeHttpStreams.delete(entry); };
          const pump = () => {
            if (streamDone) return;
            reader.read().then(({ done, value }) => {
              if (streamDone) return;
              if (done) { cleanup(); winHttpStreamEnd(reqId); return; }
              const chunk = value instanceof Uint8Array ? value : toUint8(value);
              if (chunk.byteLength > 0 && !winHttpStreamChunk(reqId, chunk)) {
                cleanup();
                reqAbort.abort();
                try { Promise.resolve(reader.cancel()).catch(() => {}); } catch {}
                return;
              }
              pump();
            }, () => { cleanup(); winHttpStreamEnd(reqId); });
          };
          pump();
          return;
        }
        const bytes = await collectBodyBytes(r._body);
        winHttpFinish(reqId, r.status, hdrJson, bytes, null);
      }).catch(err => {
        const msg = encodeUtf8(err && err.message ? err.message : 'Internal Server Error');
        winHttpFinish(reqId, 500, JSON.stringify([['content-type', 'text/plain; charset=utf-8']]), msg, null);
      });
    });
    if (actualPort === null || actualPort === undefined) {
      throw makeErrnoError('EADDRINUSE', 'listen', `${hostname}:${port}`);
    }
    return {
      hostname,
      port: actualPort,
      url: new URL(`http://${hostname}:${actualPort}/`),
      stop() { winHttpStop(); },
    };
  }

  // -------------------------------------------------------------------------
  // node:crypto
  // -------------------------------------------------------------------------
  const algoCodeMap = {
    sha1: 1, 'sha-1': 1,
    sha256: 2, 'sha-256': 2,
    sha384: 3, 'sha-384': 3,
    sha512: 4, 'sha-512': 4,
    md5: 5,
  };

  function createHash(algorithm) {
    const alg = String(algorithm || '').toLowerCase();
    if (alg === 'sha256' || alg === 'sha-256') {
      const state = nativeSha256(0);
      let finalized = false;
      return {
        update(data, enc) {
          if (finalized) throw new Error('Digest already called');
          const bytes = typeof data === 'string' ? Buffer.from(data, enc || 'utf8') : toUint8(data);
          nativeSha256(1, state, bytes);
          return this;
        },
        digest(enc) {
          if (finalized) throw new Error('Digest already called');
          finalized = true;
          const out = Buffer.from(nativeSha256(2, state));
          return enc && enc !== 'buffer' ? out.toString(enc) : out;
        },
      };
    }
    const chunks = [];
    let finalized = false;
    return {
      update(data, enc) {
        if (finalized) throw new Error('Digest already called');
        chunks.push(typeof data === 'string' ? Buffer.from(data, enc || 'utf8') : toUint8(data));
        return this;
      },
      digest(enc) {
        if (finalized) throw new Error('Digest already called');
        finalized = true;
        const code = algoCodeMap[alg];
        if (code === undefined) throw new Error(`Unsupported hash algorithm: ${algorithm}`);
        const out = Buffer.from(nativeCryptoHash(code, Buffer.concat(chunks)));
        return enc && enc !== 'buffer' ? out.toString(enc) : out;
      },
    };
  }

  function createHmac(algorithm, key) {
    const alg = String(algorithm || '').toLowerCase();
    const keyBytes = typeof key === 'string' ? Buffer.from(key, 'utf8') : toUint8(key);
    const chunks = [];
    return {
      update(data, enc) {
        chunks.push(typeof data === 'string' ? Buffer.from(data, enc || 'utf8') : toUint8(data));
        return this;
      },
      digest(enc) {
        const code = algoCodeMap[alg];
        if (code === undefined) throw new Error(`Unsupported hmac algorithm: ${algorithm}`);
        const out = Buffer.from(nativeCryptoHmac(code, keyBytes, Buffer.concat(chunks)));
        return enc && enc !== 'buffer' ? out.toString(enc) : out;
      },
    };
  }

  const cryptoMod = {
    createHash,
    createHmac,
    randomBytes(size) {
      const b = Buffer.allocUnsafe(Math.max(0, Math.floor(Number(size) || 0)));
      if (b.byteLength > 0) nativeRandomBytes(b);
      return b;
    },
    randomUUID() {
      const b = new Uint8Array(16);
      nativeRandomBytes(b);
      b[6] = (b[6] & 15) | 64;
      b[8] = (b[8] & 63) | 128;
      const hex = Buffer.from(b).toString('hex');
      return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
    },
    timingSafeEqual(a, b) {
      return Boolean(nativeCryptoTimingSafeEqual(toUint8(a), toUint8(b)));
    },
    pbkdf2Sync(pw, salt, iter, keylen, digest) {
      const code = algoCodeMap[String(digest || 'sha256').toLowerCase()] ?? 2;
      return Buffer.from(nativeCryptoPbkdf2(code, toUint8(pw), toUint8(salt), Number(iter), Number(keylen)));
    },
    hkdfSync(digest, ikm, salt, info, keylen) {
      const code = algoCodeMap[String(digest || 'sha256').toLowerCase()] ?? 2;
      const out = nativeCryptoHkdf(code, toUint8(ikm), toUint8(salt), toUint8(info), Number(keylen));
      return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
    },
    hash(algorithm, data, outputEncoding = 'hex') {
      return createHash(algorithm).update(data).digest(outputEncoding);
    },
  };

  // WebCrypto SubtleCrypto (digest, HMAC, PBKDF2, HKDF, AES-GCM)
  const subtleCrypto = {
    async digest(algorithm, data) {
      const name = typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name;
      const bytes = data instanceof ArrayBuffer ? new Uint8Array(data) : toUint8(data);
      const out = createHash(String(name || '')).update(bytes).digest();
      return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
    },
    async importKey(format, keyData, algorithm, extractable, keyUsages) {
      if (format !== 'raw') throw new Error(`Unsupported SubtleCrypto key format: ${format}`);
      const raw = keyData instanceof ArrayBuffer ? new Uint8Array(keyData.slice(0)) : new Uint8Array(toUint8(keyData));
      const alg = typeof algorithm === 'string' ? { name: algorithm } : { ...algorithm };
      return { type: 'secret', extractable: Boolean(extractable), algorithm: alg, usages: Array.from(keyUsages || []), _raw: raw };
    },
    async exportKey(format, key) {
      if (format !== 'raw' || !key || !key._raw) throw new Error('Unsupported key export');
      if (!key.extractable) throw new Error('Key is not extractable');
      return key._raw.buffer.slice(key._raw.byteOffset, key._raw.byteOffset + key._raw.byteLength);
    },
    async sign(algorithm, key, data) {
      const algName = (typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
      if (algName !== 'HMAC') throw new Error(`Unsupported SubtleCrypto sign algorithm: ${algName}`);
      const hashName = typeof key.algorithm.hash === 'string' ? key.algorithm.hash : key.algorithm.hash && key.algorithm.hash.name;
      const bytes = data instanceof ArrayBuffer ? new Uint8Array(data) : toUint8(data);
      const sig = createHmac(hashName || 'sha256', key._raw).update(bytes).digest();
      return sig.buffer.slice(sig.byteOffset, sig.byteOffset + sig.byteLength);
    },
    async verify(algorithm, key, signature, data) {
      const expected = new Uint8Array(await subtleCrypto.sign(algorithm, key, data));
      const actual = signature instanceof ArrayBuffer ? new Uint8Array(signature) : toUint8(signature);
      if (expected.byteLength !== actual.byteLength) return false;
      return cryptoMod.timingSafeEqual(expected, actual);
    },
    async deriveBits(algorithm, baseKey, length) {
      const name = String(algorithm && algorithm.name || '').toUpperCase();
      const byteLen = Math.floor(length / 8);
      const hashName = typeof algorithm.hash === 'string' ? algorithm.hash : algorithm.hash && algorithm.hash.name;
      if (name === 'PBKDF2') {
        const salt = algorithm.salt instanceof ArrayBuffer ? new Uint8Array(algorithm.salt) : toUint8(algorithm.salt);
        const out = cryptoMod.pbkdf2Sync(baseKey._raw, salt, algorithm.iterations, byteLen, hashName || 'sha256');
        return out.buffer.slice(out.byteOffset, out.byteOffset + out.byteLength);
      }
      if (name === 'HKDF') {
        const salt = algorithm.salt instanceof ArrayBuffer ? new Uint8Array(algorithm.salt) : toUint8(algorithm.salt);
        const info = algorithm.info instanceof ArrayBuffer ? new Uint8Array(algorithm.info) : toUint8(algorithm.info);
        return cryptoMod.hkdfSync(hashName || 'sha256', baseKey._raw, salt, info, byteLen);
      }
      throw new Error(`Unsupported SubtleCrypto deriveBits algorithm: ${name}`);
    },
    async deriveKey(algorithm, baseKey, derivedKeyType, extractable, keyUsages) {
      const dAlg = typeof derivedKeyType === 'string' ? { name: derivedKeyType } : { ...derivedKeyType };
      const bitLen = Number(dAlg.length || 256);
      const bits = await subtleCrypto.deriveBits(algorithm, baseKey, bitLen);
      return subtleCrypto.importKey('raw', bits, dAlg, extractable, keyUsages);
    },
    async encrypt(algorithm, key, data) {
      const name = String(typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
      if (name !== 'AES-GCM') throw new Error(`Unsupported SubtleCrypto encrypt algorithm: ${name}`);
      if (typeof nativeCryptoAesGcm !== 'function') throw new Error('Native AES-GCM unavailable');
      const iv = algorithm.iv instanceof ArrayBuffer ? new Uint8Array(algorithm.iv) : toUint8(algorithm.iv);
      const aad = algorithm.additionalData
        ? (algorithm.additionalData instanceof ArrayBuffer ? new Uint8Array(algorithm.additionalData) : toUint8(algorithm.additionalData))
        : new Uint8Array(0);
      const plain = data instanceof ArrayBuffer ? new Uint8Array(data) : toUint8(data);
      const res = nativeCryptoAesGcm(true, key._raw, iv, aad, plain);
      if (!(res instanceof Uint8Array)) throw new Error('AES-GCM encryption failed');
      return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
    },
    async decrypt(algorithm, key, data) {
      const name = String(typeof algorithm === 'string' ? algorithm : algorithm && algorithm.name || '').toUpperCase();
      if (name !== 'AES-GCM') throw new Error(`Unsupported SubtleCrypto decrypt algorithm: ${name}`);
      if (typeof nativeCryptoAesGcm !== 'function') throw new Error('Native AES-GCM unavailable');
      const iv = algorithm.iv instanceof ArrayBuffer ? new Uint8Array(algorithm.iv) : toUint8(algorithm.iv);
      const aad = algorithm.additionalData
        ? (algorithm.additionalData instanceof ArrayBuffer ? new Uint8Array(algorithm.additionalData) : toUint8(algorithm.additionalData))
        : new Uint8Array(0);
      const cipher = data instanceof ArrayBuffer ? new Uint8Array(data) : toUint8(data);
      const res = nativeCryptoAesGcm(false, key._raw, iv, aad, cipher);
      if (!(res instanceof Uint8Array)) throw new Error('AES-GCM decryption failed');
      return res.buffer.slice(res.byteOffset, res.byteOffset + res.byteLength);
    },
  };

  // Ed25519 KeyObject / createPublicKey / createPrivateKey / sign / verify
  const ED25519_SPKI_PREFIX = new Uint8Array([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00]);
  const ED25519_PKCS8_PREFIX = new Uint8Array([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]);
  function decodePemOrDerWin(input) {
    if (typeof input === 'string') {
      const stripped = input.replace(/-----BEGIN [^-]+-----/g, '').replace(/-----END [^-]+-----/g, '').replace(/\s+/g, '');
      return Buffer.from(stripped, 'base64');
    }
    if (input instanceof ArrayBuffer) return new Uint8Array(input);
    return toUint8(input);
  }
  function bytesPrefixMatchWin(buf, prefix) {
    if (buf.byteLength < prefix.byteLength) return false;
    for (let i = 0; i < prefix.byteLength; i++) if (buf[i] !== prefix[i]) return false;
    return true;
  }
  function makeEd25519KeyWin(type, raw32) {
    const raw = new Uint8Array(raw32);
    return {
      type,
      asymmetricKeyType: 'ed25519',
      _ed25519Raw: raw,
      export(opts = {}) {
        const format = opts.format || 'pem';
        const prefix = type === 'public' ? ED25519_SPKI_PREFIX : ED25519_PKCS8_PREFIX;
        const der = Buffer.allocUnsafe(prefix.length + 32);
        der.set(prefix, 0);
        der.set(raw, prefix.length);
        if (format === 'der') return der;
        const label = type === 'public' ? 'PUBLIC KEY' : 'PRIVATE KEY';
        const b64 = der.toString('base64').replace(/.{1,64}/g, '$&\n');
        return `-----BEGIN ${label}-----\n${b64}-----END ${label}-----\n`;
      },
    };
  }
  if (typeof nativeCryptoEd25519 === 'function') {
    cryptoMod.createPublicKey = function createPublicKey(input) {
      if (input && typeof input === 'object' && input._ed25519Raw) {
        if (input.type === 'public') return input;
        const pub = nativeCryptoEd25519(1, input._ed25519Raw);
        if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive Ed25519 public key');
        return makeEd25519KeyWin('public', pub);
      }
      const keyData = (input && typeof input === 'object' && 'key' in input) ? input.key : input;
      const bytes = decodePemOrDerWin(keyData);
      if (bytes.byteLength === ED25519_SPKI_PREFIX.length + 32 && bytesPrefixMatchWin(bytes, ED25519_SPKI_PREFIX)) {
        return makeEd25519KeyWin('public', bytes.subarray(ED25519_SPKI_PREFIX.length));
      }
      if (bytes.byteLength === ED25519_PKCS8_PREFIX.length + 32 && bytesPrefixMatchWin(bytes, ED25519_PKCS8_PREFIX)) {
        const pub = nativeCryptoEd25519(1, bytes.subarray(ED25519_PKCS8_PREFIX.length));
        if (!(pub instanceof Uint8Array)) throw new Error('Failed to derive Ed25519 public key');
        return makeEd25519KeyWin('public', pub);
      }
      throw new Error('Unsupported public key format (only Ed25519 SPKI/PKCS8 supported)');
    };
    cryptoMod.createPrivateKey = function createPrivateKey(input) {
      if (input && typeof input === 'object' && input._ed25519Raw && input.type === 'private') return input;
      const keyData = (input && typeof input === 'object' && 'key' in input) ? input.key : input;
      const bytes = decodePemOrDerWin(keyData);
      if (bytes.byteLength === ED25519_PKCS8_PREFIX.length + 32 && bytesPrefixMatchWin(bytes, ED25519_PKCS8_PREFIX)) {
        return makeEd25519KeyWin('private', bytes.subarray(ED25519_PKCS8_PREFIX.length));
      }
      throw new Error('Unsupported private key format (only Ed25519 PKCS8 supported)');
    };
    cryptoMod.generateKeyPairSync = function generateKeyPairSync(type, options) {
      if (String(type).toLowerCase() !== 'ed25519') throw new Error(`Unsupported key pair type: ${type}`);
      const pair = nativeCryptoEd25519(0);
      if (!(pair instanceof Uint8Array) || pair.byteLength !== 64) throw new Error('Ed25519 key generation failed');
      const priv = makeEd25519KeyWin('private', pair.subarray(0, 32));
      const pub = makeEd25519KeyWin('public', pair.subarray(32, 64));
      return {
        publicKey: options && options.publicKeyEncoding ? pub.export(options.publicKeyEncoding) : pub,
        privateKey: options && options.privateKeyEncoding ? priv.export(options.privateKeyEncoding) : priv,
      };
    };
    cryptoMod.sign = function sign(algorithm, data, key) {
      const kObj = (key && key._ed25519Raw) ? key : cryptoMod.createPrivateKey(key);
      const msg = data instanceof ArrayBuffer ? new Uint8Array(data) : toUint8(data);
      const sig = nativeCryptoEd25519(2, kObj._ed25519Raw, msg);
      if (!(sig instanceof Uint8Array)) throw new Error('Ed25519 signing failed');
      return Buffer.from(sig);
    };
    cryptoMod.verify = function verify(algorithm, data, key, signature) {
      const kObj = (key && key._ed25519Raw) ? key : cryptoMod.createPublicKey(key);
      const pubRaw = kObj.type === 'public' ? kObj._ed25519Raw : nativeCryptoEd25519(1, kObj._ed25519Raw);
      const msg = data instanceof ArrayBuffer ? new Uint8Array(data) : toUint8(data);
      const sig = signature instanceof ArrayBuffer ? new Uint8Array(signature) : toUint8(signature);
      return Boolean(nativeCryptoEd25519(3, pubRaw, msg, sig));
    };
  }
  cryptoMod.subtle = subtleCrypto;
  cryptoMod.webcrypto = {
    subtle: subtleCrypto,
    randomUUID: cryptoMod.randomUUID,
    getRandomValues(arr) {
      const v = new Uint8Array(arr.buffer, arr.byteOffset, arr.byteLength);
      nativeRandomBytes(v);
      return arr;
    },
  };
  cryptoMod.default = cryptoMod;

  if (!globalThis.crypto) {
    globalThis.crypto = {
      subtle: subtleCrypto,
      randomUUID: cryptoMod.randomUUID,
      getRandomValues(arr) {
        const v = new Uint8Array(arr.buffer, arr.byteOffset, arr.byteLength);
        nativeRandomBytes(v);
        return arr;
      },
    };
  } else if (!globalThis.crypto.subtle) {
    globalThis.crypto.subtle = subtleCrypto;
  }

  // -------------------------------------------------------------------------
  // node:zlib
  // -------------------------------------------------------------------------
  const zlibMod = {
    gzipSync(input) { return Buffer.from(nativeGzip(0, toUint8(input))); },
    gunzipSync(input) { return Buffer.from(nativeGzip(1, toUint8(input))); },
    deflateSync(input) { return Buffer.from(nativeGzip(3, toUint8(input))); },
    inflateSync(input) { return Buffer.from(nativeGzip(2, toUint8(input), 64 * 1024 * 1024)); },
    deflateRawSync(input) { return Buffer.from(nativeGzip(5, toUint8(input))); },
    inflateRawSync(input) { return Buffer.from(nativeGzip(4, toUint8(input), 64 * 1024 * 1024)); },
  };
  zlibMod.default = zlibMod;

  // -------------------------------------------------------------------------
  // node:url, node:util, stream/consumers, bun:sqlite, bun:ffi
  // -------------------------------------------------------------------------
  function fileURLToPath(u) {
    const url = u instanceof URL ? u : new URL(String(u));
    let p = decodeURIComponent(url.pathname);
    if (/^\/[a-zA-Z]:/.test(p)) p = p.slice(1);
    return p.replace(/\//g, '\\');
  }
  function pathToFileURL(p) {
    const abs = pathMod.resolve(String(p)).replace(/\\/g, '/');
    return new URL(`file:///${abs.replace(/^\/+/, '')}`);
  }
  const urlMod = { URL: globalThis.URL, URLSearchParams: globalThis.URLSearchParams, fileURLToPath, pathToFileURL };
  if (typeof globalThis.URL === 'function') {
    if (typeof globalThis.URL.parse !== 'function') {
      globalThis.URL.parse = function parse(input, base) {
        try { return base !== undefined ? new globalThis.URL(input, base) : new globalThis.URL(input); }
        catch { return null; }
      };
    }
    if (typeof globalThis.URL.canParse !== 'function') {
      globalThis.URL.canParse = function canParse(input, base) {
        return globalThis.URL.parse(input, base) !== null;
      };
    }
  }
  urlMod.default = urlMod;

  const utilMod = {
    format(...args) { return formatArgs(args); },
    inspect(v) { return formatArg(v); },
    promisify(fn) {
      return function (...args) {
        return new Promise((resolve, reject) => {
          fn.call(this, ...args, (err, val) => err ? reject(err) : resolve(val));
        });
      };
    },
    inherits(ctor, superCtor) {
      ctor.super_ = superCtor;
      Object.setPrototypeOf(ctor.prototype, superCtor.prototype);
    },
    TextEncoder: globalThis.TextEncoder,
    TextDecoder: globalThis.TextDecoder,
    types: {
      isUint8Array: v => v instanceof Uint8Array,
      isArrayBuffer: v => v instanceof ArrayBuffer,
      isDate: v => v instanceof Date,
      isRegExp: v => v instanceof RegExp,
      isPromise: v => v instanceof Promise,
    },
  };
  utilMod.default = utilMod;

  const streamConsumers = {
    async bytes(s) { return collectBodyBytes(s); },
    async buffer(s) { return Buffer.from(await collectBodyBytes(s)); },
    async text(s) { return decodeUtf8(await collectBodyBytes(s)); },
    async json(s) { return JSON.parse(await streamConsumers.text(s)); },
    async arrayBuffer(s) { const b = await collectBodyBytes(s); return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength); },
  };
  const streamMod = { EventEmitter, Readable: EventEmitter, Writable: EventEmitter, PassThrough: EventEmitter, Transform: EventEmitter, consumers: streamConsumers };
  streamMod.default = streamMod;

  const sqliteMod = typeof sqliteFactory === 'function' && typeof nativeSqlite === 'function'
    ? sqliteFactory(nativeSqlite, Buffer)
    : { Database: class MissingSqlite { constructor() { throw new Error('bun:sqlite unavailable'); } } };

  const ffiMod = {
    dlopen() { throw new Error('bun:ffi is not supported on Windows'); },
    FFIType: {},
    ptr() { return 0; },
    CString: class CString { toString() { return ''; } },
  };

  // -------------------------------------------------------------------------
  // Bun & Home Globals
  // -------------------------------------------------------------------------
  class CryptoHasher {
    constructor(alg) { this._h = createHash(alg); }
    update(data, enc) { this._h.update(data, enc); return this; }
    digest(enc) { return this._h.digest(enc); }
  }

  const BunObj = {
    version: '1.3.0-home',
    revision: 'home',
    env: envObj,
    argv: parsedArgv,
    main: parsedArgv[1] || parsedArgv[0] || '',
    embeddedFiles: [],
    serve: bunServe,
    file(p, opts) { return new BunFile(p, opts); },
    async write(dest, data) {
      const target = dest instanceof BunFile ? dest._path : coerceFsPath(dest);
      const bytes = await collectBodyBytes(data);
      writeFileSync(target, bytes);
      return bytes.byteLength;
    },
    spawn: bunSpawn,
    spawnSync: bunSpawnSync,
    sleep(ms) { return new Promise(r => setTimeout(r, Math.max(0, Number(ms) || 0))); },
    gc() { if (typeof winGc === 'function') winGc(); },
    CryptoHasher,
    hash(data) {
      const h = createHash('sha256').update(typeof data === 'string' ? data : toUint8(data)).digest();
      let acc = 0n;
      for (let i = 0; i < 8; i++) acc = (acc << 8n) | BigInt(h[i]);
      return acc;
    },
    markdown: {
      render(text, opts) {
        if (typeof nativeMarkdown === 'function') return nativeMarkdown(String(text || ''), opts || {});
        return String(text || '');
      },
    },
    password: {
      hashSync(pw) {
        const salt = cryptoMod.randomBytes(16).toString('base64');
        const dk = cryptoMod.pbkdf2Sync(String(pw), salt, 100000, 32, 'sha256').toString('base64');
        return `$pbkdf2-sha256$i=100000$${salt}$${dk}`;
      },
      verifySync(pw, encoded) {
        const parts = String(encoded).split('$');
        if (parts[1] !== 'pbkdf2-sha256' || parts.length !== 5) return false;
        const iters = Number(parts[2].slice(2)) || 100000;
        const dk = cryptoMod.pbkdf2Sync(String(pw), parts[3], iters, 32, 'sha256');
        const exp = Buffer.from(parts[4], 'base64');
        return dk.length === exp.length && cryptoMod.timingSafeEqual(dk, exp);
      },
      async hash(pw, opts) { return BunObj.password.hashSync(pw, opts); },
      async verify(pw, h) { return BunObj.password.verifySync(pw, h); },
    },
    gzipSync: zlibMod.gzipSync,
    gunzipSync: zlibMod.gunzipSync,
    which(bin) {
      const r = bunSpawnSync(['where.exe', String(bin)], { stdout: 'pipe', stderr: 'ignore' });
      if (!r.success) return null;
      const first = r.stdout.toString('utf8').split(/\r?\n/)[0];
      return first ? first.trim() : null;
    },
    listen(opts) {
      const hostname = (opts && opts.hostname) ? String(opts.hostname) : '0.0.0.0';
      const port = (opts && opts.port !== undefined) ? Number(opts.port) : 0;
      const opened = typeof winListenOpen === 'function' ? winListenOpen(hostname, port) : null;
      if (!opened) throw makeErrnoError('EADDRINUSE', 'listen', `${hostname}:${port}`);
      let closed = false;
      return {
        hostname,
        port: opened.port,
        stop() {
          if (!closed) {
            closed = true;
            winListenClose(opened.sock);
          }
        },
        ref() {},
        unref() {},
      };
    },
    secrets: {
      async get(opts) {
        const service = String((opts && opts.service) || '');
        const name = String((opts && opts.name) || '');
        if (!service || !name || typeof winSecretGet !== 'function') return null;
        return winSecretGet(service, name);
      },
      async set(opts) {
        const service = String((opts && opts.service) || '');
        const name = String((opts && opts.name) || '');
        const value = String((opts && opts.value) ?? '');
        if (!service || !name) throw new TypeError('Bun.secrets.set requires service and name');
        if (typeof winSecretSet !== 'function' || !winSecretSet(service, name, value)) {
          throw new Error('Failed to store secret in Windows Credential Manager');
        }
      },
      async delete(opts) {
        const service = String((opts && opts.service) || '');
        const name = String((opts && opts.name) || '');
        if (!service || !name || typeof winSecretDelete !== 'function') return false;
        return Boolean(winSecretDelete(service, name));
      },
    },
  };
  globalThis.Bun = BunObj;
  globalThis.Home = BunObj;

  // Lightweight Intl fallback for slim zig-js builds without ICU
  if (typeof globalThis.Intl === 'undefined') {
    const MONTHS_EN = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    const MONTHS_ES = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];
    const pad2 = n => String(n).padStart(2, '0');
    function DateTimeFormat(locale, opts) {
      if (!(this instanceof DateTimeFormat)) return new DateTimeFormat(locale, opts);
      const o = opts && typeof opts === 'object' ? { ...opts } : {};
      this._locale = Array.isArray(locale) ? (locale[0] || 'en-US') : (locale || 'en-US');
      this._opts = o;
      this._tz = o.timeZone || envObj.TZ || 'UTC';
    }
    DateTimeFormat.prototype.resolvedOptions = function resolvedOptions() {
      return { locale: this._locale, timeZone: this._tz, calendar: 'gregory', numberingSystem: 'latn' };
    };
    DateTimeFormat.prototype.formatToParts = function formatToParts(d) {
      const dt = d instanceof Date ? d : new Date(d ?? Date.now());
      const utc = this._tz === 'UTC' || this._tz === 'Etc/UTC' || this._tz === 'GMT';
      const y = utc ? dt.getUTCFullYear() : dt.getFullYear();
      const m = (utc ? dt.getUTCMonth() : dt.getMonth()) + 1;
      const day = utc ? dt.getUTCDate() : dt.getDate();
      const h = utc ? dt.getUTCHours() : dt.getHours();
      const min = utc ? dt.getUTCMinutes() : dt.getMinutes();
      const sec = utc ? dt.getUTCSeconds() : dt.getSeconds();
      return [
        { type: 'year', value: String(y) }, { type: 'literal', value: '-' },
        { type: 'month', value: pad2(m) }, { type: 'literal', value: '-' },
        { type: 'day', value: pad2(day) }, { type: 'literal', value: ' ' },
        { type: 'hour', value: pad2(h) }, { type: 'literal', value: ':' },
        { type: 'minute', value: pad2(min) }, { type: 'literal', value: ':' },
        { type: 'second', value: pad2(sec) },
      ];
    };
    DateTimeFormat.prototype.format = function format(d) {
      const dt = d instanceof Date ? d : new Date(d ?? Date.now());
      const utc = this._tz === 'UTC' || this._tz === 'Etc/UTC' || this._tz === 'GMT';
      const y = utc ? dt.getUTCFullYear() : dt.getFullYear();
      const mi = utc ? dt.getUTCMonth() : dt.getMonth();
      const day = utc ? dt.getUTCDate() : dt.getDate();
      const h = utc ? dt.getUTCHours() : dt.getHours();
      const min = utc ? dt.getUTCMinutes() : dt.getMinutes();
      if (this._opts.hour && !this._opts.year && !this._opts.month && !this._opts.day) return pad2(h);
      if (this._opts.month === 'short' && this._opts.day) {
        const isEs = String(this._locale).toLowerCase().startsWith('es');
        const names = isEs ? MONTHS_ES : MONTHS_EN;
        const datePart = isEs
          ? (this._opts.year ? `${day} ${names[mi]} ${y}` : `${day} ${names[mi]}`)
          : (this._opts.year ? `${names[mi]} ${day}, ${y}` : `${names[mi]} ${day}`);
        return this._opts.hour ? `${datePart}, ${pad2(h)}:${pad2(min)}` : datePart;
      }
      if (this._opts.year && this._opts.month && this._opts.day) {
        const base = `${y}-${pad2(mi + 1)}-${pad2(day)}`;
        return this._opts.hour ? `${base}, ${pad2(h)}:${pad2(min)}` : base;
      }
      return dt.toISOString();
    };
    class Segmenter {
      constructor(locale, opts) { this._locale = locale || 'en'; this._opts = opts || {}; }
      segment(str) {
        const s = String(str);
        return {
          *[Symbol.iterator]() {
            let i = 0;
            for (const ch of s) { yield { segment: ch, index: i, input: s }; i += ch.length; }
          },
        };
      }
    }
    function NumberFormat(locale, opts) {
      if (!(this instanceof NumberFormat)) return new NumberFormat(locale, opts);
      this._locale = locale || 'en-US';
      this._opts = opts || {};
    }
    NumberFormat.prototype.format = function format(n) { return String(n); };
    function Collator(locale, opts) {
      if (!(this instanceof Collator)) return new Collator(locale, opts);
      this._locale = locale || 'en-US';
      this._opts = opts || {};
    }
    Collator.prototype.compare = function compare(a, b) { return a < b ? -1 : a > b ? 1 : 0; };
    globalThis.Intl = { DateTimeFormat, Segmenter, NumberFormat, Collator };
  }

  class AsyncLocalStorage {
    constructor() { this._store = undefined; }
    getStore() { return this._store; }
    run(store, fn, ...args) {
      const prev = this._store;
      this._store = store;
      try { return fn(...args); } finally { this._store = prev; }
    }
    enterWith(store) { this._store = store; }
    exit(fn, ...args) { return this.run(undefined, fn, ...args); }
    static snapshot() {
      return function runInSnapshot(fn, ...args) { return fn.apply(this, args); };
    }
    static bind(fn) { return fn; }
  }
  if (typeof globalThis.CompressionStream !== 'function') {
    function makeWinZlibTransform(format, compress) {
      const fmt = String(format || '').toLowerCase();
      const chunks = [];
      let ctrl;
      const readable = new HomeReadableStream({ start(c) { ctrl = c; } });
      const writable = {
        getWriter() {
          return {
            async write(chunk) { if (chunk !== undefined && chunk !== null) chunks.push(toUint8(chunk)); },
            async close() {
              try {
                const input = concatUint8(chunks);
                let out;
                if (fmt === 'gzip') out = compress ? zlibMod.gzipSync(input) : zlibMod.gunzipSync(input);
                else if (fmt === 'deflate') out = compress ? zlibMod.deflateSync(input) : zlibMod.inflateSync(input);
                else if (fmt === 'deflate-raw') out = compress ? zlibMod.deflateRawSync(input) : zlibMod.inflateRawSync(input);
                else throw new TypeError(`Unsupported compression format: ${format}`);
                if (out && out.byteLength > 0) ctrl.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
                ctrl.close();
              } catch (e) { ctrl.error(e); }
            },
            async abort(err) { ctrl.error(err); },
          };
        },
      };
      return { readable, writable };
    }
    globalThis.CompressionStream = class CompressionStream {
      constructor(format) { const p = makeWinZlibTransform(format, true); this.readable = p.readable; this.writable = p.writable; }
    };
    globalThis.DecompressionStream = class DecompressionStream {
      constructor(format) { const p = makeWinZlibTransform(format, false); this.readable = p.readable; this.writable = p.writable; }
    };
  }
  if (typeof HomeReadableStream.prototype.pipeThrough !== 'function') {
    HomeReadableStream.prototype.pipeThrough = function pipeThrough(transform) {
      const reader = this.getReader();
      const writer = transform.writable.getWriter();
      (async () => {
        try {
          while (true) {
            const step = await reader.read();
            if (step.done) break;
            await writer.write(step.value);
          }
          await writer.close();
        } catch (err) {
          if (typeof writer.abort === 'function') await writer.abort(err);
        }
      })();
      return transform.readable;
    };
  }
  if (typeof globalThis.ReadableStream === 'function' && globalThis.ReadableStream.prototype) {
    const rsProto = globalThis.ReadableStream.prototype;
    if (typeof rsProto.values !== 'function') {
      rsProto.values = async function* values(options) {
        const preventCancel = Boolean(options && options.preventCancel);
        const reader = this.getReader();
        let finished = false;
        try {
          while (true) {
            const step = await reader.read();
            if (step.done) {
              finished = true;
              return;
            }
            yield step.value;
          }
        } finally {
          if (!finished && !preventCancel && typeof reader.cancel === 'function') {
            try { await reader.cancel(); } catch {}
          }
          if (reader.closed && typeof reader.closed.catch === 'function') {
            reader.closed.catch(() => {});
          }
          if (typeof reader.releaseLock === 'function') {
            try { reader.releaseLock(); } catch {}
          }
        }
      };
    }
    if (typeof rsProto[Symbol.asyncIterator] !== 'function') {
      rsProto[Symbol.asyncIterator] = rsProto.values;
    }
  }
  const asyncHooksMod = { AsyncLocalStorage, default: { AsyncLocalStorage } };
  const diagChannels = new Map();
  const diagnosticsChannelMod = {
    channel(name) {
      if (!diagChannels.has(name)) {
        const subs = new Set();
        diagChannels.set(name, {
          name,
          get hasSubscribers() { return subs.size > 0; },
          subscribe(fn) { subs.add(fn); },
          unsubscribe(fn) { return subs.delete(fn); },
          publish(msg) { for (const fn of subs) fn(msg, name); },
        });
      }
      return diagChannels.get(name);
    },
    hasSubscribers(name) { return Boolean(diagChannels.get(name)?.hasSubscribers); },
    subscribe(name, fn) { diagnosticsChannelMod.channel(name).subscribe(fn); },
    unsubscribe(name, fn) { return diagnosticsChannelMod.channel(name).unsubscribe(fn); },
  };
  const timersPromisesMod = {
    setTimeout(delay = 1, value, options) {
      return new Promise((resolve, reject) => {
        const sig = options && options.signal;
        if (sig && sig.aborted) { reject(sig.reason || Object.assign(new Error('Aborted'), { name: 'AbortError' })); return; }
        const id = setTimeout(() => resolve(value), Math.max(0, Number(delay) || 0));
        if (sig && typeof sig.addEventListener === 'function') {
          sig.addEventListener('abort', () => {
            clearTimeout(id);
            reject(sig.reason || Object.assign(new Error('Aborted'), { name: 'AbortError' }));
          }, { once: true });
        }
      });
    },
    setImmediate(value) { return new Promise(resolve => setTimeout(() => resolve(value), 0)); },
  };
  const netStub = {
    isIP(input) {
      const s = String(input || '');
      if (/^(\d{1,3}\.){3}\d{1,3}$/.test(s) && s.split('.').every(p => Number(p) <= 255)) return 4;
      if (s.includes(':')) return 6;
      return 0;
    },
    isIPv4(input) { return netStub.isIP(input) === 4; },
    isIPv6(input) { return netStub.isIP(input) === 6; },
    createConnection() { throw new Error('node:net.createConnection is not supported on Windows'); },
    connect() { return netStub.createConnection(); },
    createServer() { throw new Error('node:net.createServer is not supported on Windows'); },
  };
  const dnsLookup = async (host, opts) => {
    const all = Boolean(opts && typeof opts === 'object' && opts.all);
    const clean = String(host || '').replace(/^\[|\]$/g, '');
    const ipVer = netStub.isIP(clean);
    if (ipVer) return all ? [{ address: clean, family: ipVer }] : { address: clean, family: ipVer };
    if (clean.toLowerCase() === 'localhost') {
      return all ? [{ address: '127.0.0.1', family: 4 }, { address: '::1', family: 6 }] : { address: '127.0.0.1', family: 4 };
    }
    const records = [];
    const seen = new Set();
    const push = (addr) => {
      const a = String(addr || '').trim();
      const f = netStub.isIP(a);
      if (f && !seen.has(a)) { seen.add(a); records.push({ address: a, family: f }); }
    };
    const r = BunObj.spawnSync([
      'powershell.exe', '-NoLogo', '-NoProfile', '-NonInteractive', '-Command',
      '[System.Net.Dns]::GetHostAddresses($env:HOME_DNS_HOST) | ForEach-Object { $_.IPAddressToString }',
    ], { stdout: 'pipe', stderr: 'pipe', env: { ...procObj.env, HOME_DNS_HOST: clean } });
    if (r.exitCode === 0) {
      for (const line of r.stdout.toString().split(/\r?\n/)) push(line);
    }
    if (!records.length) {
      const err = new Error('getaddrinfo ENOTFOUND ' + clean);
      err.code = 'ENOTFOUND';
      throw err;
    }
    return all ? records : records[0];
  };
  const dnsPromisesStub = {
    lookup: dnsLookup,
    resolve4: async (h) => (await dnsLookup(h, { all: true })).filter((r) => r.family === 4).map((r) => r.address),
    resolve6: async (h) => (await dnsLookup(h, { all: true })).filter((r) => r.family === 6).map((r) => r.address),
  };
  const dnsMod = {
    lookup(h, o, cb) {
      const fn = typeof o === 'function' ? o : cb;
      const opt = typeof o === 'function' ? {} : o;
      dnsLookup(h, opt).then(
        (r) => (Array.isArray(r) ? fn(null, r) : fn(null, r.address, r.family)),
        (err) => fn(err),
      );
    },
    promises: dnsPromisesStub,
    default: { lookup: null, promises: dnsPromisesStub },
  };
  dnsMod.default.lookup = dnsMod.lookup;
  if (fsMod.realpathSync && !fsMod.realpathSync.native) fsMod.realpathSync.native = fsMod.realpathSync;
  if (typeof osMod.networkInterfaces !== 'function') osMod.networkInterfaces = () => ({});
  if (typeof globalThis.URL === 'function') {
    if (typeof globalThis.URL.parse !== 'function') {
      globalThis.URL.parse = (u, b) => { try { return b !== undefined ? new globalThis.URL(u, b) : new globalThis.URL(u); } catch { return null; } };
    }
    if (typeof globalThis.URL.canParse !== 'function') {
      globalThis.URL.canParse = (u, b) => globalThis.URL.parse(u, b) !== null;
    }
  }
  if (!BunObj.stdout && typeof BunObj.write === 'function') {
    const stdOutHandle = { _std: 1 };
    const stdErrHandle = { _std: 2 };
    const origWrite = BunObj.write.bind(BunObj);
    BunObj.stdout = stdOutHandle;
    BunObj.stderr = stdErrHandle;
    BunObj.write = async (dest, data) => {
      if (dest === stdOutHandle || dest === stdErrHandle) {
        const text = typeof data === 'string'
          ? data
          : new TextDecoder().decode(data instanceof Uint8Array ? data : new Uint8Array(data));
        (dest === stdErrHandle ? procObj.stderr : procObj.stdout).write(text);
        return text.length;
      }
      return origWrite(dest, data);
    };
  }
  BunObj.RedisClient = class RedisClient {
    constructor() { throw new Error('RedisClient is not available in the Windows runtime'); }
  };
  const httpStub = { STATUS_CODES: { 200: 'OK', 201: 'Created', 204: 'No Content', 302: 'Found', 400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 500: 'Internal Server Error' } };
  const tlsStub = { TLSSocket: class TLSSocket {}, connect() { throw new Error('node:tls is not available on Windows'); }, createSecureContext() { return {}; }, rootCertificates: [] };
  const streamPromisesMod = { async pipeline(...streams) { return streams[streams.length - 1]; }, async finished() {} };
  const ttyMod = { isatty() { return false; }, ReadStream: class {}, WriteStream: class {} };
  const rlMod = { createInterface() { return { question(_q, cb) { if (cb) cb(''); }, close() {}, on() { return this; }, once() { return this; } }; } };
  const perfHooksMod = { performance: { now: () => winNowMs(), timeOrigin: Date.now() } };
  const v8Mod = { serialize: (v) => Buffer.from(JSON.stringify(v)), deserialize: (b) => JSON.parse(Buffer.from(b).toString('utf8')), getHeapStatistics() { return { total_heap_size: 0, used_heap_size: 0, heap_size_limit: 0 }; } };
  const workerThreadsMod = { isMainThread: true, threadId: 0, parentPort: null, workerData: null, Worker: class { constructor() { throw new Error('node:worker_threads is not available on Windows'); } } };
  const moduleMod = {
    createRequire(referrer) {
      const file = coerceFsPath(typeof referrer === 'string' && /^file:/i.test(referrer) ? new URL(referrer) : referrer);
      // The module loader replaces Home.createRequire once it is installed.
      return pathMod.isAbsolute(file) ? globalThis.Home.createRequire(file) : homeRequire;
    },
    builtinModules: [],
  };
  const dgramStub = { createSocket() { throw new Error('node:dgram is not available on Windows'); } };
  const clusterStub = { isPrimary: true, isMaster: true, isWorker: false, workers: {} };
  const vmStub = { runInNewContext: () => undefined, runInThisContext: () => undefined, createContext: (x) => x || {} };
  const inspectorStub = { url: () => undefined, open() {}, close() {}, Session: class {} };
  BunObj.createRequire = () => homeRequire;

  // -------------------------------------------------------------------------
  // Built-in Module Registry
  // -------------------------------------------------------------------------
  const modules = Object.assign(Object.create(null), {
    'node:fs': fsMod, fs: fsMod,
    'node:fs/promises': fsPromises, 'fs/promises': fsPromises,
    'node:path': pathMod, path: pathMod, 'node:path/win32': win32Path, 'node:path/posix': posixPath,
    'path/win32': win32Path, 'path/posix': posixPath,
    'node:os': osMod, os: osMod,
    'node:child_process': cpMod, child_process: cpMod,
    'node:crypto': cryptoMod, crypto: cryptoMod,
    'node:zlib': zlibMod, zlib: zlibMod,
    'node:events': EventEmitter, events: EventEmitter,
    'node:buffer': { Buffer, default: { Buffer } }, buffer: { Buffer, default: { Buffer } },
    'node:url': urlMod, url: urlMod,
    'node:util': utilMod, util: utilMod,
    'node:util/types': utilMod.types, 'util/types': utilMod.types,
    'node:process': procObj, process: procObj,
    'node:stream': streamMod, stream: streamMod,
    'node:stream/consumers': streamConsumers, 'stream/consumers': streamConsumers,
    'node:stream/promises': streamPromisesMod, 'stream/promises': streamPromisesMod,
    'node:timers/promises': timersPromisesMod, 'timers/promises': timersPromisesMod,
    'node:async_hooks': asyncHooksMod, async_hooks: asyncHooksMod,
    'node:diagnostics_channel': diagnosticsChannelMod, diagnostics_channel: diagnosticsChannelMod,
    'node:net': netStub, net: netStub,
    'node:dns': dnsMod, dns: dnsMod,
    'node:dns/promises': dnsPromisesStub, 'dns/promises': dnsPromisesStub,
    'node:http': httpStub, http: httpStub,
    'node:https': httpStub, https: httpStub,
    'node:http2': { constants: {}, connect() { throw new Error('node:http2 unavailable'); }, createServer() { throw new Error('node:http2 unavailable'); } },
    http2: { constants: {}, connect() { throw new Error('node:http2 unavailable'); }, createServer() { throw new Error('node:http2 unavailable'); } },
    'node:dgram': dgramStub, dgram: dgramStub,
    'node:cluster': clusterStub, cluster: clusterStub,
    'node:tls': tlsStub, tls: tlsStub,
    'node:tty': ttyMod, tty: ttyMod,
    'node:readline': rlMod, readline: rlMod,
    'node:perf_hooks': perfHooksMod, perf_hooks: perfHooksMod,
    'node:v8': v8Mod, v8: v8Mod,
    'node:vm': vmStub, vm: vmStub,
    'node:inspector': inspectorStub, inspector: inspectorStub,
    'node:worker_threads': workerThreadsMod, worker_threads: workerThreadsMod,
    'node:module': moduleMod, module: moduleMod,
    'bun:sqlite': sqliteMod,
    'bun:ffi': (globalThis.__home_tool_builtins && globalThis.__home_tool_builtins['bun:ffi']) || ffiMod,
    'bun:test': {},
    bun: { ...BunObj, default: BunObj },
  });

  function homeRequire(id) {
    const key = String(id);
    if (key in modules) return modules[key];
    throw makeErrnoError('MODULE_NOT_FOUND', 'require', key, `Cannot find module '${key}'`);
  }
  globalThis.__home_tool_builtins = modules;
  globalThis.__home_require = homeRequire;
  globalThis.__zigjs_require = homeRequire;
  if (typeof globalThis.require !== 'function') globalThis.require = homeRequire;

  // -------------------------------------------------------------------------
  // Event Loop Tick Driver (timers, fetches, child pipes)
  // Returns: -2 if work ran this tick, >=0 ms until next wake, -1 if idle
  // -------------------------------------------------------------------------
  winSetExitHooks(function uncaught(reason, origin, promise) {
    if (origin === 'unhandledRejection' && procObj.listenerCount('unhandledRejection') > 0) {
      procObj.emit('unhandledRejection', reason, promise);
      return;
    }
    if (procObj.listenerCount('uncaughtException') > 0) {
      procObj.emit('uncaughtException', reason, origin);
      return;
    }
    winWriteStd(2, `Uncaught ${formatArg(reason)}\n`);
    procObj.exitCode = 1;
    procObj.exit(1);
  }, function naturalExit() {
    const code = () => Number(procObj.exitCode) || 0;
    procObj.emit('exit', code());
    return code();
  });

  winSetEventTick(function eventTick() {
    let didWork = false;
    drainMicroQueue();

    // 1. Poll in-flight fetches
    if (activeFetches.size > 0) {
      for (const [id, entry] of Array.from(activeFetches.entries())) {
        const res = winFetchPoll(id);
        if (!res) continue;
        activeFetches.delete(id);
        if (entry.settled) continue;
        entry.settled = true;
        didWork = true;
        if (res.error) {
          entry.reject(new TypeError(res.error));
        } else {
          let hdrs = [];
          try { hdrs = JSON.parse(res.headersJson || '[]'); } catch {}
          entry.resolve(new HomeResponse(res.body || new Uint8Array(0), {
            status: res.status || 200,
            headers: hdrs,
            url: res.url || '',
          }));
        }
      }
    }

    // 2. Poll active subprocess pipes & exit codes
    if (activeProcs.size > 0) {
      for (const p of Array.from(activeProcs)) {
        if (p._poll()) didWork = true;
      }
    }

    // 2b. Poll active streaming HTTP responses for client disconnect
    if (activeHttpStreams.size > 0 && typeof winHttpStreamOpen === 'function') {
      for (const st of Array.from(activeHttpStreams)) {
        if (!winHttpStreamOpen(st.reqId)) {
          activeHttpStreams.delete(st);
          didWork = true;
          st.abort();
        }
      }
    }

    // 3. Fire due timers
    const now = winNowMs();
    let nextDue = Infinity;
    let hasRefTimer = false;
    for (const t of Array.from(timers.values())) {
      if (t.due <= now) {
        if (t.interval > 0) t.due = now + t.interval;
        else timers.delete(t.id);
        didWork = true;
        t.fn(...t.args);
      } else {
        if (t.ref) hasRefTimer = true;
        if (t.due < nextDue) nextDue = t.due;
      }
    }

    drainMicroQueue();

    if (didWork) return -2;

    let hasRefProc = false;
    for (const p of activeProcs) {
      if (p.refed !== false) { hasRefProc = true; break; }
    }
    if (hasRefProc || activeFetches.size > 0 || activeHttpStreams.size > 0) return 10;
    if (hasRefTimer && nextDue < Infinity) return Math.max(1, Math.min(250, nextDue - winNowMs()));
    return -1;
  });
})();
