// Home Application Runtime Host Layer (for `home-app` and `home-tool`).
// Augments `globalThis.__home_tool_builtins` and `globalThis.Bun` / `Home`
// with concurrent HTTP/1.1 serving, non-blocking native TLS fetch, streaming
// async subprocess pipes, zero-copy POSIX file I/O, and POSIX signal dispatch.
(function () {
  'use strict';

  const httpServe = globalThis.__home_app_http_serve;
  const httpServeRaw = globalThis.__home_app_http_serve_raw;
  const httpFinish = globalThis.__home_app_http_finish;
  const httpFinishRaw = globalThis.__home_app_http_finish_raw;
  const httpStreamStart = globalThis.__home_app_http_stream_start;
  const httpStreamChunk = globalThis.__home_app_http_stream_chunk;
  const httpStreamEnd = globalThis.__home_app_http_stream_end;
  const httpStreamOpen = globalThis.__home_app_http_stream_open;
  const httpStop = globalThis.__home_app_http_stop;
  const tcpListenOpen = globalThis.__home_app_listen_open;
  const tcpListenClose = globalThis.__home_app_listen_close;
  const fetchStart = globalThis.__home_app_fetch_start;
  const fetchPoll = globalThis.__home_app_fetch_poll;
  const spawnAsyncNative = globalThis.__home_app_spawn_async;
  const fdAdopt = globalThis.__home_app_fd_adopt;
  const fdWatch = globalThis.__home_app_fd_watch;
  const waitpidNative = globalThis.__home_app_waitpid;
  const killNative = globalThis.__home_app_kill;
  const fdReadInto = globalThis.__home_app_fd_read_into;
  const fdWriteFrom = globalThis.__home_app_fd_write_from;
  const fdClose = globalThis.__home_app_fd_close;
  const fdPoll = globalThis.__home_app_fd_poll;
  const takeSignals = globalThis.__home_app_take_signals;
  const fsReadInto = globalThis.__home_app_fs_read_into;
  const fsWriteFrom = globalThis.__home_app_fs_write_from;
  const fsOpendirCheck = globalThis.__home_app_fs_opendir_check;
  const fsStatfs = globalThis.__home_app_fs_statfs;
  const fsRmdir = globalThis.__home_app_fs_rmdir;
  const fsTruncate = globalThis.__home_app_fs_truncate;
  const fsSymlink = globalThis.__home_app_fs_symlink;
  const fsReadlink = globalThis.__home_app_fs_readlink;
  const fsLink = globalThis.__home_app_fs_link;
  const fsUtimes = globalThis.__home_app_fs_utimes;
  const fsFdOpen = globalThis.__home_app_fs_fd_open;
  const fsFdPread = globalThis.__home_app_fs_fd_pread;
  const fsFdPwrite = globalThis.__home_app_fs_fd_pwrite;
  const fsFdFstat = globalThis.__home_app_fs_fd_fstat;
  const fsFdFsync = globalThis.__home_app_fs_fd_fsync;
  const fsFdFtruncate = globalThis.__home_app_fs_fd_ftruncate;
  const osLoadavg = globalThis.__home_app_os_loadavg;
  const osSysinfo = globalThis.__home_app_os_sysinfo;
  const osNetIfaces = globalThis.__home_app_os_network_interfaces;
  const processPpid = globalThis.__home_app_process_ppid;
  const processExecPath = globalThis.__home_app_process_exec_path;
  const bufIndexOfNative = globalThis.__home_app_buf_index_of;
  const bufToStringNative = globalThis.__home_app_buf_to_string;
  const bufFromStringNative = globalThis.__home_app_buf_from_string;
  const gcRequestNative = globalThis.__home_app_gc;
  const blobBytesNative = globalThis.__home_tool_blob_bytes;
  delete globalThis.__home_tool_blob_bytes;
  const blobs = globalThis.__home_tool_blobs;
  delete globalThis.__home_tool_blobs;
  const setEventTick = globalThis.__home_app_set_event_tick;
  const quiesceTestLoop = globalThis.__home_app_quiesce_test_loop;
  const waitForPromise = globalThis.__home_app_wait_for_promise;
  const stopWaiting = globalThis.__home_app_stop_waiting;
  const fullAppMode = Boolean(globalThis.__home_app_full_mode);

  const internalNames = [
    '__home_app_http_serve', '__home_app_http_serve_raw', '__home_app_http_finish', '__home_app_http_finish_raw', '__home_app_http_stream_start',
    '__home_app_http_stream_chunk', '__home_app_http_stream_end', '__home_app_http_stream_open',
    '__home_app_http_stop', '__home_app_listen_open', '__home_app_listen_close',
    '__home_app_fetch_start', '__home_app_fetch_poll',
    '__home_app_spawn_async', '__home_app_fd_adopt', '__home_app_fd_watch', '__home_app_waitpid', '__home_app_kill',
    '__home_app_fd_read_into', '__home_app_fd_write_from', '__home_app_fd_close', '__home_app_fd_poll', '__home_app_take_signals',
    '__home_app_fs_read_into', '__home_app_fs_write_from', '__home_app_fs_opendir_check',
    '__home_app_fs_statfs', '__home_app_fs_rmdir', '__home_app_fs_truncate',
    '__home_app_fs_symlink', '__home_app_fs_readlink', '__home_app_fs_link', '__home_app_fs_utimes',
    '__home_app_fs_fd_open', '__home_app_fs_fd_pread', '__home_app_fs_fd_pwrite',
    '__home_app_fs_fd_fstat', '__home_app_fs_fd_fsync', '__home_app_fs_fd_ftruncate',
    '__home_app_os_loadavg', '__home_app_os_sysinfo', '__home_app_os_network_interfaces',
    '__home_app_process_ppid', '__home_app_process_exec_path', '__home_app_buf_index_of',
    '__home_app_buf_to_string', '__home_app_buf_from_string',
    '__home_app_gc', '__home_app_set_event_tick', '__home_app_quiesce_test_loop', '__home_app_full_mode',
    '__home_app_wait_for_promise', '__home_app_stop_waiting',
  ];
  for (let i = 0; i < internalNames.length; i++) {
    try { delete globalThis[internalNames[i]]; } catch {}
  }
  if (typeof quiesceTestLoop === 'function' && typeof globalThis.__home_tool_run_bun_tests === 'function') {
    globalThis.__home_tool_quiesce_test_loop = quiesceTestLoop;
    globalThis.__home_tool_waiting = { waitForPromise, stopWaiting };
  }
  if (typeof httpServeRaw === 'function' && typeof httpFinishRaw === 'function') {
    globalThis.__home_app_http_raw = { serve: httpServeRaw, finish: httpFinishRaw, stop: httpStop };
  }

  const builtins = globalThis.__home_tool_builtins || {};
  const { isArrayBuffer } = builtins['util/types'];
  const urlBuilt = builtins['node:url'] || builtins.url;
  if (urlBuilt) {
    if (typeof globalThis.URL !== 'function' && typeof urlBuilt.URL === 'function') globalThis.URL = urlBuilt.URL;
    if (typeof globalThis.URLSearchParams !== 'function' && typeof urlBuilt.URLSearchParams === 'function') globalThis.URLSearchParams = urlBuilt.URLSearchParams;
  }
  const fs = builtins['node:fs'] || builtins.fs;
  const fsPromises = builtins['node:fs/promises'] || builtins['fs/promises'];
  const pathMod = builtins['node:path'] || builtins.path;
  const osMod = builtins['node:os'] || builtins.os;
  const cryptoMod = builtins['node:crypto'] || builtins.crypto;
  const childProc = builtins['node:child_process'] || builtins.child_process;
  const eventsMod = builtins['node:events'] || builtins.events;
  const EventEmitter = (eventsMod && eventsMod.EventEmitter) || class MiniEE {
    constructor() { this._l = Object.create(null); }
    on(e, fn) { (this._l[e] || (this._l[e] = [])).push(fn); return this; }
    addListener(e, fn) { return this.on(e, fn); }
    once(e, fn) { const w = (...a) => { this.off(e, w); fn.apply(this, a); }; return this.on(e, w); }
    off(e, fn) { const l = this._l[e]; if (l) this._l[e] = l.filter(x => x !== fn); return this; }
    removeListener(e, fn) { return this.off(e, fn); }
    removeAllListeners(e) { if (e) delete this._l[e]; else this._l = Object.create(null); return this; }
    listeners(e) { return (this._l[e] || []).slice(); }
    listenerCount(e) { return (this._l[e] || []).length; }
    emit(e, ...a) { const l = (this._l[e] || []).slice(); for (let i = 0; i < l.length; i++) l[i].apply(this, a); return l.length > 0; }
  };
  const BufferCtor = globalThis.Buffer || (builtins['node:buffer'] && builtins['node:buffer'].Buffer) || Uint8Array;
  const encoder = typeof TextEncoder === 'function' ? new TextEncoder() : null;
  const decoder = typeof TextDecoder === 'function' ? new TextDecoder('utf-8') : null;

  function encodeUtf8(str) {
    if (typeof bufFromStringNative === 'function') return bufFromStringNative(String(str), 0);
    if (encoder) return encoder.encode(str);
    return BufferCtor.from(str, 'utf8');
  }
  function decodeUtf8(bytes) {
    if (!bytes || bytes.byteLength === 0) return '';
    if (typeof bufToStringNative === 'function') {
      const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
      return bufToStringNative(view, 0, view.byteLength, 0);
    }
    if (decoder) return decoder.decode(bytes);
    return BufferCtor.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('utf8');
  }

  const APP_ERRNO_DESC = {
    ENOENT: 'no such file or directory',
    EACCES: 'permission denied',
    EEXIST: 'file already exists',
    EISDIR: 'illegal operation on a directory',
    ENOTDIR: 'not a directory',
    ENOTEMPTY: 'directory not empty',
    EBADF: 'bad file descriptor',
    EINVAL: 'invalid argument',
    EMFILE: 'too many open files',
    ENOSPC: 'no space left on device',
    EPERM: 'operation not permitted',
    EROFS: 'read-only file system',
    EIO: 'i/o error',
  };

  function makeErrnoError(code, syscall, targetPath, msg) {
    const desc = APP_ERRNO_DESC[code];
    const defaultMsg = desc
      ? `${code}: ${desc}, ${syscall}${targetPath ? ` '${targetPath}'` : ''}`
      : `${code}: ${syscall}${targetPath ? ` '${targetPath}'` : ''}`;
    const err = new Error(msg || defaultMsg);
    err.code = code;
    err.syscall = syscall;
    if (targetPath !== undefined) err.path = targetPath;
    return err;
  }

  function mimeForPath(p) {
    if (blobs) return blobs.typeForPath(String(p || ''));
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
      case 'gif': return 'image/gif';
      case 'ico': return 'image/x-icon';
      case 'woff': return 'font/woff';
      case 'woff2': return 'font/woff2';
      case 'ttf': return 'font/ttf';
      case 'txt': case 'md': case 'log': return 'text/plain; charset=utf-8';
      case 'xml': case 'plist': return 'application/xml; charset=utf-8';
      case 'wasm': return 'application/wasm';
      case 'pdf': return 'application/pdf';
      case 'zip': return 'application/zip';
      case 'dmg': return 'application/octet-stream';
      default: return 'application/octet-stream';
    }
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

  function toUint8(val) {
    if (val === null || val === undefined) return new Uint8Array(0);
    if (val instanceof Uint8Array) return val;
    if (ArrayBuffer.isView(val)) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
    if (isArrayBuffer(val)) return new Uint8Array(val);
    if (typeof val === 'string') return encodeUtf8(val);
    if (typeof val === 'object') {
      if (val._bytes instanceof Uint8Array) return val._bytes;
      const blobBytes = typeof blobBytesNative === 'function' ? blobBytesNative(val) : null;
      if (blobBytes) return blobBytes;
    }
    return encodeUtf8(String(val));
  }

  // -------------------------------------------------------------------------
  // Full Node Buffer encodings (ascii, latin1, binary, utf16le, ucs2) in fullAppMode
  // -------------------------------------------------------------------------

  if (fullAppMode && BufferCtor && BufferCtor !== Uint8Array) {
    const origFrom = BufferCtor.from.bind(BufferCtor);
    const origByteLength = BufferCtor.byteLength.bind(BufferCtor);
    const origToString = BufferCtor.prototype.toString;
    const origWrite = BufferCtor.prototype.write;
    const origIndexOf = BufferCtor.prototype.indexOf;

    // enc_code: 0=utf8, 1=hex, 2=base64, 3=base64url, 4=ascii, 5=latin1/binary, 6=utf16le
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

    function wrapAsBuffer(u8) {
      Object.setPrototypeOf(u8, BufferCtor.prototype);
      return u8;
    }

    BufferCtor.from = function from(value, encodingOrOffset, length) {
      if (typeof value === 'string') {
        const code = encToCode(encodingOrOffset, true);
        if (code >= 0) return wrapAsBuffer(bufFromStringNative(value, code));
      }
      return origFrom(value, encodingOrOffset, length);
    };

    BufferCtor.byteLength = function byteLength(value, enc) {
      if (typeof value === 'string') {
        const code = encToCode(enc, true);
        if (code === 4 || code === 5) return value.length;
        if (code === 6) return value.length * 2;
        if (code === 1) return Math.floor(value.length / 2);
        if (code === 0) {
          const nativeUtf8Len = globalThis.__home_tool_buf_utf8_len;
          if (typeof nativeUtf8Len === 'function') {
            const n = nativeUtf8Len(value);
            if (typeof n === 'number') return n;
          }
          // Zero-allocation UTF-8 byte length calculation (avoids allocating a full Uint8Array).
          let len = 0;
          const n = value.length;
          for (let i = 0; i < n; i++) {
            const c = value.charCodeAt(i);
            if (c < 0x80) len += 1;
            else if (c < 0x800) len += 2;
            else if (c >= 0xd800 && c <= 0xdbff && i + 1 < n) {
              const c2 = value.charCodeAt(i + 1);
              if (c2 >= 0xdc00 && c2 <= 0xdfff) { len += 4; i++; }
              else len += 3;
            } else len += 3;
          }
          return len;
        }
      }
      return origByteLength(value, enc);
    };

    BufferCtor.prototype.toString = function toString(enc, start, end) {
      const code = encToCode(enc, false);
      if (code >= 0) {
        const s = start === undefined ? 0 : Math.max(0, Math.min(this.byteLength, Math.trunc(Number(start)) || 0));
        const e = end === undefined ? this.byteLength : Math.max(0, Math.min(this.byteLength, Math.trunc(Number(end)) || 0));
        if (e <= s) return '';
        return bufToStringNative(this, s, e, code);
      }
      return origToString.call(this, enc, start, end);
    };
    BufferCtor.prototype.toLocaleString = BufferCtor.prototype.toString;

    BufferCtor.prototype.write = function write(str, offset, length, enc) {
      if (typeof offset === 'string') { enc = offset; offset = 0; length = this.byteLength; }
      else if (typeof length === 'string') { enc = length; length = this.byteLength - (offset || 0); }
      const code = encToCode(enc, true);
      if (code >= 0) {
        const off = Math.max(0, Math.trunc(Number(offset) || 0));
        const maxLen = Math.min(length === undefined ? this.byteLength - off : Math.max(0, Math.trunc(Number(length) || 0)), Math.max(0, this.byteLength - off));
        if (maxLen <= 0) return 0;
        const bytes = bufFromStringNative(String(str), code);
        const n = Math.min(bytes.byteLength, maxLen);
        this.set(bytes.subarray(0, n), off);
        return n;
      }
      return origWrite.call(this, str, offset, length, enc);
    };

    function fastBufSearch(haystack, value, byteOffset, enc, reverse) {
      if (typeof byteOffset === 'string') { enc = byteOffset; byteOffset = undefined; }
      let needle;
      if (typeof value === 'number') {
        needle = new Uint8Array([value & 0xff]);
      } else if (typeof value === 'string') {
        needle = BufferCtor.from(value, enc || 'utf8');
      } else if (ArrayBuffer.isView(value)) {
        needle = value instanceof Uint8Array ? value : new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
      } else {
        return origIndexOf.call(haystack, value, byteOffset, enc);
      }
      let pos = byteOffset === undefined ? (reverse ? haystack.byteLength : 0) : +byteOffset;
      if (Number.isNaN(pos)) pos = reverse ? haystack.byteLength : 0;
      pos = Math.trunc(pos);
      if (pos < 0) pos += haystack.byteLength;
      if (pos < 0 && !reverse) pos = 0;
      return bufIndexOfNative(haystack, needle, pos, reverse);
    }

    BufferCtor.prototype.indexOf = function indexOf(value, byteOffset, enc) {
      return fastBufSearch(this, value, byteOffset, enc, false);
    };

    BufferCtor.prototype.lastIndexOf = function lastIndexOf(value, byteOffset, enc) {
      return fastBufSearch(this, value, byteOffset, enc, true);
    };

    BufferCtor.prototype.includes = function includes(value, byteOffset, enc) {
      return fastBufSearch(this, value, byteOffset, enc, false) !== -1;
    };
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
      addEventListener(type, fn, opts) {
        if (opts && opts.once) this.once(type, fn); else this.on(type, fn);
      }
      removeEventListener(type, fn) { this.off(type, fn); }
      throwIfAborted() { if (this.aborted) throw this.reason; }
      _abort(reason) {
        if (this.aborted) return;
        this.aborted = true;
        if (reason !== undefined) {
          this.reason = reason;
        } else {
          this.reason = new globalThis.DOMException('The operation was aborted.', 'AbortError');
        }
        const ev = { type: 'abort', target: this };
        if (typeof this.onabort === 'function') {
          try { this.onabort(ev); } catch {}
        }
        this.emit('abort', ev);
      }
      static abort(reason) {
        const s = new AbortSignal();
        s._abort(reason);
        return s;
      }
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
    class AbortController {
      constructor() { this.signal = new globalThis.AbortSignal(); }
      abort(reason) { this.signal._abort(reason); }
    }
    globalThis.AbortController = AbortController;
  }

  class HomeHeaders {
    constructor(init) {
      this._map = new Map();
      this._cookies = [];
      if (!init) return;
      if (init instanceof HomeHeaders || (typeof init.forEach === 'function' && typeof init.get === 'function')) {
        init.forEach((v, k) => this.append(k, v));
      } else if (Array.isArray(init)) {
        for (let i = 0; i < init.length; i++) {
          if (Array.isArray(init[i]) && init[i].length >= 2) this.append(init[i][0], init[i][1]);
        }
      } else if (typeof init === 'object') {
        const keys = Object.keys(init);
        for (let i = 0; i < keys.length; i++) this.append(keys[i], init[keys[i]]);
      }
    }
    append(name, value) {
      const k = String(name).toLowerCase();
      const v = String(value);
      if (k === 'set-cookie') { this._cookies.push(v); return; }
      const ex = this._map.get(k);
      this._map.set(k, ex === undefined ? v : ex + ', ' + v);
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
    has(name) {
      const k = String(name).toLowerCase();
      return k === 'set-cookie' ? this._cookies.length > 0 : this._map.has(k);
    }
    delete(name) {
      const k = String(name).toLowerCase();
      if (k === 'set-cookie') { this._cookies = []; return; }
      this._map.delete(k);
    }
    getSetCookie() { return this._cookies.slice(); }
    _pairs() {
      const out = [];
      this._map.forEach((v, k) => out.push([k, v]));
      for (let i = 0; i < this._cookies.length; i++) out.push(['set-cookie', this._cookies[i]]);
      return out;
    }
    forEach(cb, thisArg) {
      const pairs = this._pairs();
      for (let i = 0; i < pairs.length; i++) cb.call(thisArg, pairs[i][1], pairs[i][0], this);
    }
    entries() { return this._pairs()[Symbol.iterator](); }
    keys() { return this._pairs().map(p => p[0])[Symbol.iterator](); }
    values() { return this._pairs().map(p => p[1])[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
  }
  if (typeof globalThis.Headers !== 'function') globalThis.Headers = HomeHeaders;
  const HeadersCtor = globalThis.Headers;

  function headersToPairs(h) {
    if (!h) return [];
    if (typeof h._pairs === 'function') return h._pairs();
    const out = [];
    if (typeof h.forEach === 'function') h.forEach((v, k) => out.push([k, v]));
    else if (typeof h.entries === 'function') {
      for (const pair of h.entries()) out.push([pair[0], pair[1]]);
    }
    return out;
  }

  function pipeThroughStream(stream, transform) {
    if (!transform || !transform.writable || !transform.readable) {
      throw new TypeError('pipeThrough requires a TransformStream-like object');
    }
    const reader = stream.getReader();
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
  }

  function teeStream(sourceStream) {
    if (sourceStream && typeof sourceStream.tee === 'function') {
      return sourceStream.tee();
    }
    const reader = sourceStream.getReader();
    const queues = [[], []];
    const closed = [false, false];
    let reading = false;
    let sourceDone = false;
    let sourceErr = null;
    const waiters = [[], []];

    function flushWaiters(idx) {
      while (waiters[idx].length > 0) {
        if (queues[idx].length > 0) {
          const w = waiters[idx].shift();
          w.resolve({ value: queues[idx].shift(), done: false });
        } else if (sourceErr !== null) {
          const w = waiters[idx].shift();
          w.reject(sourceErr);
        } else if (sourceDone || closed[idx]) {
          const w = waiters[idx].shift();
          w.resolve({ value: undefined, done: true });
        } else {
          break;
        }
      }
    }

    async function pull() {
      if (reading || sourceDone || sourceErr !== null) return;
      reading = true;
      try {
        const res = await reader.read();
        if (res.done) {
          sourceDone = true;
        } else {
          const chunk = res.value;
          if (!closed[0]) queues[0].push(chunk instanceof Uint8Array ? chunk.slice() : chunk);
          if (!closed[1]) queues[1].push(chunk instanceof Uint8Array ? chunk.slice() : chunk);
        }
      } catch (err) {
        sourceErr = err;
      } finally {
        reading = false;
        flushWaiters(0);
        flushWaiters(1);
      }
    }

    function makeBranch(idx) {
      let locked = false;
      const branch = {
        get locked() { return locked; },
        getReader() {
          if (locked) throw new TypeError('ReadableStream is locked');
          locked = true;
          let resolveClosed;
          const closedPromise = new Promise((r) => { resolveClosed = r; });
          return {
            closed: closedPromise,
            read() {
              if (queues[idx].length > 0) {
                return Promise.resolve({ value: queues[idx].shift(), done: false });
              }
              if (sourceErr !== null) return Promise.reject(sourceErr);
              if (sourceDone || closed[idx]) {
                resolveClosed();
                return Promise.resolve({ value: undefined, done: true });
              }
              return new Promise((resolve, reject) => {
                waiters[idx].push({ resolve, reject });
                pull();
              });
            },
            async cancel(reason) {
              closed[idx] = true;
              queues[idx].length = 0;
              flushWaiters(idx);
              resolveClosed();
              if (closed[0] && closed[1] && typeof reader.cancel === 'function') {
                await reader.cancel(reason);
              }
            },
            releaseLock() { locked = false; },
          };
        },
        tee() { return teeStream(branch); },
        async cancel(reason) {
          closed[idx] = true;
          queues[idx].length = 0;
          flushWaiters(idx);
          if (closed[0] && closed[1] && typeof reader.cancel === 'function') {
            await reader.cancel(reason);
          }
        },
        pipeThrough(transform) { return pipeThroughStream(branch, transform); },
        [Symbol.asyncIterator]() {
          const r = branch.getReader();
          return {
            next: () => r.read(),
            return: () => r.cancel().then(() => ({ value: undefined, done: true })),
          };
        },
      };
      return branch;
    }

    return [makeBranch(0), makeBranch(1)];
  }

  // Nothing is read before the first consumer asks.
  function makeByteStream(bytes) {
    return new globalThis.ReadableStream({
      pull(controller) {
        if (bytes && bytes.byteLength > 0) controller.enqueue(bytes);
        controller.close();
      },
    }, { highWaterMark: 0 });
  }

  function makeFileBackingStream(filePath, deleteOnFinish) {
    let offset = 0;
    const chunkSize = 64 * 1024;
    function cleanup() {
      if (!deleteOnFinish) return;
      deleteOnFinish = false;
      try { fs.unlinkSync(filePath); } catch {}
    }
    return new globalThis.ReadableStream({
      pull(controller) {
        const chunk = new Uint8Array(chunkSize);
        const count = fsReadInto(filePath, offset, chunk, 0, chunkSize);
        if (count > 0) {
          offset += count;
          controller.enqueue(count === chunkSize ? chunk : chunk.subarray(0, count));
          return;
        }
        cleanup();
        controller.close();
      },
      cancel: cleanup,
    }, { highWaterMark: 0 });
  }

  if (typeof globalThis.ReadableStream !== 'function') {
    class HomeReadableStream {
      constructor(underlyingSource) {
        this._chunks = [];
        this._waiters = [];
        this._closed = false;
        this._error = null;
        this.locked = false;
        const self = this;
        const controller = {
          enqueue(chunk) {
            if (self._closed || self._error) return;
            const bytes = toUint8(chunk);
            if (self._waiters.length > 0) {
              self._waiters.shift().resolve({ done: false, value: bytes });
            } else {
              self._chunks.push(bytes);
            }
          },
          close() {
            if (self._closed) return;
            self._closed = true;
            while (self._waiters.length > 0) self._waiters.shift().resolve({ done: true, value: undefined });
          },
          error(err) {
            self._error = err;
            self._closed = true;
            while (self._waiters.length > 0) self._waiters.shift().reject(err);
          },
        };
        this._source = underlyingSource || {};
        if (typeof this._source.start === 'function') {
          try {
            const p = this._source.start(controller);
            if (p && typeof p.catch === 'function') p.catch(e => controller.error(e));
          } catch (e) { controller.error(e); }
        }
        this._controller = controller;
      }
      getReader() {
        this.locked = true;
        const self = this;
        return {
          read() {
            if (self._chunks.length > 0) return Promise.resolve({ done: false, value: self._chunks.shift() });
            if (self._error) return Promise.reject(self._error);
            if (self._closed) return Promise.resolve({ done: true, value: undefined });
            if (typeof self._source.pull === 'function') {
              try {
                const p = self._source.pull(self._controller);
                if (p && typeof p.catch === 'function') p.catch(e => self._controller.error(e));
              } catch (e) { self._controller.error(e); }
              if (self._chunks.length > 0) return Promise.resolve({ done: false, value: self._chunks.shift() });
              if (self._error) return Promise.reject(self._error);
              if (self._closed) return Promise.resolve({ done: true, value: undefined });
            }
            return new Promise((resolve, reject) => self._waiters.push({ resolve, reject }));
          },
          async cancel(reason) {
            self._closed = true;
            if (typeof self._source.cancel === 'function') await self._source.cancel(reason);
          },
          releaseLock() { self.locked = false; },
        };
      }
      [Symbol.asyncIterator]() {
        const reader = this.getReader();
        return { next: () => reader.read() };
      }
      pipeThrough(transform) {
        if (!transform || !transform.writable || !transform.readable) {
          throw new TypeError('pipeThrough requires a TransformStream-like object');
        }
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
      }
    }
    globalThis.ReadableStream = HomeReadableStream;
  }
  if (typeof globalThis.ReadableStream === 'function' && typeof globalThis.ReadableStream.prototype.pipeThrough !== 'function') {
    globalThis.ReadableStream.prototype.pipeThrough = function pipeThrough(transform) {
      return pipeThroughStream(this, transform);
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

  if (typeof globalThis.File !== 'function' && typeof globalThis.Blob === 'function') {
    class HomeFile extends globalThis.Blob {
      constructor(parts, name, opts) {
        super(parts, opts);
        this.name = String(name ?? '');
        this.lastModified = opts && opts.lastModified !== undefined ? Number(opts.lastModified) : Date.now();
      }
    }
    globalThis.File = HomeFile;
  }

  function isFormDataObj(v) {
    return Boolean(v && typeof v === 'object' && (
      (typeof globalThis.FormData === 'function' && v instanceof globalThis.FormData) ||
      (typeof v.entries === 'function' && typeof v.append === 'function' && typeof v.get === 'function' && !(v instanceof HeadersCtor) && !(typeof URLSearchParams === 'function' && v instanceof URLSearchParams))
    ));
  }

  async function serializeFormDataAsync(fd) {
    const boundary = '----HomeFormBoundary' + Math.random().toString(36).slice(2) + Date.now().toString(36);
    const chunks = [];
    for (const [k, v] of fd.entries()) {
      const safeName = String(k).replace(/"/g, '%22');
      if (v && typeof v === 'object' && (v._bytes instanceof Uint8Array || typeof v.arrayBuffer === 'function')) {
        const fname = String(v.name || 'blob').replace(/"/g, '%22');
        const ctype = v.type || 'application/octet-stream';
        const data = v._bytes instanceof Uint8Array ? v._bytes : new Uint8Array(await v.arrayBuffer());
        chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${safeName}"; filename="${fname}"\r\nContent-Type: ${ctype}\r\n\r\n`));
        chunks.push(data);
        chunks.push(encodeUtf8('\r\n'));
      } else {
        chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${safeName}"\r\n\r\n${String(v)}\r\n`));
      }
    }
    chunks.push(encodeUtf8(`--${boundary}--\r\n`));
    return { bytes: concatUint8(chunks), contentType: `multipart/form-data; boundary=${boundary}` };
  }

  function serializeFormData(fd) {
    const boundary = '----HomeFormBoundary' + Math.random().toString(36).slice(2) + Date.now().toString(36);
    const chunks = [];
    for (const [k, v] of fd.entries()) {
      const safeName = String(k).replace(/"/g, '%22');
      const data = v && typeof v === 'object' ? (v._bytes instanceof Uint8Array ? v._bytes : blobBytesNative && blobBytesNative(v)) : null;
      if (data) {
        const fname = String(v.name || 'blob').replace(/"/g, '%22');
        const ctype = v.type || 'application/octet-stream';
        chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${safeName}"; filename="${fname}"\r\nContent-Type: ${ctype}\r\n\r\n`));
        chunks.push(data);
        chunks.push(encodeUtf8('\r\n'));
      } else {
        chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${safeName}"\r\n\r\n${String(v)}\r\n`));
      }
    }
    chunks.push(encodeUtf8(`--${boundary}--\r\n`));
    return { bytes: concatUint8(chunks), contentType: `multipart/form-data; boundary=${boundary}` };
  }

  function parseFormDataBytes(bytes, contentType) {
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
    const buf = BufferCtor.from(bytes);
    let pos = buf.indexOf(delim);
    while (pos !== -1) {
      let partStart = pos + delim.length;
      if (buf[partStart] === 45 && buf[partStart + 1] === 45) break; // '--' end
      if (buf[partStart] === 13 && buf[partStart + 1] === 10) partStart += 2;
      else if (buf[partStart] === 10) partStart += 1;
      const nextPos = buf.indexOf(delim, partStart);
      if (nextPos === -1) break;
      let partEnd = nextPos;
      if (partEnd >= 2 && buf[partEnd - 2] === 13 && buf[partEnd - 1] === 10) partEnd -= 2;
      else if (partEnd >= 1 && buf[partEnd - 1] === 10) partEnd -= 1;
      const part = buf.subarray(partStart, partEnd);
      let hdrEnd = part.indexOf(BufferCtor.from('\r\n\r\n'));
      let sepLen = 4;
      if (hdrEnd === -1) { hdrEnd = part.indexOf(BufferCtor.from('\n\n')); sepLen = 2; }
      if (hdrEnd !== -1) {
        const hdrText = part.subarray(0, hdrEnd).toString('utf8');
        const bodySlice = part.subarray(hdrEnd + sepLen);
        const nameMatch = /name="([^"]*)"/i.exec(hdrText);
        if (nameMatch) {
          const fieldName = nameMatch[1];
          const fileMatch = /filename="([^"]*)"/i.exec(hdrText);
          if (fileMatch) {
            const typeMatch = /content-type:\s*([^\r\n]+)/i.exec(hdrText);
            const f = new globalThis.File([bodySlice], fileMatch[1], { type: typeMatch ? typeMatch[1].trim() : 'application/octet-stream' });
            fd.append(fieldName, f);
          } else {
            fd.append(fieldName, bodySlice.toString('utf8'));
          }
        }
      }
      pos = nextPos;
    }
    return fd;
  }

  if (typeof globalThis.Blob !== 'function') {
    class HomeBlob {
      constructor(parts, opts) {
        const list = [];
        if (parts) {
          for (let i = 0; i < parts.length; i++) {
            const p = parts[i];
            list.push(p && p._bytes instanceof Uint8Array ? p._bytes : toUint8(p));
          }
        }
        this._bytes = concatUint8(list);
        this.type = opts && opts.type ? String(opts.type).toLowerCase() : '';
      }
      get size() { return this._bytes.byteLength; }
      async text() { return decodeUtf8(this._bytes); }
      async bytes() { return this._bytes.slice(); }
      async arrayBuffer() { return this._bytes.buffer.slice(this._bytes.byteOffset, this._bytes.byteOffset + this._bytes.byteLength); }
      stream() { return makeByteStream(this._bytes); }
      slice(start, end, type) {
        const b = new HomeBlob([], { type: type || '' });
        b._bytes = this._bytes.slice(start, end);
        return b;
      }
    }
    globalThis.Blob = HomeBlob;
  } else if (globalThis.Blob.prototype && typeof globalThis.Blob.prototype.stream !== 'function') {
    globalThis.Blob.prototype.stream = function stream() {
      const self = this;
      if (self._bytes instanceof Uint8Array) return makeByteStream(self._bytes);
      return new globalThis.ReadableStream({
        async start(controller) {
          try {
            const ab = await self.arrayBuffer();
            const bytes = new Uint8Array(ab);
            if (bytes.byteLength > 0) controller.enqueue(bytes);
            controller.close();
          } catch (err) {
            controller.error(err);
          }
        },
      });
    };
  }

  function bodyUsedError(message) {
    const error = new TypeError(message);
    error.code = 'ERR_BODY_ALREADY_USED';
    return error;
  }
  const isStreamUsed = stream => Boolean(stream) && (stream.locked === true || Boolean(blobs && blobs.isDisturbed(stream)));
  async function drainStreamToBytes(stream) {
    const chunks = [];
    if (typeof stream.getReader === 'function') {
      const reader = stream.getReader();
      while (true) {
        const step = await reader.read();
        if (step.done) break;
        if (step.value !== undefined && step.value !== null) chunks.push(toUint8(step.value));
      }
      return concatUint8(chunks);
    }
    if (typeof stream[Symbol.asyncIterator] === 'function') {
      for await (const chunk of stream) chunks.push(toUint8(chunk));
      return concatUint8(chunks);
    }
    return new Uint8Array(0);
  }

  // The content type a body gives its message. Bun stores it as a header only
  // for bodies that carry one; for strings and bytes the header stays absent
  // and the type is applied when the message is sent or read as a Blob.
  function bodyContentType(body) {
    if (typeof URLSearchParams === 'function' && body instanceof URLSearchParams) return 'application/x-www-form-urlencoded;charset=UTF-8';
    if (typeof globalThis.Blob === 'function' && body instanceof globalThis.Blob) return body.type || '';
    return '';
  }
  function setBodyContentType(headers, body) {
    const type = bodyContentType(body);
    if (type && !headers.has('content-type')) headers.set('content-type', type);
  }

  class HomeRequest {
    constructor(input, init) {
      if (input instanceof HomeRequest) {
        this.url = input.url;
        this.method = (init && init.method ? String(init.method) : input.method).toUpperCase();
        this.headers = new HeadersCtor((init && init.headers) || input.headers);
        if (init && init.body !== undefined) {
          if (isFormDataObj(init.body)) {
            const ser = serializeFormData(init.body);
            this._bodyBytes = ser.bytes;
            this._bodyStream = null;
            if (!this.headers.has('content-type')) this.headers.set('content-type', ser.contentType);
          } else if (init.body && typeof init.body === 'object' && (typeof init.body.getReader === 'function' || typeof init.body[Symbol.asyncIterator] === 'function')) {
            this._bodyStream = init.body;
            this._bodyBytes = null;
          } else {
            this._bodyStream = null;
            this._bodyBytes = init.body === null ? null : toUint8(init.body);
            setBodyContentType(this.headers, init.body);
            this._impliedType = typeof init.body === 'string' ? 'text/plain;charset=utf-8' : '';
          }
        } else {
          this._bodyBytes = input._bodyBytes;
          this._bodyStream = input._bodyStream || null;
          this._impliedType = input._impliedType || '';
        }
        this.signal = (init && init.signal) || input.signal || (typeof globalThis.AbortController === 'function' ? new globalThis.AbortController().signal : null);
      } else {
        this.url = typeof input === 'string' ? input : (input && input.href ? String(input.href) : String(input));
        this.method = (init && init.method ? String(init.method) : 'GET').toUpperCase();
        this.headers = new HeadersCtor(init && init.headers);
        this._bodyStream = null;
        if (init && init.body !== undefined && init.body !== null) {
          if (isFormDataObj(init.body)) {
            const ser = serializeFormData(init.body);
            this._bodyBytes = ser.bytes;
            if (!this.headers.has('content-type')) this.headers.set('content-type', ser.contentType);
          } else if (typeof init.body === 'object' && (typeof init.body.getReader === 'function' || typeof init.body[Symbol.asyncIterator] === 'function')) {
            this._bodyStream = init.body;
            this._bodyBytes = null;
          } else {
            this._bodyBytes = toUint8(init.body);
            setBodyContentType(this.headers, init.body);
            this._impliedType = typeof init.body === 'string' ? 'text/plain;charset=utf-8' : '';
          }
        } else {
          this._bodyBytes = null;
        }
        this.signal = (init && init.signal) || (typeof globalThis.AbortController === 'function' ? new globalThis.AbortController().signal : null);
      }
      this._bodyUsed = false;
    }
    get bodyUsed() { return this._bodyUsed || isStreamUsed(this._bodyStream); }
    get body() {
      if (this._bodyStream) return this._bodyStream;
      if (!this._bodyBytes) return null;
      this._bodyStream = makeByteStream(this._bodyBytes);
      if (this._bodyUsed) this._bodyStream.getReader();
      return this._bodyStream;
    }
    async _consumeBytes() {
      if (this.bodyUsed) throw bodyUsedError('Body already used');
      if (this._bodyStream) {
        this._bodyUsed = true;
        return drainStreamToBytes(this._bodyStream);
      }
      if (!this._bodyBytes) return new Uint8Array(0);
      this._bodyUsed = true;
      return this._bodyBytes.slice();
    }
    async arrayBuffer() {
      const b = await this._consumeBytes();
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }
    async bytes() { return this._consumeBytes(); }
    async text() { return decodeUtf8(await this._consumeBytes()); }
    async json() { return JSON.parse(await this.text()); }
    async blob() { return new globalThis.Blob([await this.bytes()], { type: this.headers.get('content-type') || this._impliedType || '' }); }
    async formData() { return parseFormDataBytes(await this.bytes(), this.headers.get('content-type') || ''); }
    clone() {
      if (this.bodyUsed) throw bodyUsedError('Body is disturbed or locked');
      if (this._bodyStream) {
        const [b1, b2] = teeStream(this._bodyStream);
        this._bodyStream = b1;
        return new HomeRequest(this.url, {
          method: this.method,
          headers: this.headers,
          body: b2,
          signal: this.signal,
        });
      }
      return new HomeRequest(this.url, {
        method: this.method,
        headers: this.headers,
        body: this._bodyBytes ? this._bodyBytes.slice() : null,
        signal: this.signal,
      });
    }
  }
  globalThis.Request = HomeRequest;

  class HomeResponse {
    constructor(body, init) {
      const opts = init || {};
      this.status = opts.status !== undefined ? Number(opts.status) : 200;
      this.statusText = opts.statusText !== undefined ? String(opts.statusText) : '';
      this.headers = new HeadersCtor(opts.headers);
      this.url = opts.url || '';
      this.redirected = Boolean(opts.redirected);
      this.type = 'default';
      this._bodyUsed = false;
      this.__homeFilePath = null;
      this._bodyFileTemp = null;
      this._bodyStream = null;
      this._bodyBytes = null;
      this._impliedType = '';

      if (body === null || body === undefined) {
        this._bodyBytes = null;
      } else if (blobs && blobs.fileRef(body)) {
        const file = blobs.fileRef(body);
        if (file.path !== undefined && file.start === undefined) this.__homeFilePath = file.path;
        else this._bodyStream = body.stream();
        setBodyContentType(this.headers, body);
      } else if (typeof body === 'object' && (typeof body.getReader === 'function' || typeof body[Symbol.asyncIterator] === 'function')) {
        this._bodyStream = body;
      } else if (typeof body === 'string') {
        this._bodyBytes = encodeUtf8(body);
        this._impliedType = 'text/plain;charset=utf-8';
      } else if (body instanceof Uint8Array) {
        this._bodyBytes = body;
      } else if (ArrayBuffer.isView(body)) {
        this._bodyBytes = new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
      } else if (isArrayBuffer(body)) {
        this._bodyBytes = new Uint8Array(body);
      } else if (isFormDataObj(body)) {
        const ser = serializeFormData(body);
        this._bodyBytes = ser.bytes;
        if (!this.headers.has('content-type')) this.headers.set('content-type', ser.contentType);
      } else if (typeof globalThis.Blob === 'function' && body instanceof globalThis.Blob) {
        this._bodyBytes = toUint8(body);
        setBodyContentType(this.headers, body);
      } else if (typeof URLSearchParams === 'function' && body instanceof URLSearchParams) {
        this._bodyBytes = encodeUtf8(body.toString());
        setBodyContentType(this.headers, body);
      } else {
        this._bodyBytes = encodeUtf8(String(body));
      }
    }
    get ok() { return this.status >= 200 && this.status < 300; }
    get bodyUsed() { return this._bodyUsed || isStreamUsed(this._bodyStream); }
    get body() {
      if (this._bodyStream) return this._bodyStream;
      if (this._bodyFileTemp) {
        this._bodyStream = makeFileBackingStream(this._bodyFileTemp, true);
        return this._bodyStream;
      }
      if (this.__homeFilePath) {
        this._bodyStream = makeFileBackingStream(this.__homeFilePath, false);
        return this._bodyStream;
      }
      if (this._bodyBytes === null || this._bodyBytes === undefined) return null;
      this._bodyStream = makeByteStream(this._bodyBytes);
      // Whoever asks after the body was consumed gets a stream that is taken.
      if (this._bodyUsed) this._bodyStream.getReader();
      return this._bodyStream;
    }
    async _consumeBytes() {
      if (this.bodyUsed) throw bodyUsedError('Body already used');
      if (this._bodyStream) {
        this._bodyUsed = true;
        return drainStreamToBytes(this._bodyStream);
      }
      if (this._bodyFileTemp) {
        this._bodyUsed = true;
        const fp = this._bodyFileTemp;
        this._bodyFileTemp = null;
        try {
          return readFileZeroCopy(fp);
        } finally {
          try { fs.unlinkSync(fp); } catch {}
        }
      }
      // Without a body there is nothing to use up.
      if (!this.__homeFilePath && !this._bodyBytes) return new Uint8Array(0);
      this._bodyUsed = true;
      return this.__homeFilePath ? readFileZeroCopy(this.__homeFilePath) : this._bodyBytes;
    }
    async bytes() { return this._consumeBytes(); }
    async arrayBuffer() {
      const b = await this._consumeBytes();
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }
    async text() { return decodeUtf8(await this._consumeBytes()); }
    async json() { return JSON.parse(await this.text()); }
    async blob() {
      const b = await this._consumeBytes();
      return new globalThis.Blob([b], { type: this.headers.get('content-type') || this._impliedType || '' });
    }
    async formData() { return parseFormDataBytes(await this._consumeBytes(), this.headers.get('content-type') || ''); }
    clone() {
      if (this.bodyUsed) throw bodyUsedError('Body is disturbed or locked');
      let clonedBody = this._bodyBytes ? this._bodyBytes.slice() : null;
      if (this._bodyStream) {
        const [b1, b2] = teeStream(this._bodyStream);
        this._bodyStream = b1;
        clonedBody = b2;
      }
      const r = new HomeResponse(clonedBody, {
        status: this.status,
        statusText: this.statusText,
        headers: this.headers,
        url: this.url,
        redirected: this.redirected,
      });
      r.__homeFilePath = this.__homeFilePath;
      r._impliedType = this._impliedType;
      return r;
    }
    static json(data, init) {
      const opts = Object.assign({}, init);
      const h = new HeadersCtor(opts.headers);
      if (!h.has('content-type')) h.set('content-type', 'application/json;charset=utf-8');
      opts.headers = h;
      return new HomeResponse(JSON.stringify(data), opts);
    }
    static redirect(url, status) {
      return new HomeResponse(null, { status: status || 302, headers: { location: String(url) } });
    }
    static error() {
      const r = new HomeResponse(null, { status: 0 });
      r.type = 'error';
      return r;
    }
  }
  // Always install HomeResponse so Bun.file() and ReadableStream bodies work seamlessly
  globalThis.Response = HomeResponse;

  // -------------------------------------------------------------------------
  // Zero-copy File Reading / Writing helpers
  // -------------------------------------------------------------------------

  function readFileZeroCopy(filePath) {
    const st = fs.statSync(filePath);
    const size = Number(st.size) || 0;
    const buf = BufferCtor.allocUnsafe(size);
    if (size === 0) return buf;
    let off = 0;
    while (off < size) {
      const n = fsReadInto(filePath, off, buf, off, size - off);
      if (typeof n === 'string') throw makeErrnoError(n, 'open', filePath);
      if (n < 0) throw makeErrnoError('EIO', 'read', filePath);
      if (n === 0) break;
      off += n;
    }
    return off === size ? buf : buf.subarray(0, off);
  }

  function writeFileZeroCopy(filePath, data, append) {
    const bytes = toUint8(data);
    const n = fsWriteFrom(filePath, bytes, 0, bytes.byteLength, Boolean(append));
    if (typeof n === 'string') throw makeErrnoError(n, 'open', filePath);
    if (n < 0) throw makeErrnoError('EIO', 'write', filePath);
    return n;
  }

  // -------------------------------------------------------------------------
  // Active Async Handles Registry (fetches, child pipes, child processes)
  // -------------------------------------------------------------------------

  const activeFetches = [];
  const activePipes = [];
  const activeWritablePipes = [];
  const activeHttpStreams = [];
  const scratchPipeBuf = new Uint8Array(64 * 1024);

  function createPipeStream(fd) {
    const ee = new EventEmitter();
    ee._fd = fd;
    ee._encoding = null;
    ee._decoder = null;
    ee._ended = false;
    ee._paused = false;
    ee._queue = [];
    ee._waiters = [];
    ee.readable = true;
    ee.locked = false;

    ee.setEncoding = function (enc) {
      const name = String(enc || 'utf8').toLowerCase();
      ee._encoding = name === 'utf-8' ? 'utf8' : name;
      ee._decoder = (typeof TextDecoder === 'function' && ee._encoding === 'utf8') ? new TextDecoder('utf-8') : null;
      return ee;
    };
    ee.resume = function () { ee._paused = false; return ee; };
    ee.pause = function () { ee._paused = true; return ee; };
    ee.destroy = function () {
      if (ee._fd >= 0) {
        fdClose(ee._fd);
        ee._fd = -1;
      }
      ee._queue.length = 0;
      const idx = activePipes.indexOf(ee);
      if (idx >= 0) activePipes.splice(idx, 1);
      if (!ee._ended) {
        ee._ended = true;
        ee.readable = false;
        while (ee._waiters.length > 0) ee._waiters.shift().resolve({ done: true, value: undefined });
        ee.emit('end');
        ee.emit('close');
      }
      return ee;
    };
    ee.cancel = function () {
      ee.destroy();
      return Promise.resolve();
    };
    ee.pipe = function (dest) {
      ee.on('data', chunk => { if (dest && typeof dest.write === 'function') dest.write(chunk); });
      ee.on('end', () => { if (dest && typeof dest.end === 'function') dest.end(); });
      return dest;
    };
    ee.getReader = function () {
      ee.locked = true;
      return {
        read() {
          if (ee._queue.length > 0) return Promise.resolve({ done: false, value: ee._queue.shift() });
          if (ee._ended) return Promise.resolve({ done: true, value: undefined });
          return new Promise(resolve => ee._waiters.push({ resolve }));
        },
        async cancel() { ee.destroy(); },
        releaseLock() { ee.locked = false; },
      };
    };
    ee[Symbol.asyncIterator] = function () {
      const reader = ee.getReader();
      return { next: () => reader.read() };
    };
    ee._pushBytes = function (bytes) {
      const bufCopy = BufferCtor.from(bytes);
      if (ee._waiters.length > 0) {
        ee._waiters.shift().resolve({ done: false, value: bytes });
      } else if (ee.listenerCount('data') === 0) {
        ee._queue.push(bytes);
      }
      if (ee.listenerCount('data') > 0) {
        let emitted;
        if (ee._encoding) {
          if (ee._encoding === 'utf8') {
            emitted = ee._decoder ? ee._decoder.decode(bytes, { stream: true }) : bufCopy.toString('utf8');
          } else {
            emitted = bufCopy.toString(ee._encoding);
          }
        } else {
          emitted = bufCopy;
        }
        ee.emit('data', emitted);
      }
    };
    ee._finish = function () {
      if (ee._fd >= 0) {
        fdClose(ee._fd);
        ee._fd = -1;
      }
      if (ee._ended) return;
      ee._ended = true;
      ee.readable = false;
      if (ee._decoder && ee.listenerCount('data') > 0) {
        const tail = ee._decoder.decode();
        if (tail) ee.emit('data', tail);
      }
      while (ee._waiters.length > 0) ee._waiters.shift().resolve({ done: true, value: undefined });
      ee.emit('end');
      ee.emit('close');
    };

    if (fd >= 0) activePipes.push(ee);
    else { ee._ended = true; ee.readable = false; }
    return ee;
  }

  /** Hands what arrives at `fd` to `onBytes`, while not paused, then calls `onEnd`. */
  function openReader(fd, onBytes, onEnd) {
    const source = {
      _fd: fd,
      _ended: false,
      _paused: false,
      _referenced: true,
      _pushBytes: onBytes,
      _finish() {
        source.destroy();
        onEnd();
      },
      _drain() { while (!source._ended && readPipe(source) === 16); },
      get _idle() { return source._paused || !source._referenced; },
      pause() {
        if (source._fd >= 0 && !source._paused) fdWatch(source._fd, false, false);
        source._paused = true;
      },
      resume() {
        if (source._fd >= 0 && source._paused) fdWatch(source._fd, true, false);
        source._paused = false;
      },
      destroy() {
        if (source._fd >= 0) fdClose(source._fd);
        source._fd = -1;
        source._ended = true;
      },
    };
    activePipes.push(source);
    return source;
  }
  /** Reads up to 16 blocks. Returns how many there were. */
  function readPipe(pipe) {
    for (let rounds = 0; rounds < 16; rounds++) {
      if (pipe._paused || pipe._ended || pipe._fd < 0) return rounds;
      const n = fdReadInto(pipe._fd, scratchPipeBuf, 0, scratchPipeBuf.byteLength);
      if (n === -1) return rounds;
      if (n <= 0) {
        pipe._finish();
        return rounds + 1;
      }
      pipe._pushBytes(scratchPipeBuf.slice(0, n));
    }
    return 16;
  }

  function createWritablePipe(fd) {
    let closed = fd < 0;
    let ending = false;
    const queue = [];
    const flushWaiters = [];

    function failAll(err) {
      while (queue.length > 0) {
        const item = queue.shift();
        if (item.cb) item.cb(err);
      }
      while (flushWaiters.length > 0) {
        flushWaiters.shift().reject(err);
      }
    }

    const endCallbacks = [];
    function finishClose() {
      if (!closed && fd >= 0) {
        fdClose(fd);
        closed = true;
        pipe.emit('finish');
      }
      for (const callback of endCallbacks.splice(0)) callback();
      const idx = activeWritablePipes.indexOf(pipe);
      if (idx >= 0) activeWritablePipes.splice(idx, 1);
    }

    function drain() {
      if (closed || fd < 0) return false;
      let progressed = false;
      while (queue.length > 0) {
        const head = queue[0];
        const rem = head.bytes.byteLength - head.offset;
        if (rem <= 0) {
          queue.shift();
          if (head.cb) head.cb(null);
          progressed = true;
          continue;
        }
        const n = fdWriteFrom(fd, head.bytes, head.offset, rem);
        if (n > 0) {
          head.offset += n;
          progressed = true;
          if (head.offset >= head.bytes.byteLength) {
            queue.shift();
            if (head.cb) head.cb(null);
          }
        } else if (n === -1) {
          if (activeWritablePipes.indexOf(pipe) < 0) {
            activeWritablePipes.push(pipe);
            fdWatch(fd, false, true);
          }
          return progressed;
        } else {
          finishClose();
          const err = makeErrnoError('EPIPE', 'write');
          failAll(err);
          return true;
        }
      }
      while (flushWaiters.length > 0) {
        flushWaiters.shift().resolve(0);
      }
      if (ending) {
        finishClose();
      } else {
        const idx = activeWritablePipes.indexOf(pipe);
        if (idx >= 0) {
          activeWritablePipes.splice(idx, 1);
          fdWatch(fd, false, false);
        }
      }
      return progressed;
    }

    const pipe = new EventEmitter();
    pipe.writable = true;
    pipe.destroyed = false;
    pipe._drain = drain;
    Object.defineProperty(pipe, 'closed', { get: () => closed || ending });
    pipe._hasPending = function() { return !closed && (queue.length > 0 || ending); };
    pipe.write = function(chunk, enc, cb) {
      if (typeof enc === 'function') { cb = enc; enc = undefined; }
      if (closed || fd < 0) {
        const err = makeErrnoError('EPIPE', 'write');
        if (cb) { cb(err); return false; }
        if (pipe.listenerCount('error') > 0) { pipe.emit('error', err); return false; }
        throw err;
      }
      const bytes = typeof chunk === 'string' ? BufferCtor.from(chunk, enc || 'utf8') : toUint8(chunk);
      if (bytes.byteLength === 0) {
        if (cb) cb(null);
        return true;
      }
      const copy = new Uint8Array(bytes.byteLength);
      copy.set(bytes);
      queue.push({ bytes: copy, offset: 0, cb: typeof cb === 'function' ? cb : null });
      if (activeWritablePipes.indexOf(pipe) < 0) drain();
      return queue.length === 0;
    };
    pipe.flush = function() {
      if (closed || fd < 0) return 0;
      drain();
      if (queue.length === 0) return 0;
      return new Promise((resolve, reject) => flushWaiters.push({ resolve, reject }));
    };
    pipe.end = function(chunk, enc, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
      else if (typeof enc === 'function') { cb = enc; enc = undefined; }
      if (chunk !== undefined) {
        try { this.write(chunk, enc); } catch {}
      }
      ending = true;
      if (cb) endCallbacks.push(cb);
      pipe.writable = false;
      if (closed) finishClose();
      else drain();
    };
    pipe.destroy = function(err) {
      ending = true;
      pipe.writable = false;
      pipe.destroyed = true;
      finishClose();
      failAll(err || makeErrnoError('EPIPE', 'write'));
      if (err && pipe.listenerCount('error') > 0) pipe.emit('error', err);
      pipe.emit('close');
    };
    return pipe;
  }

  const SIGNAL_NUMBERS = Object.fromEntries(Object.entries(Object.assign({
    SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGFPE: 8, SIGKILL: 9,
    SIGSEGV: 11, SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15, SIGTTIN: 21, SIGTTOU: 22, SIGXCPU: 24,
    SIGXFSZ: 25, SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28,
  }, process.platform === 'darwin'
    ? { SIGBUS: 10, SIGSYS: 12, SIGURG: 16, SIGSTOP: 17, SIGTSTP: 18, SIGCONT: 19, SIGCHLD: 20, SIGIO: 23, SIGINFO: 29, SIGUSR1: 30, SIGUSR2: 31 }
    : { SIGBUS: 7, SIGUSR1: 10, SIGUSR2: 12, SIGSTKFLT: 16, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19, SIGTSTP: 20, SIGURG: 23, SIGIO: 29, SIGPWR: 30, SIGSYS: 31 })).sort((a, b) => a[1] - b[1]));
  const SIGNAL_NAMES = {};
  for (const k of Object.keys(SIGNAL_NUMBERS)) SIGNAL_NAMES[SIGNAL_NUMBERS[k]] = k;

  function toSignalNumber(sig) {
    if (sig === undefined || sig === null) return 15;
    if (typeof sig === 'number') return sig;
    const s = String(sig).toUpperCase();
    if (SIGNAL_NUMBERS[s] !== undefined) return SIGNAL_NUMBERS[s];
    if (SIGNAL_NUMBERS['SIG' + s] !== undefined) return SIGNAL_NUMBERS['SIG' + s];
    const n = Number(s);
    return Number.isFinite(n) ? n : 15;
  }

  // -------------------------------------------------------------------------
  // Native Non-blocking fetch()
  // -------------------------------------------------------------------------

  globalThis.fetch = function fetch(input, init) {
    return new Promise((resolve, reject) => {
      let url;
      let method = 'GET';
      let reqHeaders = new HeadersCtor();
      let reqBody = null;
      let pendingBody = null;
      let signal = null;
      let redirect = 'follow';
      let decompress = true;
      let proxyUrl = null;
      let maxDecompressedBytes = 0;

      if (input && typeof input === 'object' && typeof input.url === 'string') {
        url = input.url;
        if (input.method) method = String(input.method).toUpperCase();
        if (input.headers) reqHeaders = new HeadersCtor(input.headers);
        if (input.bodyUsed) throw bodyUsedError('Body already used');
        if (input._bodyStream) pendingBody = () => drainStreamToBytes(input._bodyStream);
        else if (input._bodyBytes) reqBody = input._bodyBytes;
        if (input.signal) signal = input.signal;
        if (input.redirect) redirect = String(input.redirect).toLowerCase();
      } else if (typeof URL !== 'undefined' && input instanceof URL) {
        url = input.href;
      } else {
        url = String(input);
      }

      if (init && typeof init === 'object') {
        if (init.method) method = String(init.method).toUpperCase();
        if (init.headers) reqHeaders = new HeadersCtor(init.headers);
        if (init.body !== undefined && init.body !== null) {
          if (isFormDataObj(init.body)) {
            pendingBody = () => serializeFormDataAsync(init.body).then((form) => {
              if (!reqHeaders.has('content-type')) reqHeaders.set('content-type', form.contentType);
              return form.bytes;
            });
          } else if (typeof init.body === 'object' && (typeof init.body.getReader === 'function' || typeof init.body[Symbol.asyncIterator] === 'function')) {
            pendingBody = () => drainStreamToBytes(init.body);
          } else {
            pendingBody = null;
            reqBody = toUint8(init.body);
            setBodyContentType(reqHeaders, init.body);
          }
        }
        if (init.signal) signal = init.signal;
        if (init.redirect) redirect = String(init.redirect).toLowerCase();
        if (init.decompress === false) decompress = false;
        if (init.proxy) proxyUrl = typeof init.proxy === 'string' ? init.proxy : (init.proxy.url || null);
        if (typeof init.maxDecompressedBytes === 'number' && init.maxDecompressedBytes > 0) {
          maxDecompressedBytes = Math.trunc(init.maxDecompressedBytes);
        }
      }

      const startProxyFetch = () => {
        const netMod = builtins['node:net'] || builtins.net;
        if (!netMod || typeof netMod.connect !== 'function') {
          reject(new TypeError('fetch proxy requires node:net'));
          return;
        }
        const pu = new URL(proxyUrl);
        const tu = new URL(url);
        const pPort = Number(pu.port || (pu.protocol === 'https:' ? 443 : 80));
        const pHost = pu.hostname;
        const tPort = Number(tu.port || (tu.protocol === 'https:' ? 443 : 80));
        const isConnect = tu.protocol === 'https:' || (init && init.proxyConnect === true);
        const tlsGiven = init && typeof init.tls === 'object' && init.tls !== null ? init.tls : {};
        const secure = (host, more) => builtins.tls.connect({ servername: netMod.isIP(host) ? '' : host, ALPNProtocols: ['http/1.1'], ...tlsGiven, host, ...more });
        let sock = pu.protocol === 'https:' ? secure(pHost, { port: pPort }) : netMod.connect({ host: pHost, port: pPort });
        let settled = false;
        const doneErr = (e) => {
          if (settled) return;
          settled = true;
          try { sock.destroy(); } catch {}
          reject(e);
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', () => doneErr(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' })), { once: true });
        }
        let phase = isConnect ? 'connect' : 'http';
        let rawBuf = BufferCtor.alloc(0);
        const writeHttpReq = (targetLine) => {
          const pairs = headersToPairs(reqHeaders);
          const hasHost = pairs.some(([k]) => k.toLowerCase() === 'host');
          const hasConn = pairs.some(([k]) => k.toLowerCase() === 'connection');
          const bodyBuf = reqBody ? BufferCtor.from(reqBody) : BufferCtor.alloc(0);
          let head = `${method} ${targetLine} HTTP/1.1\r\n`;
          if (!hasHost) head += `Host: ${tu.host}\r\n`;
          if (!hasConn) head += `Connection: close\r\n`;
          if (bodyBuf.length > 0 && !pairs.some(([k]) => k.toLowerCase() === 'content-length')) {
            head += `Content-Length: ${bodyBuf.length}\r\n`;
          }
          for (const [k, v] of pairs) head += `${k}: ${v}\r\n`;
          head += '\r\n';
          sock.write(BufferCtor.from(head, 'utf8'));
          if (bodyBuf.length > 0) sock.write(bodyBuf);
        };
        sock.on('connect', () => {
          if (isConnect) {
            const auth = pu.username ? `Proxy-Authorization: Basic ${BufferCtor.from(`${decodeURIComponent(pu.username)}:${decodeURIComponent(pu.password)}`).toString('base64')}\r\n` : '';
            sock.write(`CONNECT ${tu.hostname}:${tPort} HTTP/1.1\r\nHost: ${tu.hostname}:${tPort}\r\n${auth}\r\n`);
          } else {
            writeHttpReq(tu.href);
          }
        });
        const onData = (chunk) => {
          if (settled) return;
          rawBuf = BufferCtor.concat([rawBuf, BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk)]);
          if (phase === 'connect') {
            const idx = rawBuf.indexOf('\r\n\r\n');
            if (idx < 0) return;
            const headStr = rawBuf.subarray(0, idx).toString('latin1');
            const firstLine = headStr.split('\r\n')[0] || '';
            const status = Number((firstLine.split(' ')[1]) || 0);
            if (status < 200 || status >= 300) {
              doneErr(new TypeError(`Proxy CONNECT failed with HTTP ${status}`));
              return;
            }
            // Tunnel established — preserve any trailing bytes after CONNECT response!
            rawBuf = rawBuf.subarray(idx + 4);
            phase = 'http';
            if (tu.protocol === 'https:') {
              // The proxy only passes on what it cannot read.
              if (rawBuf.length > 0) {
                doneErr(new TypeError('Unexpected data from the proxy'));
                return;
              }
              const tunnel = sock;
              tunnel.removeListener('data', onData);
              tunnel.removeListener('end', onEnd);
              sock = secure(tu.hostname, { socket: tunnel });
              sock.on('data', onData);
              sock.on('end', onEnd);
              sock.on('error', doneErr);
            }
            writeHttpReq((tu.pathname || '/') + (tu.search || ''));
          }
        };
        sock.on('data', onData);
        const onEnd = () => {
          if (settled) return;
          settled = true;
          const idx = rawBuf.indexOf('\r\n\r\n');
          if (idx < 0) { reject(new TypeError('Malformed proxied HTTP response')); return; }
          const headStr = rawBuf.subarray(0, idx).toString('latin1');
          const lines = headStr.split('\r\n');
          const status = Number(((lines[0] || '').split(' ')[1]) || 200);
          const hdrs = [];
          for (let i = 1; i < lines.length; i++) {
            const c = lines[i].indexOf(':');
            if (c > 0) hdrs.push([lines[i].slice(0, c).trim(), lines[i].slice(c + 1).trim()]);
          }
          const body = rawBuf.subarray(idx + 4);
          resolve(new HomeResponse(new Uint8Array(body), { status, headers: hdrs, url }));
        };
        sock.on('end', onEnd);
        sock.on('error', (err) => doneErr(new TypeError(`fetch proxy failed: ${err && err.message ? err.message : String(err)}`)));
      };

      const startNativeFetch = () => {
        if (signal && signal.aborted) {
          reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
          return;
        }
        if (proxyUrl) {
          startProxyFetch();
          return;
        }
        const headersJson = JSON.stringify(headersToPairs(reqHeaders));
        const followRedirects = redirect === 'follow';
        const perfStartTime = (globalThis.performance && typeof globalThis.performance.now === 'function') ? globalThis.performance.now() : 0;
        const ah = globalThis.__home_async_hooks_internal;
        const fetchFrame = ah ? ah.captureFrame() : undefined;
        const id = fetchStart(method, url, headersJson, reqBody, false, followRedirects, decompress);
        if (id < 0) {
          reject(new TypeError('fetch failed: unable to start HTTP request'));
          return;
        }
        const resolveWrapped = redirect === 'error'
          ? (resp) => {
              if (resp && resp.status >= 300 && resp.status < 400) {
                reject(new TypeError('fetch failed: redirect not allowed (redirect: error)'));
              } else {
                resolve(resp);
              }
            }
          : resolve;
        const entry = {
          id, url, method, reqHeaders, reqBody, decompress, maxDecompressedBytes,
          perfStartTime, fetchFrame, resolve: resolveWrapped, reject, signal, done: false,
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', () => {
            if (entry.done) return;
            entry.done = true;
            reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
          }, { once: true });
        }
        activeFetches.push(entry);
      };

      const start = () => {
      if (signal && signal.aborted) {
        reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
        return;
      }

      if (url.startsWith('data:')) {
        const comma = url.indexOf(',');
        if (comma < 0) { reject(new TypeError('Invalid data: URL')); return; }
        let meta = url.slice(5, comma);
        const data = url.slice(comma + 1);
        let isB64 = false;
        if (/;base64$/i.test(meta)) { isB64 = true; meta = meta.slice(0, -7); }
        const bytes = isB64 ? BufferCtor.from(data, 'base64') : encodeUtf8(decodeURIComponent(data));
        resolve(new HomeResponse(bytes, { status: 200, headers: { 'content-type': meta || 'text/plain;charset=US-ASCII' }, url }));
        return;
      }

      if (url.startsWith('file:')) {
        let p = url.slice(5);
        if (p.startsWith('//')) p = p.slice(2);
        p = decodeURIComponent(p);
        try {
          const bytes = readFileZeroCopy(p);
          resolve(new HomeResponse(bytes, { status: 200, headers: { 'content-type': mimeForPath(p) }, url }));
        } catch (err) {
          reject(new TypeError(`fetch failed: ${err.message}`));
        }
        return;
      }

      startNativeFetch();
      };
      if (pendingBody) pendingBody().then((bytes) => { reqBody = bytes; start(); }).catch(reject);
      else start();
    });
  };

  // -------------------------------------------------------------------------
  // Concurrent HTTP/1.1 Server: Bun.serve / Home.serve
  // -------------------------------------------------------------------------

  function serve(options) {
    if (!options || typeof options.fetch !== 'function') {
      throw new TypeError('Bun.serve requires a fetch(request) handler');
    }
    const hostname = options.hostname || '0.0.0.0';
    const requestedPort = options.port !== undefined ? Number(options.port) : 3000;
    let fetchHandler = options.fetch;
    let errorHandler = typeof options.error === 'function' ? options.error : null;
    const pendingReqs = new Map();
    const reqIpMap = new WeakMap();
    const finishPending = (reqId) => {
      const rec = pendingReqs.get(reqId);
      if (!rec) return false;
      pendingReqs.delete(reqId);
      rec.settled = true;
      return true;
    };

    const actualPort = httpServe(hostname, requestedPort, function onHttpRequest(reqId, method, url, headersJson, bodyBytes, remoteAddress, remotePort) {
      let parsedHeaders = [];
      try { parsedHeaders = JSON.parse(headersJson || '[]'); } catch {}
      const reqAbort = new globalThis.AbortController();
      const pendingRec = { reqAbort, settled: false };
      pendingReqs.set(reqId, pendingRec);
      reqAbort.signal.addEventListener('abort', () => {
        // Release abandoned promise ownership immediately on abort (#595)
        finishPending(reqId);
      }, { once: true });
      const req = new HomeRequest(url, {
        method,
        headers: parsedHeaders,
        body: bodyBytes || null,
        signal: reqAbort.signal,
      });
      if (typeof remoteAddress === 'string' && remoteAddress.length > 0) {
        reqIpMap.set(req, {
          address: remoteAddress,
          family: remoteAddress.includes(':') ? 'IPv6' : 'IPv4',
          port: Number(remotePort) || 0,
        });
      }

      function sendResponse(resp) {
        if (!finishPending(reqId)) return;
        if (!resp || typeof resp !== 'object') {
          httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Invalid Response'), null);
          return;
        }
        const status = Number(resp.status) || 200;
        const hdrPairs = headersToPairs(resp.headers);
        const impliedType = resp._impliedType || (resp._bodyBytes && resp._bodyBytes.byteLength > 0 && !resp._bodyStream ? 'application/octet-stream' : '');
        if (impliedType && !hdrPairs.some(pair => String(pair[0]).toLowerCase() === 'content-type')) hdrPairs.push(['content-type', impliedType]);
        const hdrJson = JSON.stringify(hdrPairs);

        if (typeof resp.__homeFilePath === 'string' && resp.__homeFilePath.length > 0) {
          httpFinish(reqId, status, hdrJson, null, resp.__homeFilePath);
          return;
        }
        if (resp._bodyStream) {
          if (typeof httpStreamStart === 'function' && typeof resp._bodyStream.getReader === 'function') {
            if (!httpStreamStart(reqId, status, hdrJson)) {
              reqAbort.abort();
              if (typeof resp._bodyStream.cancel === 'function') {
                try { Promise.resolve(resp._bodyStream.cancel()).catch(() => {}); } catch {}
              }
              return;
            }
            const reader = resp._bodyStream.getReader();
            let streamDone = false;
            const streamEntry = {
              reqId,
              abort() {
                if (streamDone) return;
                streamDone = true;
                reqAbort.abort();
                try { Promise.resolve(reader.cancel()).catch(() => {}); } catch {}
              },
            };
            activeHttpStreams.push(streamEntry);
            const cleanup = () => {
              streamDone = true;
              const idx = activeHttpStreams.indexOf(streamEntry);
              if (idx >= 0) activeHttpStreams.splice(idx, 1);
            };
            const pump = () => {
              if (streamDone) return;
              reader.read().then(({ done, value }) => {
                if (streamDone) return;
                if (done) {
                  cleanup();
                  httpStreamEnd(reqId);
                  return;
                }
                const chunk = value instanceof Uint8Array ? value : toUint8(value);
                if (chunk.byteLength > 0 && !httpStreamChunk(reqId, chunk)) {
                  cleanup();
                  reqAbort.abort();
                  try { Promise.resolve(reader.cancel()).catch(() => {}); } catch {}
                  return;
                }
                pump();
              }, () => {
                cleanup();
                httpStreamEnd(reqId);
              });
            };
            pump();
            return;
          }
          drainStreamToBytes(resp._bodyStream).then(
            bytes => httpFinish(reqId, status, hdrJson, bytes, null),
            () => httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Stream Error'), null)
          );
          return;
        }
        const isEmpty = resp instanceof HomeResponse && resp._bodyBytes === null && !resp.__homeFilePath && !resp._bodyFileTemp;
        if (isEmpty || resp._bodyBytes instanceof Uint8Array) {
          httpFinish(reqId, status, hdrJson, isEmpty ? new Uint8Array(0) : resp._bodyBytes, null);
          return;
        }
        if (typeof resp.bytes === 'function') {
          Promise.resolve(resp.bytes()).then(
            bytes => httpFinish(reqId, status, hdrJson, toUint8(bytes), null),
            () => httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Response Error'), null)
          );
          return;
        }
        httpFinish(reqId, status, hdrJson, new Uint8Array(0), null);
      }

      function handleFailure(err) {
        if (!finishPending(reqId)) return;
        if (errorHandler) {
          try {
            Promise.resolve(errorHandler(err)).then(sendResponse, () => {
              httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Internal Server Error'), null);
            });
            return;
          } catch {}
        }
        const msg = (err && err.message) ? String(err.message) : 'Internal Server Error';
        httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8(msg), null);
      }

      try {
        const result = fetchHandler(req, server);
        if (result && typeof result.then === 'function') {
          result.then(sendResponse, handleFailure);
        } else {
          sendResponse(result);
        }
      } catch (err) {
        handleFailure(err);
      }
    });

    if (actualPort === null || actualPort === undefined) {
      const err = new Error(`Failed to start server on ${hostname}:${requestedPort}`);
      err.code = 'EADDRINUSE';
      throw err;
    }

    const displayHost = hostname === '0.0.0.0' ? 'localhost' : hostname;
    let serverStopped = false;
    const server = {
      port: actualPort,
      hostname,
      url: typeof URL === 'function' ? new URL(`http://${displayHost}:${actualPort}/`) : `http://${displayHost}:${actualPort}/`,
      development: Boolean(options.development),
      get pendingRequests() { return pendingReqs.size; },
      abortPendingRequests() {
        for (const [id, rec] of Array.from(pendingReqs.entries())) {
          pendingReqs.delete(id);
          rec.settled = true;
          try { rec.reqAbort.abort(); } catch {}
        }
      },
      stop() {
        if (serverStopped) return;
        serverStopped = true;
        server.abortPendingRequests();
        httpStop(actualPort);
      },
      reload(nextOpts) {
        if (nextOpts && typeof nextOpts.fetch === 'function') fetchHandler = nextOpts.fetch;
        if (nextOpts && typeof nextOpts.error === 'function') errorHandler = nextOpts.error;
      },
      requestIP(req) {
        return req && typeof req === 'object' ? (reqIpMap.get(req) || null) : null;
      },
      fetch(reqOrUrl, init) {
        const req = (reqOrUrl instanceof HomeRequest || (typeof globalThis.Request === 'function' && reqOrUrl instanceof globalThis.Request))
          ? reqOrUrl
          : new HomeRequest(reqOrUrl, init);
        try {
          return Promise.resolve(fetchHandler(req, server)).catch((err) => {
            if (errorHandler) return Promise.resolve(errorHandler(err));
            throw err;
          });
        } catch (err) {
          if (errorHandler) return Promise.resolve(errorHandler(err));
          return Promise.reject(err);
        }
      },
      ref() {},
      unref() {},
    };
    Object.defineProperty(server, Symbol.dispose, { value() { server.stop(true); }, writable: true, enumerable: false, configurable: true });
    return server;
  }

  // -------------------------------------------------------------------------
  // Event Loop Tick (drains signals, fetches, pipes, async children)
  // -------------------------------------------------------------------------

  function eventTick() {
    let didWork = false;
    let hasActive = false;

    // 0. Non-blocking POSIX sockets (node:net, node:http, node:dgram, Bun.listen)
    if (typeof globalThis.__home_tool_net_pump === 'function') {
      const netBits = globalThis.__home_tool_net_pump();
      if (netBits & 1) hasActive = true;
      if (netBits & 2) didWork = true;
    }

    // 1. POSIX signals
    const sigBits = takeSignals();
    if (sigBits) {
      didWork = true;
      const fired = [];
      if (sigBits & 1) fired.push(['SIGINT', 2]);
      if (sigBits & 2) fired.push(['SIGTERM', 15]);
      if (sigBits & 4) fired.push(['SIGHUP', 1]);
      for (let i = 0; i < fired.length; i++) {
        const [name, num] = fired[i];
        const had = typeof process.emit === 'function' && process.emit(name, name);
        if (!had && (name === 'SIGINT' || name === 'SIGTERM')) {
          process.exit(128 + num);
        }
      }
    }

    // 2. Background native TLS fetches
    for (let i = activeFetches.length - 1; i >= 0; i--) {
      const f = activeFetches[i];
      const res = fetchPoll(f.id);
      if (res === null || res === undefined) {
        if (!f.done) hasActive = true;
        continue;
      }
      activeFetches.splice(i, 1);
      didWork = true;
      if (f.done) {
        if (res.bodyFile) { try { fs.unlinkSync(res.bodyFile); } catch {} }
        continue;
      }
      f.done = true;
      const ah = globalThis.__home_async_hooks_internal;
      const prevFrame = ah && f.fetchFrame !== undefined ? ah.swapFrame(f.fetchFrame) : undefined;
      try {
        if (res.error) {
          f.reject(new TypeError(res.error));
        } else {
          let hdrs = [];
          try { hdrs = JSON.parse(res.headersJson || '[]'); } catch {}
          let finalBody = res.body || null;
          if (f.decompress !== false && finalBody && finalBody.byteLength > 0) {
            const ceIdx = hdrs.findIndex(([k]) => String(k).toLowerCase() === 'content-encoding');
            if (ceIdx >= 0) {
              const ceVal = String(hdrs[ceIdx][1] || '').trim().toLowerCase();
              const zlibMod = builtins.zlib || builtins['node:zlib'];
              if (ceVal === 'br' && zlibMod && typeof zlibMod.brotliDecompressSync === 'function') {
                const decOpts = f.maxDecompressedBytes > 0 ? { maxOutputLength: f.maxDecompressedBytes } : undefined;
                try {
                  finalBody = new Uint8Array(zlibMod.brotliDecompressSync(BufferCtor.from(finalBody), decOpts));
                } catch (decErr) {
                  f.reject(decErr);
                  continue;
                }
                hdrs = hdrs.filter(([k]) => {
                  const lk = String(k).toLowerCase();
                  return lk !== 'content-encoding' && lk !== 'content-length';
                });
              }
            }
          }
          if (f.maxDecompressedBytes > 0 && finalBody && finalBody.byteLength > f.maxDecompressedBytes) {
            const limErr = new RangeError(`Decompressed fetch response (${finalBody.byteLength} bytes) exceeds maxDecompressedBytes (${f.maxDecompressedBytes})`);
            limErr.code = 'ERR_BUFFER_TOO_LARGE';
            f.reject(limErr);
            continue;
          }
          const resp = new HomeResponse(finalBody, {
            status: res.status || 200,
            headers: hdrs,
            url: res.url || f.url || '',
            redirected: res.redirected,
          });
          if (res.bodyFile) {
            resp._bodyBytes = null;
            resp._bodyFileTemp = res.bodyFile;
          }
          if (globalThis.performance && typeof globalThis.performance.markResourceTiming === 'function') {
            const endTime = globalThis.performance.now();
            const byteLen = res.body ? res.body.byteLength : 0;
            globalThis.performance.markResourceTiming(
              { startTime: f.perfStartTime || endTime, endTime },
              res.url || f.url || '',
              'fetch',
              globalThis,
              '',
              { encodedBodySize: byteLen, decodedBodySize: byteLen },
              resp.status,
            );
          }
          f.resolve(resp);
        }
      } finally {
        if (ah && f.fetchFrame !== undefined) ah.swapFrame(prevFrame);
      }
    }

    // 3. Active non-blocking pipes
    for (let i = activePipes.length - 1; i >= 0; i--) {
      const p = activePipes[i];
      if (p._fd < 0 || p._ended) {
        activePipes.splice(i, 1);
        continue;
      }
      if (!p._paused && readPipe(p) > 0) didWork = true;
      if (!p._ended && p._fd >= 0 && !p._idle) hasActive = true;
    }

    // 3b. Active writable pipes (non-blocking EAGAIN drain)
    for (let i = activeWritablePipes.length - 1; i >= 0; i--) {
      const wp = activeWritablePipes[i];
      if (wp._drain()) didWork = true;
      if (wp._hasPending()) hasActive = true;
    }

    // 3c. Active streaming HTTP responses (detect client disconnect)
    if (typeof httpStreamOpen === 'function') {
      for (let i = activeHttpStreams.length - 1; i >= 0; i--) {
        const st = activeHttpStreams[i];
        if (!httpStreamOpen(st.reqId)) {
          activeHttpStreams.splice(i, 1);
          didWork = true;
          st.abort();
        } else {
          hasActive = true;
        }
      }
    }

    // 4. Child processes and message channels
    const processBits = subprocess.poll();
    if (processBits & 1) hasActive = true;
    if (processBits & 2) didWork = true;

    return (hasActive ? 1 : 0) | (didWork ? 2 : 0);
  }

  globalThis.__home_tool_net_host_integrated = true;
  if (typeof globalThis.__home_tool_net_sync_host_mode === 'function') {
    globalThis.__home_tool_net_sync_host_mode();
  }
  setEventTick(eventTick);

  // -------------------------------------------------------------------------
  // Augment node:fs & node:fs/promises
  // -------------------------------------------------------------------------

  if (fs) {
    if (typeof fs.opendirSync !== 'function' || fullAppMode) {
      fs.opendirSync = function opendirSync(targetPath) {
        const p = String(targetPath);
        const errCode = fsOpendirCheck(p);
        if (errCode) throw makeErrnoError(errCode, 'opendir', p);
        const entries = fs.readdirSync(p, { withFileTypes: true });
        let idx = 0;
        let closed = false;
        return {
          path: p,
          readSync() {
            if (closed || idx >= entries.length) return null;
            return entries[idx++];
          },
          async read() { return this.readSync(); },
          closeSync() { closed = true; },
          async close() { closed = true; },
          [Symbol.asyncIterator]() {
            const self = this;
            return {
              async next() {
                const v = self.readSync();
                if (v === null) { self.closeSync(); return { done: true, value: undefined }; }
                return { done: false, value: v };
              },
            };
          },
        };
      };
    }

    if (fsPromises && (typeof fsPromises.opendir !== 'function' || fullAppMode)) {
      fsPromises.opendir = async function opendir(targetPath) { return fs.opendirSync(targetPath); };
    }

    fs.statfsSync = function statfsSync(targetPath) {
      const p = String(targetPath);
      const res = fsStatfs(p);
      if (!res) throw makeErrnoError('ENOENT', 'statfs', p);
      return res;
    };
    if (fsPromises) {
      fsPromises.statfs = async function statfs(targetPath) { return fs.statfsSync(targetPath); };
    }

    if (typeof fs.rmdirSync !== 'function' || fullAppMode) {
      fs.rmdirSync = function rmdirSync(targetPath, opts) {
        const p = String(targetPath);
        if (opts && opts.recursive) {
          fs.rmSync(p, { recursive: true, force: false });
          return;
        }
        const errCode = fsRmdir(p);
        if (errCode) throw makeErrnoError(errCode, 'rmdir', p);
      };
    }
    if (fsPromises && (typeof fsPromises.rmdir !== 'function' || fullAppMode)) {
      fsPromises.rmdir = async function rmdir(targetPath, opts) { fs.rmdirSync(targetPath, opts); };
    }

    if (fsPromises && (typeof fsPromises.lstat !== 'function' || fullAppMode)) {
      fsPromises.lstat = async function lstat(targetPath, opts) { return fs.lstatSync(targetPath, opts); };
    }

    if (typeof fs.symlinkSync !== 'function' || fullAppMode) {
      fs.symlinkSync = function symlinkSync(target, linkPath) {
        const errCode = fsSymlink(String(target), String(linkPath));
        if (errCode) throw makeErrnoError(errCode, 'symlink', String(linkPath));
      };
    }
    if (fsPromises && (typeof fsPromises.symlink !== 'function' || fullAppMode)) {
      fsPromises.symlink = async function symlink(target, linkPath) { fs.symlinkSync(target, linkPath); };
    }

    if (typeof fs.readlinkSync !== 'function' || fullAppMode) {
      fs.readlinkSync = function readlinkSync(targetPath) {
        const p = String(targetPath);
        const res = fsReadlink(p);
        if (!res || res.error) throw makeErrnoError((res && res.error) || 'EINVAL', 'readlink', p);
        return res.target;
      };
    }
    if (fsPromises && (typeof fsPromises.readlink !== 'function' || fullAppMode)) {
      fsPromises.readlink = async function readlink(targetPath) { return fs.readlinkSync(targetPath); };
    }

    if (typeof fs.linkSync !== 'function' || fullAppMode) {
      fs.linkSync = function linkSync(existingPath, newPath) {
        const errCode = fsLink(String(existingPath), String(newPath));
        if (errCode) throw makeErrnoError(errCode, 'link', String(newPath));
      };
    }
    if (fsPromises && (typeof fsPromises.link !== 'function' || fullAppMode)) {
      fsPromises.link = async function link(existingPath, newPath) { fs.linkSync(existingPath, newPath); };
    }

    if (typeof fs.utimesSync !== 'function' || (fullAppMode && !fs.utimesSync.__homeNativeNs)) {
      fs.utimesSync = function utimesSync(targetPath, atime, mtime) {
        const toSec = (v) => v instanceof Date ? v.getTime() / 1000 : Number(v);
        const errCode = fsUtimes(String(targetPath), toSec(atime), toSec(mtime));
        if (errCode) throw makeErrnoError(errCode, 'utime', String(targetPath));
      };
    }
    if (fsPromises && (typeof fsPromises.utimes !== 'function' || fullAppMode)) {
      fsPromises.utimes = async function utimes(targetPath, atime, mtime) { fs.utimesSync(targetPath, atime, mtime); };
    }

    function wrapAsyncCallback(fn) {
      return function (...args) {
        const cb = typeof args[args.length - 1] === 'function' ? args.pop() : null;
        setImmediate(() => {
          try {
            const val = fn(...args);
            if (cb) cb(null, val);
          } catch (err) {
            if (cb) cb(err);
          }
        });
      };
    }
    if (typeof fs.rm !== 'function') fs.rm = wrapAsyncCallback((p, o) => fs.rmSync(p, o));
    if (typeof fs.rename !== 'function') fs.rename = wrapAsyncCallback((a, b) => fs.renameSync(a, b));
    if (typeof fs.chmod !== 'function') fs.chmod = wrapAsyncCallback((p, m) => fs.chmodSync(p, m));
    if (typeof fs.mkdtemp !== 'function') fs.mkdtemp = wrapAsyncCallback((p, o) => fs.mkdtempSync(p, o));

    if (typeof fs.watch !== 'function') {
      fs.watch = function watch(filename, options, listener) {
        if (typeof options === 'function') {
          listener = options;
          options = {};
        }
        const opts = typeof options === 'string' ? { encoding: options } : (options || {});
        const target = String(filename);
        const initialStat = fs.statSync(target);
        const isDir = initialStat.isDirectory();
        const watcher = new EventEmitter();
        if (typeof listener === 'function') watcher.on('change', listener);

        let closed = false;
        let lastMtimeMs = initialStat.mtimeMs;
        let lastSize = initialStat.size;
        let knownEntries = null;
        if (isDir) {
          try { knownEntries = new Set(fs.readdirSync(target)); }
          catch { knownEntries = new Set(); }
        }

        const intervalMs = Math.max(250, Number(opts.interval) || 1500);
        const timer = setInterval(() => {
          if (closed) return;
          try {
            const st = fs.statSync(target);
            if (isDir && st.isDirectory()) {
              let current = null;
              try { current = new Set(fs.readdirSync(target)); } catch { return; }
              if (knownEntries) {
                for (const name of current) {
                  if (!knownEntries.has(name)) watcher.emit('change', 'rename', name);
                }
                for (const name of knownEntries) {
                  if (!current.has(name)) watcher.emit('change', 'rename', name);
                }
              }
              knownEntries = current;
              if (st.mtimeMs !== lastMtimeMs) lastMtimeMs = st.mtimeMs;
            } else if (st.mtimeMs !== lastMtimeMs || st.size !== lastSize) {
              lastMtimeMs = st.mtimeMs;
              lastSize = st.size;
              const base = target.slice(target.lastIndexOf('/') + 1);
              watcher.emit('change', 'change', base);
            }
          } catch (err) {
            if (err && (err.code === 'ENOENT' || err.code === 'ENOTDIR')) {
              const base = target.slice(target.lastIndexOf('/') + 1);
              watcher.emit('change', 'rename', base);
              watcher.close();
            } else {
              watcher.emit('error', err);
            }
          }
        }, intervalMs);

        if (opts.persistent === false && timer && typeof timer.unref === 'function') {
          timer.unref();
        }
        watcher.close = function close() {
          if (closed) return;
          closed = true;
          clearInterval(timer);
          watcher.emit('close');
        };
        watcher.ref = function ref() {
          if (timer && typeof timer.ref === 'function') timer.ref();
          return watcher;
        };
        watcher.unref = function unref() {
          if (timer && typeof timer.unref === 'function') timer.unref();
          return watcher;
        };
        return watcher;
      };
    }

    if (typeof fs.truncateSync !== 'function' || fullAppMode) {
      fs.truncateSync = function truncateSync(targetPath, len) {
        const p = String(targetPath);
        const errCode = fsTruncate(p, Number(len) || 0);
        if (errCode) throw makeErrnoError(errCode, 'truncate', p);
      };
    }
    if (fsPromises && (typeof fsPromises.truncate !== 'function' || fullAppMode)) {
      fsPromises.truncate = async function truncate(targetPath, len) { fs.truncateSync(targetPath, len); };
    }

    function makeStatsFromFstat(s) {
      const mtime = new Date(s.mtimeMs || 0);
      return {
        size: s.size,
        mode: s.mode,
        ino: s.ino,
        uid: s.uid,
        gid: s.gid,
        mtimeMs: s.mtimeMs,
        atimeMs: s.mtimeMs,
        ctimeMs: s.mtimeMs,
        birthtimeMs: s.mtimeMs,
        mtime,
        atime: mtime,
        ctime: mtime,
        birthtime: mtime,
        isFile: () => Boolean(s.isFile),
        isDirectory: () => Boolean(s.isDir),
        isSymbolicLink: () => Boolean(s.isLink),
        isBlockDevice: () => false,
        isCharacterDevice: () => false,
        isFIFO: () => false,
        isSocket: () => false,
      };
    }

    // Real OS file descriptor operations (zero-copy!)
    const origOpenSync = fs.openSync;
    const origReadSync = fs.readSync;
    const origCloseSync = fs.closeSync;
    const realFds = new Set();

    function openRealFd(targetPath, flags, mode) {
      const p = String(targetPath);
      const f = typeof flags === 'string' ? flags : 'r';
      const m = typeof mode === 'number' ? mode : 0o666;
      const res = fsFdOpen(p, f, m);
      if (!res || res.error) throw makeErrnoError((res && res.error) || 'EIO', 'open', p);
      realFds.add(res.fd);
      return res.fd;
    }

    if (fullAppMode || typeof fs.openSync !== 'function') {
      fs.openSync = openRealFd;
      fs.readSync = function readSync(fd, buffer, offset, length, position) {
        if (!realFds.has(fd) && typeof origReadSync === 'function') {
          return origReadSync(fd, buffer, offset, length, position);
        }
        let off = offset || 0;
        let len = length;
        let pos = position;
        if (typeof offset === 'object' && offset !== null) {
          off = offset.offset || 0;
          len = offset.length;
          pos = offset.position;
        }
        if (len === undefined) len = buffer.byteLength - off;
        const n = fsFdPread(fd, buffer, off, len, pos === undefined || pos === null ? null : pos);
        if (n < 0) throw makeErrnoError('EIO', 'read');
        return n;
      };
      fs.closeSync = function closeSync(fd) {
        if (realFds.has(fd)) {
          realFds.delete(fd);
          fdClose(fd);
          return;
        }
        if (typeof origCloseSync === 'function') return origCloseSync(fd);
        fdClose(fd);
      };
    } else if (typeof origOpenSync === 'function') {
      // In home-tool mode keep origOpenSync, still expose writeSync/fstatSync/fsyncSync/ftruncateSync
    }

    fs.writeSync = function writeSync(fd, data, offsetOrPos, lengthOrEnc, position) {
      let bytes, off = 0, len = 0, pos = null;
      if (typeof data === 'string') {
        const enc = typeof lengthOrEnc === 'string' ? lengthOrEnc : 'utf8';
        bytes = BufferCtor.from(data, enc);
        len = bytes.byteLength;
        pos = typeof offsetOrPos === 'number' ? offsetOrPos : null;
      } else {
        bytes = toUint8(data);
        off = typeof offsetOrPos === 'number' ? offsetOrPos : 0;
        len = typeof lengthOrEnc === 'number' ? lengthOrEnc : (bytes.byteLength - off);
        pos = typeof position === 'number' ? position : null;
      }
      const n = fsFdPwrite(fd, bytes, off, len, pos);
      if (n < 0) throw makeErrnoError('EIO', 'write');
      return n;
    };

    if (typeof fs.fstatSync !== 'function' || !fs.fstatSync.__homeNativeNs) {
      fs.fstatSync = function fstatSync(fd) {
        const s = fsFdFstat(fd);
        if (!s) throw makeErrnoError('EBADF', 'fstat');
        return makeStatsFromFstat(s);
      };
    }
    fs.fsyncSync = function fsyncSync(fd) {
      if (fsFdFsync(fd) !== 0) throw makeErrnoError('EBADF', 'fsync');
    };
    fs.ftruncateSync = function ftruncateSync(fd, len) {
      if (fsFdFtruncate(fd, Number(len) || 0) !== 0) throw makeErrnoError('EBADF', 'ftruncate');
    };

    if (fsPromises) {
      fsPromises.open = async function open(targetPath, flags, mode) {
        const fd = openRealFd(targetPath, flags || 'r', mode || 0o666);
        let closed = false;
        return {
          fd,
          async read(buffer, offset, length, position) {
            let off = offset || 0, len = length, pos = position;
            if (typeof offset === 'object' && offset !== null) {
              off = offset.offset || 0; len = offset.length; pos = offset.position;
            }
            if (!buffer) buffer = BufferCtor.alloc(16384);
            if (len === undefined) len = buffer.byteLength - off;
            const bytesRead = fsFdPread(fd, buffer, off, len, pos === undefined || pos === null ? null : pos);
            if (bytesRead < 0) throw makeErrnoError('EIO', 'read');
            return { bytesRead, buffer };
          },
          async write(data, offset, length, position) {
            const bytesWritten = fs.writeSync(fd, data, offset, length, position);
            return { bytesWritten, buffer: data };
          },
          async stat(opts) { return fs.fstatSync(fd, opts); },
          async sync() { fs.fsyncSync(fd); },
          async datasync() { fs.fsyncSync(fd); },
          async truncate(len) { fs.ftruncateSync(fd, len); },
          async readFile(opts) {
            const st = fs.fstatSync(fd);
            const buf = BufferCtor.allocUnsafe(st.size);
            let off = 0;
            while (off < st.size) {
              const n = fsFdPread(fd, buf, off, st.size - off, off);
              if (n <= 0) break;
              off += n;
            }
            const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
            return enc ? buf.subarray(0, off).toString(enc) : buf.subarray(0, off);
          },
          async close() {
            if (!closed) { closed = true; realFds.delete(fd); fdClose(fd); }
          },
        };
      };
    }

    // Zero-copy fs.createReadStream & fs.createWriteStream
    fs.createReadStream = function createReadStream(targetPath, opts) {
      const p = String(targetPath);
      const o = typeof opts === 'string' ? { encoding: opts } : (opts || {});
      const hwm = Number(o.highWaterMark) || 64 * 1024;
      const start = o.start !== undefined ? Number(o.start) : 0;
      const end = o.end !== undefined ? Number(o.end) : Infinity;
      const enc = o.encoding || null;
      const ee = new EventEmitter();
      ee.path = p;
      let destroyed = false;
      ee.destroy = function () { destroyed = true; return ee; };
      ee.pipe = function (dest) {
        ee.on('data', chunk => { if (dest && typeof dest.write === 'function') dest.write(chunk); });
        ee.on('end', () => { if (dest && typeof dest.end === 'function') dest.end(); });
        ee.on('error', err => { if (dest && typeof dest.emit === 'function') dest.emit('error', err); });
        return dest;
      };
      ee[Symbol.asyncIterator] = function () {
        let offset = start;
        let done = false;
        return {
          async next() {
            if (done || destroyed || offset > end) { done = true; return { done: true, value: undefined }; }
            const want = Number.isFinite(end) ? Math.min(hwm, end - offset + 1) : hwm;
            const buf = BufferCtor.allocUnsafe(want);
            const n = fsReadInto(p, offset, buf, 0, want);
            if (n <= 0) { done = true; return { done: true, value: undefined }; }
            offset += n;
            const slice = n === want ? buf : buf.subarray(0, n);
            return { done: false, value: enc ? slice.toString(enc) : slice };
          },
        };
      };

      const startReading = () => {
        if (destroyed) return;
        let st;
        try { st = fs.statSync(p); } catch (err) { ee.emit('error', err); ee.emit('close'); return; }
        const limit = Number.isFinite(end) ? Math.min(end + 1, st.size) : st.size;
        let offset = start;
        function pump() {
          if (destroyed) { ee.emit('close'); return; }
          if (offset >= limit) { ee.emit('end'); ee.emit('close'); return; }
          const want = Math.min(hwm, limit - offset);
          const buf = BufferCtor.allocUnsafe(want);
          const n = fsReadInto(p, offset, buf, 0, want);
          if (typeof n === 'string' || n < 0) { ee.emit('error', makeErrnoError(typeof n === 'string' ? n : 'EIO', 'read', p)); ee.emit('close'); return; }
          if (n === 0) { ee.emit('end'); ee.emit('close'); return; }
          offset += n;
          const chunk = n === want ? buf : buf.subarray(0, n);
          ee.emit('data', enc ? chunk.toString(enc) : chunk);
          setImmediate(pump);
        }
        pump();
      };
      setImmediate(startReading);
      return ee;
    };

    fs.createWriteStream = function createWriteStream(targetPath, opts) {
      const p = String(targetPath);
      const o = typeof opts === 'string' ? { encoding: opts } : (opts || {});
      const ee = new EventEmitter();
      ee.path = p;
      ee.bytesWritten = 0;
      let fd = -1;
      let closed = false;
      try {
        fd = openRealFd(p, o.flags || 'w', o.mode || 0o666);
      } catch (err) {
        setImmediate(() => { ee.emit('error', err); ee.emit('close'); });
      }
      ee.write = function (chunk, encoding, cb) {
        if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
        if (closed || fd < 0) {
          const e = new Error('Write stream is closed');
          if (cb) cb(e); else ee.emit('error', e);
          return false;
        }
        const bytes = typeof chunk === 'string' ? BufferCtor.from(chunk, encoding || 'utf8') : toUint8(chunk);
        const n = fsFdPwrite(fd, bytes, 0, bytes.byteLength, null);
        if (n < 0) {
          const e = makeErrnoError('EIO', 'write', p);
          if (cb) cb(e); else ee.emit('error', e);
          return false;
        }
        ee.bytesWritten += n;
        if (cb) cb(null);
        return true;
      };
      ee.end = function (chunk, encoding, cb) {
        if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
        else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
        if (chunk !== undefined) ee.write(chunk, encoding);
        if (!closed && fd >= 0) {
          realFds.delete(fd);
          fdClose(fd);
          fd = -1;
          closed = true;
        }
        setImmediate(() => {
          if (cb) cb();
          ee.emit('finish');
          ee.emit('close');
        });
        return ee;
      };
      ee.destroy = function (err) {
        if (!closed && fd >= 0) {
          realFds.delete(fd);
          fdClose(fd);
          fd = -1;
          closed = true;
        }
        if (err) ee.emit('error', err);
        ee.emit('close');
        return ee;
      };
      return ee;
    };

    // In fullAppMode, accelerate readFileSync / writeFileSync with zero-copy native I/O
    // (removes the 8 MiB tool_fs cap and avoids hex encoding overhead on large files).
    if (fullAppMode) {
      const origReadFileSync = fs.readFileSync;
      const origWriteFileSync = fs.writeFileSync;
      fs.readFileSync = function readFileSync(targetPath, opts) {
        if (typeof targetPath === 'number') {
          const st = fs.fstatSync(targetPath);
          const buf = BufferCtor.allocUnsafe(st.size);
          let off = 0;
          while (off < st.size) {
            const n = fsFdPread(targetPath, buf, off, st.size - off, off);
            if (n <= 0) break;
            off += n;
          }
          const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
          return enc ? buf.subarray(0, off).toString(enc) : buf.subarray(0, off);
        }
        const p = String(targetPath);
        const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
        try {
          const st = fs.statSync(p);
          if (st.isFile()) {
            const buf = readFileZeroCopy(p);
            return enc ? buf.toString(enc) : buf;
          }
        } catch (err) {
          if (err && err.code) throw err;
        }
        return origReadFileSync(targetPath, opts);
      };
      fs.writeFileSync = function writeFileSync(targetPath, data, opts) {
        if (typeof targetPath === 'number') {
          fs.writeSync(targetPath, data);
          return;
        }
        const p = String(targetPath);
        const o = typeof opts === 'string' ? { encoding: opts } : (opts || {});
        if ((!o.flag || o.flag === 'w' || o.flag === 'a') && o.mode === undefined) {
          const bytes = typeof data === 'string' ? BufferCtor.from(data, o.encoding || 'utf8') : toUint8(data);
          writeFileZeroCopy(p, bytes, o.flag === 'a');
          return;
        }
        return origWriteFileSync(targetPath, data, opts);
      };
      if (fsPromises) {
        fsPromises.readFile = async function readFile(p, opts) { return fs.readFileSync(p, opts); };
        fsPromises.writeFile = async function writeFile(p, data, opts) { fs.writeFileSync(p, data, opts); };
      }
    }
  }

  // -------------------------------------------------------------------------
  // Augment node:child_process & Bun.spawn / Bun.spawnSync
  // -------------------------------------------------------------------------

  const subprocess = globalThis.__home_tool_subprocess_factory({
    EventEmitter,
    Buffer: BufferCtor,
    process,
    builtins,
    signals: SIGNAL_NUMBERS,
    isAnyArrayBuffer: builtins['util/types'].isAnyArrayBuffer,
    openReader,
    openWriter: createWritablePipe,
    openEmitter: createPipeStream,
    spawnWithTerminal: globalThis.__home_tool_spawn_with_terminal,
    native: {
      spawn: spawnAsyncNative, wait: waitpidNative, kill: killNative, adopt: fdAdopt, watch: fdWatch,
      read: fdReadInto, write: fdWriteFrom, close: fdClose, poll: fdPoll,
    },
    errnoError: (code, syscall, file) => makeErrnoError(code, syscall, file),
    errnoName(number) {
      const { errno } = builtins.os && builtins.os.constants || {};
      return Object.keys(errno || {}).find(name => errno[name] === -number) || `Unknown system error ${number}`;
    },
    /** The content of a Blob, Request or Response, or null while it is a stream. */
    bodyBytes(value) {
      if (blobs && blobs.isBlob(value)) return blobs.blobBytes(value);
      if (value.__homeFilePath) return new Uint8Array(builtins.fs.readFileSync(value.__homeFilePath));
      return value._bodyStream ? null : value._bodyBytes || new Uint8Array(0);
    },
    /** What a Bun.file() stands for: a path, or an open descriptor. */
    fileTarget(value) {
      const file = blobs && blobs.fileRef(value);
      return file && (file.fd === undefined ? file.path : file.fd);
    },
  });
  delete globalThis.__home_tool_subprocess_factory;
  subprocess.attachToParent();

  if (childProc) {
    const { ChildProcess, exec, execFile, execFileSync, execSync, fork, spawn, spawnSync } = subprocess;
    Object.assign(childProc, { ChildProcess, exec, execFile, execFileSync, execSync, fork, spawn, spawnSync });
  }

  if (fullAppMode && pathMod && pathMod.win32) {
    const w = pathMod.win32;
    if (typeof w.join !== 'function') {
      w.join = function win32Join(...args) {
        const parts = [];
        for (let i = 0; i < args.length; i++) {
          if (typeof args[i] !== 'string') throw new TypeError('Path must be a string');
          if (args[i].length > 0) parts.push(args[i]);
        }
        return parts.length === 0 ? '.' : w.normalize(parts.join('\\'));
      };
    }
    if (typeof w.dirname !== 'function') {
      w.dirname = function win32Dirname(p) {
        const s = String(p);
        const norm = s.replace(/\//g, '\\');
        let end = norm.length;
        while (end > 1 && norm[end - 1] === '\\') end--;
        const slash = norm.lastIndexOf('\\', end - 1);
        if (slash < 0) return '.';
        if (slash === 0) return '\\';
        if (slash === 2 && norm[1] === ':') return norm.slice(0, 3);
        return norm.slice(0, slash);
      };
    }
    if (typeof w.basename !== 'function') {
      w.basename = function win32Basename(p, suffix) {
        const norm = String(p).replace(/\//g, '\\');
        let end = norm.length;
        while (end > 0 && norm[end - 1] === '\\') end--;
        const slash = norm.lastIndexOf('\\', end - 1);
        let base = norm.slice(slash + 1, end);
        if (suffix && base.endsWith(suffix)) base = base.slice(0, -suffix.length);
        return base;
      };
    }
    if (typeof w.extname !== 'function') {
      w.extname = function win32Extname(p) {
        const base = w.basename(p);
        const dot = base.lastIndexOf('.');
        return dot > 0 ? base.slice(dot) : '';
      };
    }
    if (typeof w.resolve !== 'function') {
      w.resolve = function win32Resolve(...args) {
        let resolved = '';
        for (let i = args.length - 1; i >= 0; i--) {
          const seg = String(args[i]);
          if (!seg) continue;
          resolved = resolved ? seg + '\\' + resolved : seg;
          if (w.isAbsolute(seg)) break;
        }
        return w.normalize(resolved || '.');
      };
    }
  }

  // -------------------------------------------------------------------------
  // Augment node:crypto, node:os, process
  // -------------------------------------------------------------------------

  if (cryptoMod && typeof cryptoMod.randomFillSync !== 'function') {
    cryptoMod.randomFillSync = function randomFillSync(buffer, offset, size) {
      const view = toUint8(buffer);
      const off = offset || 0;
      const len = size !== undefined ? size : (view.byteLength - off);
      if (len > 0) {
        const rand = cryptoMod.randomBytes(len);
        view.set(rand, off);
      }
      return buffer;
    };
  }

  if (osMod) {
    if (typeof osMod.loadavg !== 'function' || fullAppMode) {
      osMod.loadavg = function loadavg() { return osLoadavg() || [0, 0, 0]; };
    }
    if (typeof osMod.hostname !== 'function' || fullAppMode) {
      osMod.hostname = function hostname() { const s = osSysinfo(); return (s && s.hostname) || 'localhost'; };
    }
    if (typeof osMod.totalmem !== 'function' || fullAppMode) {
      osMod.totalmem = function totalmem() { const s = osSysinfo(); return (s && s.totalmem) || 0; };
    }
    if (typeof osMod.freemem !== 'function' || fullAppMode) {
      osMod.freemem = function freemem() { const s = osSysinfo(); return (s && s.freemem) || 0; };
    }
    if (typeof osMod.uptime !== 'function' || fullAppMode) {
      osMod.uptime = function uptime() { const s = osSysinfo(); return (s && s.uptime) || 0; };
    }
    if (typeof osMod.type !== 'function' || fullAppMode) {
      osMod.type = function type() { const s = osSysinfo(); return (s && s.type) || 'Darwin'; };
    }
    if (typeof osMod.machine !== 'function' || fullAppMode) {
      osMod.machine = function machine() { const s = osSysinfo(); return (s && s.machine) || process.arch; };
    }
    if (typeof osMod.version !== 'function' || fullAppMode) {
      osMod.version = function version() { const s = osSysinfo(); return (s && s.version) || ''; };
    }
    if (typeof osMod.networkInterfaces !== 'function' || fullAppMode) {
      osMod.networkInterfaces = function networkInterfaces() {
        const result = {};
        let list = [];
        try { list = JSON.parse(osNetIfaces() || '[]'); } catch {}
        for (let i = 0; i < list.length; i++) {
          const item = list[i];
          if (!result[item.name]) result[item.name] = [];
          result[item.name].push({
            address: item.address,
            netmask: item.internal ? '255.0.0.0' : '255.255.255.0',
            family: item.family || 'IPv4',
            mac: '00:00:00:00:00:00',
            internal: Boolean(item.internal),
            cidr: item.address + (item.internal ? '/8' : '/24'),
          });
        }
        return result;
      };
    }
  }

  if (typeof process === 'object' && process) {
    if (process.ppid === undefined) {
      Object.defineProperty(process, 'ppid', {
        get() { return processPpid(); },
        enumerable: true,
        configurable: true,
      });
    }
    const nativeExecPath = processExecPath();
    if (nativeExecPath && (fullAppMode || !process.execPath)) {
      try { Object.defineProperty(process, 'execPath', { value: nativeExecPath, writable: true, enumerable: true, configurable: true }); } catch {}
    }
    if (typeof process.kill !== 'function' || fullAppMode) {
      process.kill = function kill(pid, signal) {
        const sig = signal === 0 ? 0 : toSignalNumber(signal);
        const rc = killNative(Number(pid), sig);
        if (rc === 0) return true;
        const errno = -rc;
        const code = errno === 3 ? 'ESRCH' : errno === 1 ? 'EPERM' : 'EINVAL';
        throw makeErrnoError(code, 'kill', undefined, `kill ${code} ${pid}`);
      };
    }
  }

  // -------------------------------------------------------------------------
  // Augment globalThis.Bun & globalThis.Home
  // -------------------------------------------------------------------------

  const bunApi = globalThis.Bun || (globalThis.Bun = {});
  bunApi.serve = serve;
  if (typeof globalThis.Home === 'object' && globalThis.Home) {
    globalThis.Home.serve = serve;
  }
  if (typeof bunApi.sleep !== 'function') {
    bunApi.sleep = function sleep(ms) { return new Promise(r => setTimeout(r, Math.max(0, Number(ms) || 0))); };
  }
  if (typeof bunApi.gc !== 'function' && typeof gcRequestNative === 'function') {
    bunApi.gc = function gc(_sync) { gcRequestNative(); };
  }
  if (!bunApi.version) bunApi.version = '1.2.0-home';
  if (!bunApi.main) bunApi.main = (process.argv && process.argv[1]) || '';
  if (fullAppMode) {
    bunApi.spawn = subprocess.bunSpawn;
    bunApi.spawnSync = subprocess.bunSpawnSync;

    if (blobs) {
      blobs.usePipes(createPipeStream);
      blobs.useNative({ readPath: fsReadInto, writeFd: fdWriteFrom });
    }

    // Native Bun.listen (TCP listener / port probe)
    if (typeof tcpListenOpen === 'function' && (typeof bunApi.listen !== 'function' || fullAppMode)) {
      bunApi.listen = function bunListen(opts) {
        const hostname = (opts && opts.hostname) ? String(opts.hostname) : '0.0.0.0';
        const port = (opts && opts.port !== undefined) ? Number(opts.port) : 0;
        const opened = tcpListenOpen(hostname, port);
        if (!opened) {
          const err = new Error(`Failed to listen on ${hostname}:${port}`);
          err.code = 'EADDRINUSE';
          throw err;
        }
        let closed = false;
        return {
          hostname,
          port: opened.port,
          stop() {
            if (!closed) {
              closed = true;
              tcpListenClose(opened.fd);
            }
          },
          ref() {},
          unref() {},
          [Symbol.dispose]() { this.stop(true); },
        };
      };
    }

    // Native Bun.which (PATH executable resolution)
    if (typeof bunApi.which !== 'function' || fullAppMode) {
      bunApi.which = function bunWhich(command, opts) {
        const cmd = String(command || '');
        if (!cmd) return null;
        const pathMod = builtins['node:path'] || builtins.path;
        const isExecFile = (p) => {
          try {
            const st = fs.statSync(p);
            if (!st || !st.isFile()) return false;
            return (st.mode & 0o111) !== 0;
          } catch { return false; }
        };
        if (cmd.includes('/')) {
          const base = (opts && opts.cwd) ? String(opts.cwd) : process.cwd();
          const candidate = cmd.startsWith('/') ? cmd : (pathMod ? pathMod.resolve(base, cmd) : base + '/' + cmd);
          return isExecFile(candidate) ? candidate : null;
        }
        const rawPath = (opts && typeof opts.PATH === 'string') ? opts.PATH : (process.env && process.env.PATH ? process.env.PATH : '');
        const dirs = rawPath.split(':');
        for (let i = 0; i < dirs.length; i++) {
          const dir = dirs[i];
          if (!dir) continue;
          const candidate = dir.endsWith('/') ? (dir + cmd) : (dir + '/' + cmd);
          if (isExecFile(candidate)) return candidate;
        }
        return null;
      };
    }

    // Native Bun.secrets (macOS Keychain via `security -i` stdin / Linux Secret Service via `secret-tool`)
    if (!bunApi.secrets) {
      const secQuote = (s) => '"' + String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/[\r\n]/g, '') + '"';
      bunApi.secrets = {
        async get(opts) {
          const service = String((opts && opts.service) || '');
          const name = String((opts && opts.name) || '');
          if (!service || !name) return null;
          if (process.platform === 'darwin') {
            const p = bunApi.spawn(['/usr/bin/security', 'find-generic-password', '-s', service, '-a', name, '-w'], {
              stdin: 'ignore', stdout: 'pipe', stderr: 'ignore',
            });
            const [out, code] = await Promise.all([new HomeResponse(p.stdout).text(), p.exited]);
            return code === 0 ? out.replace(/\r?\n$/, '') : null;
          }
          const tool = bunApi.which('secret-tool');
          if (!tool) return null;
          const p = bunApi.spawn([tool, 'lookup', 'service', service, 'name', name], {
            stdin: 'ignore', stdout: 'pipe', stderr: 'ignore',
          });
          const [out, code] = await Promise.all([new HomeResponse(p.stdout).text(), p.exited]);
          return code === 0 ? out.replace(/\r?\n$/, '') : null;
        },
        async set(opts) {
          const service = String((opts && opts.service) || '');
          const name = String((opts && opts.name) || '');
          const value = String((opts && opts.value) ?? '');
          if (!service || !name) throw new TypeError('Bun.secrets.set requires service and name');
          if (process.platform === 'darwin') {
            // Pass command over stdin to `security -i` so the secret never appears in argv/ps.
            const script = `add-generic-password -U -s ${secQuote(service)} -a ${secQuote(name)} -w ${secQuote(value)}\n`;
            const p = bunApi.spawn(['/usr/bin/security', '-i'], {
              stdin: encodeUtf8(script), stdout: 'ignore', stderr: 'pipe',
            });
            const [err, code] = await Promise.all([new HomeResponse(p.stderr).text(), p.exited]);
            // `security -i` can exit 0 even when an interactive command fails, writing the error to stderr.
            if (code !== 0 || err.trim().length > 0) {
              throw new Error(err.trim() || 'Failed to store secret in macOS Keychain');
            }
            return;
          }
          const tool = bunApi.which('secret-tool');
          if (!tool) throw new Error('secret-tool (libsecret) is required to store secrets on Linux');
          const p = bunApi.spawn([tool, 'store', `--label=${service}`, 'service', service, 'name', name], {
            stdin: encodeUtf8(value), stdout: 'ignore', stderr: 'pipe',
          });
          const [err, code] = await Promise.all([new HomeResponse(p.stderr).text(), p.exited]);
          if (code !== 0) throw new Error(err.trim() || 'Failed to store secret via secret-tool');
        },
        async delete(opts) {
          const service = String((opts && opts.service) || '');
          const name = String((opts && opts.name) || '');
          if (!service || !name) return false;
          if (process.platform === 'darwin') {
            const p = bunApi.spawn(['/usr/bin/security', 'delete-generic-password', '-s', service, '-a', name], {
              stdin: 'ignore', stdout: 'ignore', stderr: 'ignore',
            });
            return (await p.exited) === 0;
          }
          const tool = bunApi.which('secret-tool');
          if (!tool) return false;
          const p = bunApi.spawn([tool, 'clear', 'service', service, 'name', name], {
            stdin: 'ignore', stdout: 'ignore', stderr: 'ignore',
          });
          return (await p.exited) === 0;
        },
      };
    }
  }

  // -------------------------------------------------------------------------
  // Extra Node/Bun Builtin Shims & __home_require / __zigjs_require
  // -------------------------------------------------------------------------

  const streamConsumers = {
    async text(stream) { return decodeUtf8(await drainStreamToBytes(stream)); },
    async json(stream) { return JSON.parse(await streamConsumers.text(stream)); },
    async buffer(stream) { return BufferCtor.from(await drainStreamToBytes(stream)); },
    async arrayBuffer(stream) {
      const b = await drainStreamToBytes(stream);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    },
  };
  if (fullAppMode) {
    builtins['stream/consumers'] = streamConsumers;
    builtins['node:stream/consumers'] = streamConsumers;

    const ffiStub = {
      dlopen() { throw new Error('bun:ffi is not available in standalone home-app runtime'); },
      CString: class CString { toString() { return ''; } },
      ptr() { return 0; },
      suffix: process.platform === 'darwin' ? 'dylib' : 'so',
    };
    if (!builtins['bun:ffi']) {
      builtins['bun:ffi'] = ffiStub;
    }

    if (builtins['node:http'] === undefined) {
      builtins['node:http'] = builtins.http = {
        STATUS_CODES: { 200: 'OK', 201: 'Created', 204: 'No Content', 400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 500: 'Internal Server Error' },
      };
    }
    if (builtins['node:https'] === undefined) {
      builtins['node:https'] = builtins.https = builtins['node:http'];
    }
    if (builtins['node:tls'] === undefined) {
      const tlsStub = {
        TLSSocket: class TLSSocket {},
        connect() { throw new Error('node:tls.connect is not available in slim home-app runtime; use fetch()'); },
        createServer() { throw new Error('node:tls.createServer is not available in slim home-app runtime'); },
        createSecureContext() { return {}; },
        rootCertificates: [],
        DEFAULT_MIN_VERSION: 'TLSv1.2',
        DEFAULT_MAX_VERSION: 'TLSv1.3',
      };
      builtins['node:tls'] = builtins.tls = tlsStub;
    }
    if (typeof globalThis.performance === 'undefined') {
      globalThis.performance = { now: () => Date.now() };
    }
    if (globalThis.process && !globalThis.process.stdin) {
      globalThis.process.stdin = {
        isTTY: false,
        on() { return this; },
        once() { return this; },
        off() { return this; },
        removeListener() { return this; },
        resume() { return this; },
        pause() { return this; },
        setRawMode() { return this; },
      };
    }
    if (bunApi && !bunApi.stdout && typeof bunApi.write === 'function') {
      const stdOutHandle = { _std: 1 };
      const stdErrHandle = { _std: 2 };
      const origWrite = bunApi.write.bind(bunApi);
      bunApi.stdout = stdOutHandle;
      bunApi.stderr = stdErrHandle;
      bunApi.write = async (dest, data) => {
        if (dest === stdOutHandle || dest === stdErrHandle) {
          const text = typeof data === 'string'
            ? data
            : new TextDecoder().decode(data instanceof Uint8Array ? data : new Uint8Array(data));
          (dest === stdErrHandle ? globalThis.process.stderr : globalThis.process.stdout).write(text);
          return text.length;
        }
        return origWrite(dest, data);
      };
    }
    if (fs && fs.realpathSync && !fs.realpathSync.native) {
      fs.realpathSync.native = fs.realpathSync;
    }
    if (osMod && typeof osMod.networkInterfaces !== 'function') {
      osMod.networkInterfaces = () => ({});
    }
    if (typeof globalThis.setTimeout === 'function' && typeof globalThis.clearTimeout === 'function') {
      const origST = globalThis.setTimeout;
      const origCT = globalThis.clearTimeout;
      const origSI = globalThis.setInterval;
      const origCI = globalThis.clearInterval;
      globalThis.clearTimeout = (t) => origCT(t && typeof t === 'object' && '_id' in t ? t._id : t);
      globalThis.clearInterval = (t) => origCI(t && typeof t === 'object' && '_id' in t ? t._id : t);
      globalThis.setTimeout = (fn, delay, ...args) => {
        const id = origST(fn, delay, ...args);
        if (id && typeof id === 'object' && typeof id.unref === 'function') return id;
        return { _id: id, [Symbol.toPrimitive]() { return id; }, unref() { return this; }, ref() { return this; } };
      };
      globalThis.setInterval = (fn, delay, ...args) => {
        const id = origSI(fn, delay, ...args);
        if (id && typeof id === 'object' && typeof id.unref === 'function') return id;
        return { _id: id, [Symbol.toPrimitive]() { return id; }, unref() { return this; }, ref() { return this; } };
      };
    }
    if (builtins.bun === undefined) {
      builtins.bun = {
        ...bunApi,
        default: bunApi,
        RedisClient: class RedisClient {
          constructor() { throw new Error('RedisClient is not available in slim home-app runtime'); }
        },
      };
    } else if (!builtins.bun.RedisClient) {
      builtins.bun.RedisClient = class RedisClient {
        constructor() { throw new Error('RedisClient is not available in slim home-app runtime'); }
      };
    }
    const ensureBuiltin = (name, mod) => {
      if (builtins['node:' + name] === undefined && builtins[name] === undefined) {
        builtins['node:' + name] = builtins[name] = mod;
      }
    };
    ensureBuiltin('http2', {
      constants: {},
      connect() { throw new Error('node:http2 is not supported in slim home-app runtime'); },
      createServer() { throw new Error('node:http2 is not supported in slim home-app runtime'); },
    });
    ensureBuiltin('dgram', {
      createSocket() { throw new Error('node:dgram is not supported in slim home-app runtime'); },
    });
    ensureBuiltin('cluster', { isPrimary: true, isMaster: true, isWorker: false, workers: {} });
    ensureBuiltin('buffer', { Buffer: BufferCtor, default: { Buffer: BufferCtor } });
    ensureBuiltin('tty', { isatty: () => false, ReadStream: class {}, WriteStream: class {} });
    ensureBuiltin('readline', (() => {
      const rl = {
        createInterface: () => ({ question: (_q, cb) => cb && cb(''), close() {}, on() { return this; }, once() { return this; } }),
        emitKeypressEvents() {},
        cursorTo() {},
        clearLine() {},
        moveCursor() {},
        clearScreenDown() {},
      };
      return { ...rl, default: rl };
    })());
    if (eventsMod && eventsMod.EventEmitter) {
      class Stream extends eventsMod.EventEmitter {}
      ensureBuiltin('stream', { Stream, Readable: Stream, Writable: Stream, Duplex: Stream, Transform: Stream, PassThrough: Stream, default: Stream });
    }
    ensureBuiltin('stream/promises', { finished: async () => {}, pipeline: async () => {} });
    ensureBuiltin('perf_hooks', { performance: globalThis.performance, default: { performance: globalThis.performance } });
    ensureBuiltin('worker_threads', {
      isMainThread: true,
      parentPort: null,
      workerData: null,
      threadId: 0,
      Worker: class { constructor() { throw new Error('node:worker_threads is not supported in slim home-app runtime'); } },
    });
    ensureBuiltin('diagnostics_channel', (() => {
      const ch = { subscribe() {}, unsubscribe() {}, publish() {}, hasSubscribers: false };
      return {
        channel: () => ch,
        tracingChannel: () => ({
          subscribe() {},
          unsubscribe() {},
          traceSync: (fn, _c, t, ...a) => fn.apply(t, a),
          tracePromise: (fn, _c, t, ...a) => fn.apply(t, a),
        }),
        default: { channel: () => ch },
      };
    })());
    ensureBuiltin('v8', {
      serialize: (v) => BufferCtor.from(JSON.stringify(v)),
      deserialize: (b) => JSON.parse(BufferCtor.from(b).toString('utf8')),
      getHeapStatistics: () => ({}),
    });
    ensureBuiltin('vm', { runInNewContext: () => undefined, runInThisContext: () => undefined, createContext: (x) => x || {} });
    ensureBuiltin('inspector', { url: () => undefined, open() {}, close() {}, Session: class {} });
    // OS-native DNS resolution (dscacheutil on macOS, getent on Linux)
    const netMod = builtins['node:net'] || builtins.net;
    const isIpFn = netMod && typeof netMod.isIP === 'function'
      ? netMod.isIP
      : (s) => (/^(\d{1,3}\.){3}\d{1,3}$/.test(String(s)) ? 4 : String(s).includes(':') ? 6 : 0);
    const osDnsLookup = async (host, opts) => {
      const all = Boolean(opts && typeof opts === 'object' && opts.all);
      const clean = String(host || '').replace(/^\[|\]$/g, '');
      const ipVer = isIpFn(clean);
      if (ipVer) return all ? [{ address: clean, family: ipVer }] : { address: clean, family: ipVer };
      if (clean.toLowerCase() === 'localhost') {
        return all ? [{ address: '127.0.0.1', family: 4 }, { address: '::1', family: 6 }] : { address: '127.0.0.1', family: 4 };
      }
      const records = [];
      const seen = new Set();
      const push = (addr) => {
        const a = String(addr || '').trim();
        const f = isIpFn(a);
        if (f && !seen.has(a)) { seen.add(a); records.push({ address: a, family: f }); }
      };
      if (globalThis.process && globalThis.process.platform === 'darwin') {
        const r = bunApi.spawnSync(['/usr/bin/dscacheutil', '-q', 'host', '-a', 'name', clean], { stdout: 'pipe', stderr: 'pipe' });
        if (r.exitCode === 0) {
          for (const line of r.stdout.toString().split('\n')) {
            const m = /^ipv?[46]?_address:\s*(\S+)/.exec(line.trim());
            if (m) push(m[1]);
          }
        }
      } else {
        const r = bunApi.spawnSync(['getent', 'ahosts', clean], { stdout: 'pipe', stderr: 'pipe' });
        if (r.exitCode === 0) {
          for (const line of r.stdout.toString().split('\n')) push(line.trim().split(/\s+/)[0]);
        }
      }
      if (!records.length) {
        const err = new Error('getaddrinfo ENOTFOUND ' + clean);
        err.code = 'ENOTFOUND';
        throw err;
      }
      return all ? records : records[0];
    };
    const osDnsPromises = {
      lookup: osDnsLookup,
      resolve4: async (h) => (await osDnsLookup(h, { all: true })).filter((r) => r.family === 4).map((r) => r.address),
      resolve6: async (h) => (await osDnsLookup(h, { all: true })).filter((r) => r.family === 6).map((r) => r.address),
    };
    const osDnsMod = {
      lookup(h, o, cb) {
        const fn = typeof o === 'function' ? o : cb;
        const opt = typeof o === 'function' ? {} : o;
        osDnsLookup(h, opt).then(
          (r) => (Array.isArray(r) ? fn(null, r) : fn(null, r.address, r.family)),
          (err) => fn(err),
        );
      },
      promises: osDnsPromises,
      default: { lookup: null, promises: osDnsPromises },
    };
    osDnsMod.default.lookup = osDnsMod.lookup;
    builtins['node:dns'] = builtins.dns = osDnsMod;
    builtins['node:dns/promises'] = builtins['dns/promises'] = osDnsPromises;
    if (typeof globalThis.Home === 'object' && globalThis.Home && typeof globalThis.Home.createRequire !== 'function') {
      globalThis.Home.createRequire = () => homeRequire;
    }
    if (typeof bunApi.password !== 'object' && cryptoMod && typeof cryptoMod.pbkdf2Sync === 'function') {
      const hashSync = (pw) => {
        const salt = cryptoMod.randomBytes(16).toString('base64');
        const dk = cryptoMod.pbkdf2Sync(String(pw), salt, 100000, 32, 'sha256').toString('base64');
        return `$pbkdf2-sha256$i=100000$${salt}$${dk}`;
      };
      const verifySync = (pw, encoded) => {
        const parts = String(encoded).split('$');
        if (parts[1] !== 'pbkdf2-sha256' || parts.length !== 5) return false;
        const iters = Number(parts[2].slice(2)) || 100000;
        const dk = cryptoMod.pbkdf2Sync(String(pw), parts[3], iters, 32, 'sha256');
        const exp = BufferCtor.from(parts[4], 'base64');
        return dk.length === exp.length && cryptoMod.timingSafeEqual(dk, exp);
      };
      bunApi.password = {
        hashSync,
        verifySync,
        async hash(pw, opts) { return hashSync(pw, opts); },
        async verify(pw, h) { return verifySync(pw, h); },
      };
    }
    if (!Array.isArray(bunApi.embeddedFiles)) {
      bunApi.embeddedFiles = [];
    }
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
    if (typeof globalThis.Intl === 'undefined') {
      const MONTHS_EN = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
      const MONTHS_ES = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];
      const pad2 = n => String(n).padStart(2, '0');
      function DateTimeFormat(locale, opts) {
        if (!(this instanceof DateTimeFormat)) return new DateTimeFormat(locale, opts);
        const o = opts && typeof opts === 'object' ? { ...opts } : {};
        this._locale = Array.isArray(locale) ? (locale[0] || 'en-US') : (locale || 'en-US');
        this._opts = o;
        this._tz = o.timeZone || (process.env && process.env.TZ) || 'UTC';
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
          return isEs ? `${day} ${names[mi]}` : `${names[mi]} ${day}`;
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
  }

  function homeRequire(specifier) {
    const key = String(specifier || '');
    if (Object.prototype.hasOwnProperty.call(builtins, key)) return builtins[key];
    if (key.startsWith('node:')) {
      const bare = key.slice(5);
      if (Object.prototype.hasOwnProperty.call(builtins, bare)) return builtins[bare];
    } else {
      const prefixed = 'node:' + key;
      if (Object.prototype.hasOwnProperty.call(builtins, prefixed)) return builtins[prefixed];
    }
    throw new Error(`Cannot find builtin module '${key}'`);
  }

  globalThis.__home_require = homeRequire;
  globalThis.__zigjs_require = homeRequire;
  if (typeof globalThis.require !== 'function') {
    globalThis.require = homeRequire;
  }
})();
