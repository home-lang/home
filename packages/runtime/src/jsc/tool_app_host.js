// Home Application Runtime Host Layer (for `home-app` and `home-tool`).
// Augments `globalThis.__home_tool_builtins` and `globalThis.Bun` / `Home`
// with concurrent HTTP/1.1 serving, non-blocking native TLS fetch, streaming
// async subprocess pipes, zero-copy POSIX file I/O, and POSIX signal dispatch.
(function () {
  'use strict';

  const httpServe = globalThis.__home_app_http_serve;
  const httpServeRaw = globalThis.__home_app_http_serve_raw;
  const httpServeUnix = globalThis.__home_app_http_serve_unix;
  const httpFinish = globalThis.__home_app_http_finish;
  const httpFinishRaw = globalThis.__home_app_http_finish_raw;
  const httpStreamStart = globalThis.__home_app_http_stream_start;
  const httpStreamChunk = globalThis.__home_app_http_stream_chunk;
  const httpStreamEnd = globalThis.__home_app_http_stream_end;
  const httpStreamOpen = globalThis.__home_app_http_stream_open;
  const httpDetach = globalThis.__home_app_http_detach;
  const httpStop = globalThis.__home_app_http_stop;
  const tcpListenOpen = globalThis.__home_app_listen_open;
  const tcpListenClose = globalThis.__home_app_listen_close;
  const fetchStart = globalThis.__home_app_fetch_start;
  const fetchPoll = globalThis.__home_app_fetch_poll;
  const fetchCancel = globalThis.__home_app_fetch_cancel;
  const spawnAsyncNative = globalThis.__home_app_spawn_async;
  const spawnDetachedNative = globalThis.__home_app_spawn_detached;
  const waitpidNative = globalThis.__home_app_waitpid;
  const killNative = globalThis.__home_app_kill;
  const fdReadInto = globalThis.__home_app_fd_read_into;
  const fdWriteFrom = globalThis.__home_app_fd_write_from;
  const fdClose = globalThis.__home_app_fd_close;
  const registerPipeFdNative = globalThis.__home_app_register_pipe_fd;
  const unregisterPipeFdNative = globalThis.__home_app_unregister_pipe_fd;
  const ptySetRawModeNative = globalThis.__home_tool_pty_set_raw_mode;
  const takeSignals = globalThis.__home_app_take_signals;
  const setSignalMask = globalThis.__home_app_set_signal_mask;
  const tzLocalNameNative = globalThis.__home_app_tz_local_name;
  const tzPartsNative = globalThis.__home_app_tz_parts;
  const iconvDecodeNative = globalThis.__home_app_iconv_decode;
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
  const processExecve = globalThis.__home_app_process_execve;
  const bufIndexOfNative = globalThis.__home_app_buf_index_of;
  const bufToStringNative = globalThis.__home_app_buf_to_string;
  const bufFromStringNative = globalThis.__home_app_buf_from_string;
  const setBufProtoNative = globalThis.__home_app_set_buf_proto;
  const bufAllocPooledNative = globalThis.__home_app_buf_alloc_pooled;
  const gcRequestNative = globalThis.__home_app_gc;
  const setEventTick = globalThis.__home_app_set_event_tick;
  const quiesceTestLoop = globalThis.__home_app_quiesce_test_loop;
  const fullAppMode = Boolean(globalThis.__home_app_full_mode);

  const internalNames = [
    '__home_app_http_serve', '__home_app_http_serve_raw', '__home_app_http_serve_unix', '__home_app_http_finish', '__home_app_http_finish_raw', '__home_app_http_stream_start',
    '__home_app_http_stream_chunk', '__home_app_http_stream_end', '__home_app_http_stream_open',
    '__home_app_http_detach', '__home_app_http_stop', '__home_app_listen_open', '__home_app_listen_close',
    '__home_app_fetch_start', '__home_app_fetch_poll', '__home_app_fetch_cancel',
    '__home_app_spawn_async', '__home_app_spawn_detached', '__home_app_waitpid', '__home_app_kill',
    '__home_app_fd_read_into', '__home_app_fd_write_from', '__home_app_fd_close',
    '__home_app_register_pipe_fd', '__home_app_unregister_pipe_fd', '__home_app_take_signals', '__home_app_set_signal_mask',
    '__home_app_tz_local_name', '__home_app_tz_parts', '__home_app_iconv_decode',
    '__home_app_fs_read_into', '__home_app_fs_write_from', '__home_app_fs_opendir_check',
    '__home_app_fs_statfs', '__home_app_fs_rmdir', '__home_app_fs_truncate',
    '__home_app_fs_symlink', '__home_app_fs_readlink', '__home_app_fs_link', '__home_app_fs_utimes',
    '__home_app_fs_fd_open', '__home_app_fs_fd_pread', '__home_app_fs_fd_pwrite',
    '__home_app_fs_fd_fstat', '__home_app_fs_fd_fsync', '__home_app_fs_fd_ftruncate',
    '__home_app_os_loadavg', '__home_app_os_sysinfo', '__home_app_os_network_interfaces',
    '__home_app_process_ppid', '__home_app_process_exec_path', '__home_app_process_execve', '__home_app_buf_index_of',
    '__home_app_buf_to_string', '__home_app_buf_from_string', '__home_app_set_buf_proto', '__home_app_buf_alloc_pooled',
    '__home_app_gc', '__home_app_set_event_tick', '__home_app_quiesce_test_loop', '__home_app_full_mode',
  ];
  for (let i = 0; i < internalNames.length; i++) {
    try { delete globalThis[internalNames[i]]; } catch {}
  }
  if (typeof quiesceTestLoop === 'function' && typeof globalThis.__home_tool_run_bun_tests === 'function') {
    globalThis.__home_tool_quiesce_test_loop = quiesceTestLoop;
  }
  if (typeof httpServeRaw === 'function' && typeof httpFinishRaw === 'function') {
    globalThis.__home_app_http_raw = { serve: httpServeRaw, finish: httpFinishRaw, stop: httpStop };
  }

  const builtins = globalThis.__home_tool_builtins || {};
  if (typeof iconvDecodeNative === 'function') {
    builtins._iconvDecode = iconvDecodeNative;
  }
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
  let encoder = null;
  let decoder = null;

  function encodeUtf8(str) {
    if (typeof bufFromStringNative === 'function') return bufFromStringNative(String(str), 0);
    if (!encoder && typeof TextEncoder === 'function') encoder = new TextEncoder();
    if (encoder) return encoder.encode(str);
    return BufferCtor.from(str, 'utf8');
  }
  function decodeUtf8(bytes) {
    if (!bytes || bytes.byteLength === 0) return '';
    if (typeof bufToStringNative === 'function') {
      const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
      return bufToStringNative(view, 0, view.byteLength, 0);
    }
    if (!decoder && typeof TextDecoder === 'function') decoder = new TextDecoder('utf-8');
    if (decoder) return decoder.decode(bytes);
    return BufferCtor.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('utf8');
  }
  function decodeUtf8StripBom(bytes) {
    if (!bytes || bytes.byteLength === 0) return '';
    let view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    if (view.byteLength >= 3 && view[0] === 0xef && view[1] === 0xbb && view[2] === 0xbf) {
      view = view.subarray(3);
    }
    return decodeUtf8(view);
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

  const APP_ERRNO_NUM = (globalThis.process && globalThis.process.platform === 'linux') ? {
    EPERM: -1, ENOENT: -2, ESRCH: -3, EINTR: -4, EIO: -5, ENXIO: -6, EBADF: -9,
    EAGAIN: -11, ENOMEM: -12, EACCES: -13, EFAULT: -14, EBUSY: -16, EEXIST: -17,
    EXDEV: -18, ENODEV: -19, ENOTDIR: -20, EISDIR: -21, EINVAL: -22, ENFILE: -23,
    EMFILE: -24, ENOTTY: -25, EFBIG: -27, ENOSPC: -28, ESPIPE: -29, EROFS: -30,
    EMLINK: -31, EPIPE: -32, ENAMETOOLONG: -36, ENOSYS: -38, ENOTEMPTY: -39, ELOOP: -40,
  } : {
    EPERM: -1, ENOENT: -2, ESRCH: -3, EINTR: -4, EIO: -5, ENXIO: -6, EBADF: -9,
    ENOMEM: -12, EACCES: -13, EFAULT: -14, EBUSY: -16, EEXIST: -17, EXDEV: -18,
    ENODEV: -19, ENOTDIR: -20, EISDIR: -21, EINVAL: -22, ENFILE: -23, EMFILE: -24,
    ENOTTY: -25, EFBIG: -27, ENOSPC: -28, ESPIPE: -29, EROFS: -30, EMLINK: -31,
    EPIPE: -32, EAGAIN: -35, ELOOP: -62, ENAMETOOLONG: -63, ENOTEMPTY: -66, ENOSYS: -78,
  };
  function makeErrnoError(code, syscall, targetPath, msg) {
    const desc = APP_ERRNO_DESC[code];
    const defaultMsg = desc
      ? `${code}: ${desc}, ${syscall}${targetPath ? ` '${targetPath}'` : ''}`
      : `${code}: ${syscall}${targetPath ? ` '${targetPath}'` : ''}`;
    const err = new Error(msg || defaultMsg);
    err.code = code;
    if (APP_ERRNO_NUM[code] !== undefined) err.errno = APP_ERRNO_NUM[code];
    err.syscall = syscall;
    if (targetPath !== undefined) err.path = targetPath;
    return err;
  }

  // `result` is what the native positional read returned instead of a byte
  // count: an errno name, or a negative number for bad arguments.
  function makeReadError(result, targetPath) {
    const code = typeof result === 'string' ? result : 'EIO';
    return makeErrnoError(code, code === 'EISDIR' || code === 'EIO' ? 'read' : 'open', targetPath);
  }

  function mimeForPath(p) {
    const idx = String(p || '').lastIndexOf('.');
    const ext = idx >= 0 ? p.slice(idx + 1).toLowerCase() : '';
    switch (ext) {
      case 'html': case 'htm': return 'text/html; charset=utf-8';
      case 'js': case 'mjs': case 'cjs': case 'jsx': case 'ts': case 'tsx': case 'mts': case 'cts': return 'text/javascript;charset=utf-8';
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
    if (val instanceof ArrayBuffer) return new Uint8Array(val);
    if (typeof val === 'string') return encodeUtf8(val);
    return encodeUtf8(String(val));
  }

  // -------------------------------------------------------------------------
  // Full Node Buffer encodings (ascii, latin1, binary, utf16le, ucs2) in fullAppMode
  // -------------------------------------------------------------------------

  if (fullAppMode && BufferCtor && BufferCtor !== Uint8Array) {
    const origFrom = BufferCtor.from.bind(BufferCtor);
    const origAllocUnsafe = typeof BufferCtor.allocUnsafe === 'function' ? BufferCtor.allocUnsafe.bind(BufferCtor) : null;
    const origByteLength = BufferCtor.byteLength.bind(BufferCtor);
    const origToString = BufferCtor.prototype.toString;
    const origWrite = BufferCtor.prototype.write;
    const origIndexOf = BufferCtor.prototype.indexOf;

    if (typeof setBufProtoNative === 'function') {
      setBufProtoNative(BufferCtor.prototype);
    }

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

    BufferCtor.from = function from(value, encodingOrOffset, length) {
      if (typeof value === 'string') {
        const code = encToCode(encodingOrOffset, true);
        if (code >= 0) return bufFromStringNative(value, code, true);
      }
      return origFrom(value, encodingOrOffset, length);
    };

    if (origAllocUnsafe && typeof bufAllocPooledNative === 'function') {
      BufferCtor.allocUnsafe = function allocUnsafe(size, alignment) {
        if (alignment === undefined && typeof size === 'number' && Number.isInteger(size) && size >= 0) {
          const ps = typeof BufferCtor.poolSize === 'number' ? BufferCtor.poolSize : 8192;
          if (size < (ps >>> 1)) {
            return bufAllocPooledNative(size);
          }
        }
        return origAllocUnsafe(size, alignment);
      };
    }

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
        let n = Math.min(bytes.byteLength, maxLen);
        if (code === 0 && n < bytes.byteLength) {
          while (n > 0 && (bytes[n] & 0xc0) === 0x80) --n;
        } else if (code === 6) {
          n &= ~1;
        }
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
      } else if (value instanceof Uint8Array) {
        needle = value;
      } else {
        return origIndexOf.call(haystack, value, byteOffset, enc);
      }
      let pos = byteOffset === undefined ? (reverse ? haystack.byteLength : 0) : +byteOffset;
      if (Number.isNaN(pos)) pos = reverse ? haystack.byteLength : 0;
      pos = Math.trunc(pos);
      if (pos < 0) pos += haystack.byteLength;
      if (needle.byteLength === 0) {
        if (pos < 0) return 0;
        return Math.min(pos, haystack.byteLength);
      }
      if (reverse) {
        if (pos < 0) return -1;
        if (pos > haystack.byteLength - needle.byteLength) pos = haystack.byteLength - needle.byteLength;
        if (pos < 0) return -1;
      } else {
        if (pos < 0) pos = 0;
        if (pos > haystack.byteLength - needle.byteLength) return -1;
      }
      return bufIndexOfNative(haystack, needle, pos, reverse);
    }

    const bufSearchMethods = {
      indexOf(value, byteOffset, enc) {
        return fastBufSearch(this, value, byteOffset, enc, false);
      },
      lastIndexOf(value, byteOffset, enc) {
        return fastBufSearch(this, value, byteOffset, enc, true);
      },
      includes(value, byteOffset, enc) {
        return fastBufSearch(this, value, byteOffset, enc, false) !== -1;
      },
    };
    BufferCtor.prototype.indexOf = bufSearchMethods.indexOf;
    BufferCtor.prototype.lastIndexOf = bufSearchMethods.lastIndexOf;
    BufferCtor.prototype.includes = bufSearchMethods.includes;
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
        const resolvedReason = reason !== undefined
          ? reason
          : new globalThis.DOMException('The operation was aborted.', 'AbortError');
        const toDispatch = [];
        const markQueue = [this];
        while (markQueue.length > 0) {
          const cur = markQueue.shift();
          if (!cur || cur.aborted) continue;
          cur.aborted = true;
          cur.reason = resolvedReason;
          toDispatch.push(cur);
          if (cur._dependentSignals && cur._dependentSignals.size > 0) {
            for (const dep of cur._dependentSignals) {
              if (dep && !dep.aborted) markQueue.push(dep);
            }
            cur._dependentSignals.clear();
          }
        }
        for (let i = 0; i < toDispatch.length; i++) {
          const sig = toDispatch[i];
          const ev = { type: 'abort', target: sig };
          if (typeof sig.onabort === 'function') {
            try { sig.onabort(ev); } catch {}
          }
          sig.emit('abort', ev);
        }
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
      const sep = k === 'cookie' ? '; ' : ', ';
      this._map.set(k, ex === undefined ? v : ex + sep + v);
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
    toJSON() {
      const out = {};
      this._map.forEach((v, k) => { out[k] = v; });
      if (this._cookies.length > 0) out['set-cookie'] = this._cookies.slice();
      return out;
    }
  }
  if (typeof globalThis.Headers !== 'function') {
    globalThis.Headers = HomeHeaders;
  } else if (globalThis.Headers.prototype && typeof globalThis.Headers.prototype.append === 'function' && !globalThis.Headers.prototype.__homeCookieAppendWrapped) {
    const OrigHeaders = globalThis.Headers;
    const origAppend = OrigHeaders.prototype.append;
    OrigHeaders.prototype.append = function append(name, value) {
      if (String(name).toLowerCase() === 'cookie' && this.has('cookie')) {
        this.set('cookie', this.get('cookie') + '; ' + String(value));
        return;
      }
      return origAppend.call(this, name, value);
    };
    Object.defineProperty(OrigHeaders.prototype, '__homeCookieAppendWrapped', { value: true, configurable: true });
    if (typeof OrigHeaders.prototype.toJSON !== 'function') {
      Object.defineProperty(OrigHeaders.prototype, 'toJSON', {
        value: function toJSON() {
          const out = {};
          this.forEach((v, k) => {
            const lk = String(k).toLowerCase();
            if (lk === 'set-cookie') return;
            out[lk] = v;
          });
          if (typeof this.getSetCookie === 'function') {
            const sc = this.getSetCookie();
            if (sc && sc.length > 0) out['set-cookie'] = sc;
          }
          return out;
        },
        writable: true,
        enumerable: false,
        configurable: true,
      });
    }
    const WrappedHeaders = function Headers(init) {
      if (!new.target) throw new TypeError("Class constructor Headers cannot be invoked without 'new'");
      if (Array.isArray(init)) {
        let cookieCount = 0;
        for (let i = 0; i < init.length; i++) {
          if (Array.isArray(init[i]) && init[i].length >= 2 && String(init[i][0]).toLowerCase() === 'cookie') {
            cookieCount++;
          }
        }
        if (cookieCount > 1) {
          const inst = new OrigHeaders();
          for (let i = 0; i < init.length; i++) {
            const pair = init[i];
            if (!Array.isArray(pair) || pair.length !== 2) return new OrigHeaders(init);
            inst.append(pair[0], pair[1]);
          }
          if (new.target !== WrappedHeaders && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
            Object.setPrototypeOf(inst, new.target.prototype);
          }
          return inst;
        }
      }
      const inst = init === undefined ? new OrigHeaders() : new OrigHeaders(init);
      if (new.target !== WrappedHeaders && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
        Object.setPrototypeOf(inst, new.target.prototype);
      }
      return inst;
    };
    WrappedHeaders.prototype = OrigHeaders.prototype;
    Object.defineProperty(WrappedHeaders.prototype, 'constructor', { value: WrappedHeaders, writable: true, enumerable: false, configurable: true });
    Object.setPrototypeOf(WrappedHeaders, OrigHeaders);
    globalThis.Headers = WrappedHeaders;
  }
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

  function makeByteStream(bytes) {
    let consumed = false;
    const data = bytes && bytes.byteLength > 0 ? bytes : null;
    const stream = {
      locked: false,
      getReader() {
        if (stream.locked) throw new TypeError('ReadableStream is locked');
        stream.locked = true;
        let resolveClosed;
        const closedPromise = new Promise((r) => { resolveClosed = r; });
        return {
          closed: closedPromise,
          async read() {
            if (consumed || !data) {
              consumed = true;
              resolveClosed();
              return { done: true, value: undefined };
            }
            consumed = true;
            return { done: false, value: data };
          },
          async cancel() {
            consumed = true;
            stream.locked = false;
            resolveClosed();
          },
          releaseLock() { stream.locked = false; },
        };
      },
      tee() {
        if (stream.locked) throw new TypeError('ReadableStream is locked');
        consumed = true;
        return [makeByteStream(data ? data.slice() : null), makeByteStream(data ? data.slice() : null)];
      },
      async cancel() { consumed = true; },
      pipeThrough(transform) { return pipeThroughStream(stream, transform); },
      [Symbol.asyncIterator]() {
        const reader = stream.getReader();
        return {
          next: () => reader.read(),
          return: () => reader.cancel().then(() => ({ value: undefined, done: true })),
        };
      },
    };
    return stream;
  }

  function makeFileBackingStream(filePath, deleteOnFinish) {
    let offset = 0;
    let done = false;
    let failure = null;
    const chunkSize = 64 * 1024;
    function cleanup() {
      if (deleteOnFinish && filePath) {
        deleteOnFinish = false;
        try { fs.unlinkSync(filePath); } catch {}
      }
    }
    const stream = {
      locked: false,
      getReader() {
        stream.locked = true;
        return {
          async read() {
            if (failure !== null) throw failure;
            if (done) return { done: true, value: undefined };
            const buf = new Uint8Array(chunkSize);
            const n = fsReadInto(filePath, offset, buf, 0, chunkSize);
            // The native read reports a failure as an errno name. Without this
            // a missing file streamed empty chunks forever.
            if (typeof n === 'string' || n < 0) {
              failure = makeReadError(n, filePath);
              cleanup();
              throw failure;
            }
            if (n === 0) {
              done = true;
              cleanup();
              return { done: true, value: undefined };
            }
            offset += n;
            return { done: false, value: n === chunkSize ? buf : buf.subarray(0, n) };
          },
          async cancel() { done = true; cleanup(); },
          releaseLock() { stream.locked = false; },
        };
      },
      async cancel() { done = true; cleanup(); },
      pipeThrough(transform) { return pipeThroughStream(stream, transform); },
      [Symbol.asyncIterator]() {
        const reader = stream.getReader();
        return { next: () => reader.read() };
      },
    };
    return stream;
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

  function isBlobLike(v) {
    return Boolean(v && typeof v === 'object' && (
      (typeof globalThis.Blob === 'function' && v instanceof globalThis.Blob) ||
      v._bytes instanceof Uint8Array ||
      (typeof v.arrayBuffer === 'function' && typeof v.size === 'number' && !isFormDataObj(v))
    ));
  }

  function makeFormDataBoundary() {
    let hex = '';
    for (let i = 0; i < 32; i++) hex += ((Math.random() * 16) | 0).toString(16);
    return '----WebKitFormBoundary' + hex;
  }

  function escapeMultipartParam(s) {
    return String(s).replace(/\r/g, '%0D').replace(/\n/g, '%0A').replace(/"/g, '%22');
  }

  function snapshotFormDataEntries(fd) {
    const entries = [];
    for (const [k, v] of fd.entries()) entries.push([k, v]);
    return entries;
  }

  async function serializeFormDataEntriesAsync(entries, boundary) {
    const b = boundary || makeFormDataBoundary();
    const chunks = [];
    for (let i = 0; i < entries.length; i++) {
      const [k, v] = entries[i];
      const safeName = escapeMultipartParam(k);
      if (v && typeof v === 'object' && (v._bytes instanceof Uint8Array || typeof v.arrayBuffer === 'function')) {
        const fname = escapeMultipartParam(v.name || 'blob');
        const ctype = v.type || 'application/octet-stream';
        const data = v._bytes instanceof Uint8Array ? v._bytes : new Uint8Array(await v.arrayBuffer());
        chunks.push(encodeUtf8(`--${b}\r\nContent-Disposition: form-data; name="${safeName}"; filename="${fname}"\r\nContent-Type: ${ctype}\r\n\r\n`));
        chunks.push(data);
        chunks.push(encodeUtf8('\r\n'));
      } else {
        chunks.push(encodeUtf8(`--${b}\r\nContent-Disposition: form-data; name="${safeName}"\r\n\r\n${String(v)}\r\n`));
      }
    }
    chunks.push(encodeUtf8(`--${b}--\r\n`));
    return { bytes: concatUint8(chunks), contentType: `multipart/form-data; boundary=${b}` };
  }

  async function serializeFormDataAsync(fd, boundary) {
    return serializeFormDataEntriesAsync(snapshotFormDataEntries(fd), boundary);
  }

  function makeAsyncBytesStream(produceBytes) {
    return new globalThis.ReadableStream({
      async start(controller) {
        try {
          const bytes = await produceBytes();
          if (bytes && bytes.byteLength > 0) controller.enqueue(bytes);
          controller.close();
        } catch (err) {
          controller.error(err);
        }
      },
    });
  }

  function extractMultipartBoundary(ct) {
    const m = /(?:^|;)\s*boundary\s*=\s*/i.exec(ct);
    if (!m) return null;
    const rest = ct.slice(m.index + m[0].length);
    if (rest.length === 0) return null;
    if (rest.charCodeAt(0) === 34) {
      const endQuote = rest.indexOf('"', 1);
      if (endQuote <= 1) return null;
      return rest.slice(1, endQuote);
    }
    let end = rest.search(/[;\s]/);
    if (end === -1) end = rest.length;
    const token = rest.slice(0, end);
    if (!token || token.includes('"')) return null;
    return token;
  }

  function parseFormDataBytes(bytes, contentType) {
    const fd = new globalThis.FormData();
    const ct = String(contentType || '');
    const ctLower = ct.toLowerCase();
    if (ctLower.includes('application/x-www-form-urlencoded')) {
      const params = new URLSearchParams(decodeUtf8StripBom(bytes));
      for (const [k, v] of params.entries()) fd.append(k, v);
      return fd;
    }
    if (!ctLower.includes('multipart/form-data')) {
      throw new TypeError(`Invalid FormData Content-Type: ${ct || '(empty)'}`);
    }
    const boundary = extractMultipartBoundary(ct);
    if (!boundary) {
      throw new TypeError('Invalid multipart/form-data boundary');
    }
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
      async text() { return decodeUtf8StripBom(this._bytes); }
      async json() { return JSON.parse(await this.text()); }
      async formData() { return parseFormDataBytes(this._bytes, this.type || 'application/x-www-form-urlencoded'); }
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

  const requestState = new WeakMap();
  function getReqState(req) {
    const s = requestState.get(req);
    if (!s) throw new TypeError('Invalid Request receiver');
    return s;
  }

  class Request {
    constructor(input, init) {
      const s = {
        url: '',
        method: 'GET',
        headers: null,
        signal: null,
        bodyUsed: false,
        bodyBytes: null,
        bodyStream: null,
        bodyFormData: null,
        bodyBlob: null,
      };
      requestState.set(this, s);
      const assignBody = (body) => {
        if (body === null || body === undefined) {
          return;
        }
        if (isFormDataObj(body)) {
          const boundary = makeFormDataBoundary();
          s.bodyFormData = { entries: snapshotFormDataEntries(body), boundary };
          if (!s.headers.has('content-type')) s.headers.set('content-type', `multipart/form-data; boundary=${boundary}`);
        } else if (isBlobLike(body)) {
          if (body._bytes instanceof Uint8Array) {
            s.bodyBytes = body._bytes;
          } else {
            s.bodyBlob = body;
          }
          if (!s.headers.has('content-type') && body.type) s.headers.set('content-type', body.type);
        } else if (typeof URLSearchParams === 'function' && body instanceof URLSearchParams) {
          s.bodyBytes = encodeUtf8(body.toString());
          if (!s.headers.has('content-type')) s.headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
        } else if (typeof body === 'object' && (typeof body.getReader === 'function' || typeof body[Symbol.asyncIterator] === 'function')) {
          s.bodyStream = body;
        } else {
          s.bodyBytes = toUint8(body);
        }
      };
      if (input instanceof Request) {
        const is = getReqState(input);
        s.url = is.url;
        s.method = (init && init.method ? String(init.method) : is.method).toUpperCase();
        s.headers = new HeadersCtor((init && init.headers) || is.headers);
        if (init && init.body !== undefined) {
          assignBody(init.body);
        } else {
          s.bodyBytes = is.bodyBytes;
          s.bodyStream = is.bodyStream || null;
          s.bodyFormData = is.bodyFormData ? { entries: is.bodyFormData.entries.slice(), boundary: is.bodyFormData.boundary } : null;
          s.bodyBlob = is.bodyBlob || null;
        }
        s.signal = (init && init.signal) || is.signal || (typeof globalThis.AbortController === 'function' ? new globalThis.AbortController().signal : null);
      } else {
        s.url = typeof input === 'string' ? input : (input && input.href ? String(input.href) : String(input));
        s.method = (init && init.method ? String(init.method) : 'GET').toUpperCase();
        s.headers = new HeadersCtor(init && init.headers);
        if (init && init.body !== undefined && init.body !== null) {
          assignBody(init.body);
        }
        s.signal = (init && init.signal) || (typeof globalThis.AbortController === 'function' ? new globalThis.AbortController().signal : null);
      }
    }
    get url() { return getReqState(this).url; }
    get method() { return getReqState(this).method; }
    get headers() { return getReqState(this).headers; }
    get signal() { return getReqState(this).signal; }
    get bodyUsed() { return getReqState(this).bodyUsed; }
    get body() {
      const s = getReqState(this);
      if (s.bodyStream) return s.bodyStream;
      if (s.bodyFormData) {
        const fdInfo = s.bodyFormData;
        s.bodyStream = makeAsyncBytesStream(async () => (await serializeFormDataEntriesAsync(fdInfo.entries, fdInfo.boundary)).bytes);
        return s.bodyStream;
      }
      if (s.bodyBlob) {
        const blob = s.bodyBlob;
        s.bodyStream = makeAsyncBytesStream(async () => new Uint8Array(await blob.arrayBuffer()));
        return s.bodyStream;
      }
      if (s.bodyBytes) {
        s.bodyStream = makeByteStream(s.bodyBytes);
        return s.bodyStream;
      }
      return null;
    }
    async _consumeBytes() {
      const s = getReqState(this);
      if (s.bodyUsed) throw new TypeError('Body already used');
      s.bodyUsed = true;
      if (s.bodyStream) return drainStreamToBytes(s.bodyStream);
      if (s.bodyFormData) {
        return (await serializeFormDataEntriesAsync(s.bodyFormData.entries, s.bodyFormData.boundary)).bytes;
      }
      if (s.bodyBlob) {
        return new Uint8Array(await s.bodyBlob.arrayBuffer());
      }
      return (s.bodyBytes || new Uint8Array(0)).slice();
    }
    async arrayBuffer() {
      const b = await this._consumeBytes();
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }
    async bytes() { return this._consumeBytes(); }
    async text() { return decodeUtf8StripBom(await this._consumeBytes()); }
    async json() { return JSON.parse(await this.text()); }
    async blob() { return new globalThis.Blob([await this.bytes()], { type: this.headers.get('content-type') || '' }); }
    async formData() { return parseFormDataBytes(await this.bytes(), this.headers.get('content-type') || ''); }
    clone() {
      const s = getReqState(this);
      if (s.bodyUsed) throw new TypeError('Request body has already been used');
      if (s.bodyStream) {
        const [b1, b2] = teeStream(s.bodyStream);
        s.bodyStream = b1;
        return new Request(s.url, {
          method: s.method,
          headers: s.headers,
          body: b2,
          signal: s.signal,
        });
      }
      const r = new Request(s.url, {
        method: s.method,
        headers: s.headers,
        body: s.bodyBytes ? s.bodyBytes.slice() : null,
        signal: s.signal,
      });
      const rs = getReqState(r);
      if (s.bodyFormData) {
        rs.bodyFormData = { entries: s.bodyFormData.entries.slice(), boundary: s.bodyFormData.boundary };
      }
      if (s.bodyBlob) {
        rs.bodyBlob = s.bodyBlob;
      }
      return r;
    }
  }
  const HomeRequest = Request;
  // Always install Request so FormData, native Blob/File, and ReadableStream bodies work seamlessly
  globalThis.Request = Request;

  const responseState = new WeakMap();
  function getRespState(resp) {
    const s = responseState.get(resp);
    if (!s) throw new TypeError('Invalid Response receiver');
    return s;
  }

  class Response {
    constructor(body, init) {
      const opts = init || {};
      const s = {
        status: opts.status !== undefined ? Number(opts.status) : 200,
        statusText: opts.statusText !== undefined ? String(opts.statusText) : '',
        headers: new HeadersCtor(opts.headers),
        url: opts.url || '',
        redirected: Boolean(opts.redirected),
        type: 'default',
        bodyUsed: false,
        homeFilePath: null,
        bodyFileTemp: null,
        bodyStream: null,
        bodyBytes: null,
        bodyFormData: null,
        bodyBlob: null,
        implicitContentType: '',
      };
      responseState.set(this, s);

      if (body === null || body === undefined) {
        s.bodyBytes = new Uint8Array(0);
      } else if (typeof body === 'object' && typeof body.__homeFilePath === 'string') {
        s.homeFilePath = body.__homeFilePath;
        if (!s.headers.has('content-type') && body.type) s.headers.set('content-type', body.type);
      } else if (isFormDataObj(body)) {
        const boundary = makeFormDataBoundary();
        s.bodyFormData = { entries: snapshotFormDataEntries(body), boundary };
        if (!s.headers.has('content-type')) s.headers.set('content-type', `multipart/form-data; boundary=${boundary}`);
      } else if (typeof body === 'object' && (typeof body.getReader === 'function' || typeof body[Symbol.asyncIterator] === 'function')) {
        s.bodyStream = body;
      } else if (typeof body === 'string') {
        s.bodyBytes = encodeUtf8(body);
        s.implicitContentType = 'text/plain;charset=utf-8';
      } else if (body instanceof Uint8Array) {
        s.bodyBytes = body;
        s.implicitContentType = 'application/octet-stream';
      } else if (ArrayBuffer.isView(body)) {
        s.bodyBytes = new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
        s.implicitContentType = 'application/octet-stream';
      } else if (body instanceof ArrayBuffer) {
        s.bodyBytes = new Uint8Array(body);
        s.implicitContentType = 'application/octet-stream';
      } else if (isBlobLike(body)) {
        if (body._bytes instanceof Uint8Array) {
          s.bodyBytes = body._bytes;
        } else {
          s.bodyBlob = body;
        }
        if (!s.headers.has('content-type') && body.type) s.headers.set('content-type', body.type);
        else if (!body.type) s.implicitContentType = 'text/plain;charset=utf-8';
      } else if (typeof URLSearchParams === 'function' && body instanceof URLSearchParams) {
        s.bodyBytes = encodeUtf8(body.toString());
        if (!s.headers.has('content-type')) s.headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
      } else {
        s.bodyBytes = encodeUtf8(String(body));
        s.implicitContentType = 'text/plain;charset=utf-8';
      }
    }
    get status() { return getRespState(this).status; }
    get statusText() { return getRespState(this).statusText; }
    get headers() { return getRespState(this).headers; }
    get url() { return getRespState(this).url; }
    get redirected() { return getRespState(this).redirected; }
    get type() { return getRespState(this).type; }
    get bodyUsed() { return getRespState(this).bodyUsed; }
    get ok() { const st = getRespState(this).status; return st >= 200 && st < 300; }
    get body() {
      const s = getRespState(this);
      if (s.bodyStream) return s.bodyStream;
      if (s.bodyFormData) {
        const fdInfo = s.bodyFormData;
        s.bodyStream = makeAsyncBytesStream(async () => (await serializeFormDataEntriesAsync(fdInfo.entries, fdInfo.boundary)).bytes);
        return s.bodyStream;
      }
      if (s.bodyBlob) {
        const blob = s.bodyBlob;
        s.bodyStream = makeAsyncBytesStream(async () => new Uint8Array(await blob.arrayBuffer()));
        return s.bodyStream;
      }
      if (s.bodyFileTemp) {
        s.bodyStream = makeFileBackingStream(s.bodyFileTemp, true);
        return s.bodyStream;
      }
      if (s.homeFilePath) {
        s.bodyStream = makeFileBackingStream(s.homeFilePath, false);
        return s.bodyStream;
      }
      return makeByteStream(s.bodyBytes);
    }
    async _consumeBytes() {
      const s = getRespState(this);
      if (s.bodyUsed) throw new TypeError('Body already used');
      s.bodyUsed = true;
      if (s.bodyStream) return drainStreamToBytes(s.bodyStream);
      if (s.bodyFormData) {
        return (await serializeFormDataEntriesAsync(s.bodyFormData.entries, s.bodyFormData.boundary)).bytes;
      }
      if (s.bodyBlob) {
        return new Uint8Array(await s.bodyBlob.arrayBuffer());
      }
      if (s.bodyFileTemp) {
        const fp = s.bodyFileTemp;
        s.bodyFileTemp = null;
        try {
          return readFileZeroCopy(fp);
        } finally {
          try { fs.unlinkSync(fp); } catch {}
        }
      }
      if (s.homeFilePath) return readFileZeroCopy(s.homeFilePath);
      return s.bodyBytes || new Uint8Array(0);
    }
    async bytes() { return this._consumeBytes(); }
    async arrayBuffer() {
      const b = await this._consumeBytes();
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }
    async text() { return decodeUtf8StripBom(await this._consumeBytes()); }
    async json() { return JSON.parse(await this.text()); }
    async blob() {
      const s = getRespState(this);
      const b = await this._consumeBytes();
      return new globalThis.Blob([b], { type: s.headers.get('content-type') || s.implicitContentType || '' });
    }
    async formData() { return parseFormDataBytes(await this.bytes(), this.headers.get('content-type') || ''); }
    clone() {
      const s = getRespState(this);
      if (s.bodyUsed) throw new TypeError('Response body has already been used');
      let clonedBody = s.bodyBytes ? s.bodyBytes.slice() : null;
      if (s.bodyStream) {
        const [b1, b2] = teeStream(s.bodyStream);
        s.bodyStream = b1;
        clonedBody = b2;
      }
      const r = new Response(clonedBody, {
        status: s.status,
        statusText: s.statusText,
        headers: s.headers,
        url: s.url,
        redirected: s.redirected,
      });
      const rs = getRespState(r);
      rs.homeFilePath = s.homeFilePath;
      rs.implicitContentType = s.implicitContentType;
      if (s.bodyFormData) {
        rs.bodyBytes = null;
        rs.bodyFormData = { entries: s.bodyFormData.entries.slice(), boundary: s.bodyFormData.boundary };
      }
      if (s.bodyBlob) {
        rs.bodyBytes = null;
        rs.bodyBlob = s.bodyBlob;
      }
      return r;
    }
    static json(data, init) {
      const opts = Object.assign({}, init);
      const h = new HeadersCtor(opts.headers);
      if (!h.has('content-type')) h.set('content-type', 'application/json; charset=utf-8');
      opts.headers = h;
      return new Response(JSON.stringify(data), opts);
    }
    static redirect(url, status) {
      return new Response(null, { status: status || 302, headers: { location: String(url) } });
    }
    static error() {
      const r = new Response(null, { status: 0 });
      getRespState(r).type = 'error';
      return r;
    }
  }
  const HomeResponse = Response;
  // Always install Response so Bun.file() and ReadableStream bodies work seamlessly
  globalThis.Response = Response;

  // -------------------------------------------------------------------------
  // Zero-copy File Reading / Writing helpers
  // -------------------------------------------------------------------------

  const rawStatSyncForZeroCopy = fs && typeof fs.statSync === 'function' ? fs.statSync.bind(fs) : null;
  function readFileZeroCopy(filePath) {
    let st;
    try {
      st = rawStatSyncForZeroCopy ? rawStatSyncForZeroCopy(filePath) : fs.statSync(filePath);
    } catch (err) {
      if (err && typeof err === 'object') {
        err.syscall = err.code === 'EISDIR' ? 'read' : 'open';
        if (!err.path) err.path = filePath;
      }
      throw err;
    }
    if (st && typeof st.isDirectory === 'function' && st.isDirectory()) {
      throw makeErrnoError('EISDIR', 'read', filePath);
    }
    const size = Number(st.size) || 0;
    const buf = BufferCtor.allocUnsafe(size);
    if (size === 0) return buf;
    let off = 0;
    while (off < size) {
      const n = fsReadInto(filePath, off, buf, off, size - off);
      if (typeof n === 'string' || n < 0) throw makeReadError(n, filePath);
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

  function endFetch(f) {
    f.done = true;
    if (f.id >= 0) fetchCancel(f.id);
  }

  // The body of a response whose length nobody announced. Each pull takes what
  // has arrived since, and dropping the stream closes the connection.
  function openLiveFetch(f) {
    const live = f.live = { controller: null, wanted: false, received: 0 };
    return new globalThis.ReadableStream({
      start(controller) { live.controller = controller; },
      pull() { live.wanted = true; },
      cancel() { if (!f.done) endFetch(f); },
    });
  }

  function readLiveFetch(f, res) {
    const { live } = f;
    live.wanted = false;
    if (res.chunk) {
      live.received += res.chunk.byteLength;
      if (f.maxDecompressedBytes > 0 && live.received > f.maxDecompressedBytes) {
        if (!res.done) endFetch(f);
        f.done = true;
        const err = new RangeError(`Decompressed fetch response (${live.received} bytes) exceeds maxDecompressedBytes (${f.maxDecompressedBytes})`);
        err.code = 'ERR_BUFFER_TOO_LARGE';
        live.controller.error(err);
        return;
      }
      live.controller.enqueue(res.chunk);
    }
    if (!res.done) return;
    f.done = true;
    if (res.error) live.controller.error(new TypeError(res.error));
    else live.controller.close();
  }
  const activePipes = [];
  const activeWritablePipes = [];
  const activeHttpStreams = [];
  // A response body is read no further ahead of its client than this.
  const HTTP_STREAM_HIGH_WATER = 256 * 1024;
  const activeChildren = [];
  const scratchPipeBuf = new Uint8Array(64 * 1024);

  function createPipeStream(fd) {
    const ee = new EventEmitter();
    ee._fd = fd;
    ee._encoding = null;
    ee._decoder = null;
    ee._ended = false;
    ee.readableEnded = false;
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
    function formatPipeBytes(bytes) {
      const bufCopy = BufferCtor.from(bytes);
      if (ee._encoding) {
        if (ee._encoding === 'utf8') {
          return ee._decoder ? ee._decoder.decode(bytes, { stream: true }) : bufCopy.toString('utf8');
        }
        return bufCopy.toString(ee._encoding);
      }
      return bufCopy;
    }
    const _pipeAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
    const _pipeAlsSnap = (_pipeAls && typeof _pipeAls._hasActiveContext === 'function' && _pipeAls._hasActiveContext()) ? _pipeAls.snapshot() : null;
    if (_pipeAlsSnap) {
      const _origPipeEmit = ee.emit;
      ee.emit = function emit(...args) { return _pipeAlsSnap.call(this, _origPipeEmit, ...args); };
    }
    function flushQueue() {
      if (ee._paused || ee.listenerCount('readable') > 0 || ee.listenerCount('data') === 0) return;
      while (!ee._paused && ee.listenerCount('readable') === 0 && ee._queue.length > 0 && ee.listenerCount('data') > 0) {
        const bytes = ee._queue.shift();
        ee.emit('data', formatPipeBytes(bytes));
      }
      if (ee._ended && ee._queue.length === 0 && !ee._endEmitted) {
        ee._endEmitted = true;
        ee.readableEnded = true;
        if (ee._decoder && ee.listenerCount('data') > 0) {
          const tail = ee._decoder.decode();
          if (tail) ee.emit('data', tail);
        }
        ee.emit('end');
        ee.emit('close');
      }
    }
    const origOn = ee.on.bind(ee);
    ee.on = function (ev, fn) {
      const r = origOn(ev, fn);
      if (ev === 'data' && ee._queue.length > 0 && !ee._paused) queueMicrotask(flushQueue);
      if (ev === 'readable' && ee._queue.length > 0) queueMicrotask(() => { if (ee._queue.length > 0 && ee.listenerCount('readable') > 0) ee.emit('readable'); });
      return r;
    };
    ee.addListener = ee.on;
    ee.read = function (n) {
      if (ee._queue.length === 0) {
        if (ee._ended && !ee._endEmitted) {
          ee._endEmitted = true;
          ee.emit('end');
          ee.emit('close');
        }
        return null;
      }
      let out;
      if (n === undefined || n === null) {
        const merged = ee._queue.length === 1 ? ee._queue.shift() : BufferCtor.concat(ee._queue.splice(0).map(b => BufferCtor.from(b)));
        out = formatPipeBytes(merged);
      } else {
        const want = Math.max(0, Math.trunc(Number(n) || 0));
        if (want === 0) return null;
        const merged = ee._queue.length === 1 ? BufferCtor.from(ee._queue.shift()) : BufferCtor.concat(ee._queue.splice(0).map(b => BufferCtor.from(b)));
        if (merged.byteLength <= want) {
          out = formatPipeBytes(merged);
        } else {
          ee._queue.unshift(merged.subarray(want));
          out = formatPipeBytes(merged.subarray(0, want));
        }
      }
      if (out !== null && ee.listenerCount('data') > 0) {
        ee.emit('data', out);
      }
      if (ee._ended && ee._queue.length === 0 && !ee._endEmitted) {
        ee._endEmitted = true;
        queueMicrotask(() => { ee.emit('end'); ee.emit('close'); });
      }
      return out;
    };
    ee.resume = function () {
      ee._paused = false;
      if (ee._queue.length > 0 && ee.listenerCount('data') > 0) queueMicrotask(flushQueue);
      return ee;
    };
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
    ee.pipe = function (dest, opts) {
      const isStdio = globalThis.process && (dest === globalThis.process.stdout || dest === globalThis.process.stderr);
      const shouldEnd = (!opts || opts.end !== false) && !isStdio;
      ee.on('data', chunk => { if (dest && typeof dest.write === 'function') dest.write(chunk); });
      ee.on('end', () => { if (shouldEnd && dest && typeof dest.end === 'function') dest.end(); });
      return dest;
    };
    ee.getReader = function () {
      ee.locked = true;
      return {
        read() {
          if (ee._queue.length > 0) {
            const val = ee._queue.length === 1 ? ee._queue.pop() : concatUint8(ee._queue.splice(0));
            return Promise.resolve({ done: false, value: val });
          }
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
      if (ee._waiters.length > 0) {
        ee._waiters.shift().resolve({ done: false, value: bytes });
      } else if (ee._paused || ee.listenerCount('readable') > 0 || ee.listenerCount('data') === 0) {
        ee._queue.push(bytes);
        if (ee.listenerCount('readable') > 0) ee.emit('readable');
      } else {
        ee.emit('data', formatPipeBytes(bytes));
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
      while (ee._waiters.length > 0) ee._waiters.shift().resolve({ done: true, value: undefined });
      if (ee._queue.length > 0 && ee.listenerCount('data') > 0 && !ee._paused) {
        flushQueue();
        return;
      }
      if (ee._queue.length > 0 && ee.listenerCount('readable') > 0) {
        ee.emit('readable');
      }
      if (!ee._endEmitted && (ee._queue.length === 0 || ee.listenerCount('readable') === 0)) {
        ee._endEmitted = true;
        ee.readableEnded = true;
        if (ee._decoder && ee.listenerCount('data') > 0) {
          const tail = ee._decoder.decode();
          if (tail) ee.emit('data', tail);
        }
        ee.emit('end');
        ee.emit('close');
      }
    };

    if (fd >= 0) activePipes.push(ee);
    else { ee._ended = true; ee.readable = false; }
    return ee;
  }

  function createWritablePipe(fd) {
    let closed = fd < 0;
    let ending = false;
    let needDrain = false;
    let retryTimer = null;
    const queue = [];
    const flushWaiters = [];

    function clearRetryTimer() {
      if (retryTimer !== null) {
        clearTimeout(retryTimer);
        retryTimer = null;
      }
    }

    function failAll(err) {
      clearRetryTimer();
      while (queue.length > 0) {
        const item = queue.shift();
        if (item.cb) item.cb(err);
      }
      while (flushWaiters.length > 0) {
        flushWaiters.shift().reject(err);
      }
    }

    function finishClose() {
      clearRetryTimer();
      if (!closed && fd >= 0) {
        fdClose(fd);
        closed = true;
      }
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
          if (activeWritablePipes.indexOf(pipe) < 0) activeWritablePipes.push(pipe);
          if (retryTimer === null) {
            retryTimer = setTimeout(() => { retryTimer = null; drain(); }, 1);
            if (retryTimer && typeof retryTimer.unref === 'function') retryTimer.unref();
          }
          return progressed;
        } else {
          finishClose();
          const err = makeErrnoError('EPIPE', 'write');
          failAll(err);
          return true;
        }
      }
      clearRetryTimer();
      while (flushWaiters.length > 0) {
        flushWaiters.shift().resolve(0);
      }
      if (ending) {
        finishClose();
      } else {
        const idx = activeWritablePipes.indexOf(pipe);
        if (idx >= 0) activeWritablePipes.splice(idx, 1);
        if (needDrain && queue.length === 0) {
          needDrain = false;
          queueMicrotask(() => { if (!closed) pipe.emit('drain'); });
        }
      }
      return progressed;
    }

    const pipe = new EventEmitter();
    pipe.writable = true;
    pipe.readable = false;
    pipe.destroyed = false;
    pipe._drain = drain;
    pipe._hasPending = function() { return !closed && (queue.length > 0 || ending); };
    pipe.write = function(chunk, enc, cb) {
      if (typeof enc === 'function') { cb = enc; enc = undefined; }
      if (closed || fd < 0) {
        const err = makeErrnoError('EPIPE', 'write');
        if (cb) { setImmediate(() => cb(err)); return false; }
        if (pipe.listenerCount('error') > 0) { setImmediate(() => pipe.emit('error', err)); return false; }
        return false;
      }
      const bytes = typeof chunk === 'string' ? BufferCtor.from(chunk, enc || 'utf8') : toUint8(chunk);
      if (bytes.byteLength === 0) {
        if (cb) cb(null);
        return true;
      }
      const copy = new Uint8Array(bytes.byteLength);
      copy.set(bytes);
      queue.push({ bytes: copy, offset: 0, cb: typeof cb === 'function' ? cb : null });
      drain();
      if (queue.length > 0) {
        needDrain = true;
        return false;
      }
      return true;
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
      drain();
      pipe.writable = false;
      pipe.emit('finish');
      if (cb) cb();
      if (!closed && queue.length > 0) {
        return new Promise((resolve, reject) => flushWaiters.push({ resolve, reject }));
      }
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

  const SIGNAL_NUMBERS = {
    SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6,
    SIGBUS: 7, SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12,
    SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19,
  };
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

  globalThis.fetch = function fetch(input, init = undefined) {
    return new Promise((resolve, reject) => {
      let url;
      let method = 'GET';
      let reqHeaders = new HeadersCtor();
      let reqBody = null;
      let signal = null;
      let redirect = 'follow';
      let decompress = true;
      let proxyUrl = null;
      let unixSocketPath = null;
      let maxDecompressedBytes = 0;

      let pendingFormData = null;
      let pendingBodyAsync = null;
      if (input && typeof input === 'object' && typeof input.url === 'string') {
        url = input.url;
        if (input.method) method = String(input.method).toUpperCase();
        if (input.headers) reqHeaders = new HeadersCtor(input.headers);
        const rs = requestState.get(input);
        const bodyFormData = rs ? rs.bodyFormData : input._bodyFormData;
        const bodyBlob = rs ? rs.bodyBlob : input._bodyBlob;
        const bodyStream = rs ? rs.bodyStream : input._bodyStream;
        const bodyBytes = rs ? rs.bodyBytes : input._bodyBytes;
        if (bodyFormData) {
          const fdInfo = bodyFormData;
          pendingBodyAsync = async () => (await serializeFormDataEntriesAsync(fdInfo.entries, fdInfo.boundary)).bytes;
        } else if (bodyBlob) {
          const blob = bodyBlob;
          pendingBodyAsync = async () => new Uint8Array(await blob.arrayBuffer());
        } else if (bodyStream) {
          const stream = bodyStream;
          pendingBodyAsync = async () => drainStreamToBytes(stream);
        } else if (bodyBytes) {
          reqBody = bodyBytes;
        }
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
            pendingFormData = init.body;
            pendingBodyAsync = null;
          } else if (isBlobLike(init.body)) {
            if (!reqHeaders.has('content-type') && init.body.type) reqHeaders.set('content-type', init.body.type);
            if (init.body._bytes instanceof Uint8Array) {
              reqBody = init.body._bytes;
              pendingBodyAsync = null;
            } else {
              const blob = init.body;
              pendingBodyAsync = async () => new Uint8Array(await blob.arrayBuffer());
            }
            pendingFormData = null;
          } else if (typeof URLSearchParams === 'function' && init.body instanceof URLSearchParams) {
            if (!reqHeaders.has('content-type')) reqHeaders.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
            reqBody = encodeUtf8(init.body.toString());
            pendingFormData = null;
            pendingBodyAsync = null;
          } else if (typeof init.body === 'object' && (typeof init.body.getReader === 'function' || typeof init.body[Symbol.asyncIterator] === 'function')) {
            const stream = init.body;
            pendingBodyAsync = async () => drainStreamToBytes(stream);
            pendingFormData = null;
          } else {
            reqBody = toUint8(init.body);
            pendingFormData = null;
            pendingBodyAsync = null;
          }
        }
        if (init.signal) signal = init.signal;
        if (init.redirect) redirect = String(init.redirect).toLowerCase();
        if (init.decompress === false) decompress = false;
        if (init.proxy) proxyUrl = typeof init.proxy === 'string' ? init.proxy : (init.proxy.url || null);
        if (typeof init.unix === 'string' && init.unix.length > 0) unixSocketPath = init.unix;
        if (typeof init.maxDecompressedBytes === 'number' && init.maxDecompressedBytes > 0) {
          maxDecompressedBytes = Math.trunc(init.maxDecompressedBytes);
        }
      }

      // Over node:http and node:https: all that is encrypted, so that there is one place that decides whom to trust,
      // and all that goes through a proxy.
      const startNodeFetch = () => {
        const startTime = globalThis.performance?.now?.() ?? 0;
        const agents = {};
        const agentFor = (secure) => {
          if (!proxyUrl) return false;
          const { Agent } = secure ? builtins.https : builtins.http;
          return agents[secure] ??= new Agent({ proxyEnv: secure ? { https_proxy: proxyUrl } : { http_proxy: proxyUrl } });
        };
        let target = new URL(url);
        let sentMethod = method;
        let sentBody = reqBody ? BufferCtor.from(reqBody) : null;
        const sentHeaders = new HeadersCtor(reqHeaders);
        if (!sentHeaders.has('accept')) sentHeaders.set('accept', '*/*');
        if (!sentHeaders.has('user-agent')) sentHeaders.set('user-agent', 'Home/1.0');
        if (decompress !== false && !sentHeaders.has('accept-encoding')) sentHeaders.set('accept-encoding', 'gzip, deflate, br, zstd');
        let redirects = 0;
        let request;
        let body;
        const abort = () => {
          const reason = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
          reject(reason);
          if (body) body.destroy(reason);
          request.destroy(reason);
        };
        const finished = () => { if (signal) signal.removeEventListener('abort', abort); };
        const fail = (error) => { finished(); reject(error); };

        const send = () => {
          const secure = target.protocol === 'https:';
          const headers = {};
          for (const [name, value] of headersToPairs(sentHeaders)) headers[name] = value;
          if (sentBody) headers['content-length'] = String(sentBody.length);
          request = (secure ? builtins.https : builtins.http).request(target, {
            ...(secure ? init?.tls : {}), agent: agentFor(secure), method: sentMethod, headers,
            ...(unixSocketPath ? { socketPath: unixSocketPath } : {}), ...(init?.proxyConnect === true ? { _proxyTunnel: true } : {}),
          });
          request.on('error', fail);
          request.on('response', receive);
          request.end(sentBody || undefined);
        };

        const receive = (response) => {
          const { statusCode: status, headers } = response;
          if (redirect !== 'manual' && headers.location && [301, 302, 303, 307, 308].includes(status)) {
            response.resume();
            if (redirect === 'error') return fail(new TypeError(`Unexpected redirect from ${target.href}`));
            redirects += 1;
            if (redirects > 20) return fail(new TypeError('Too many redirects'));
            let next;
            try { next = new URL(headers.location, target); } catch { return fail(new TypeError(`Invalid redirect URL: ${headers.location}`)); }
            if (next.protocol !== 'https:' && next.protocol !== 'http:') return fail(new TypeError(`Unsupported redirect protocol: ${next.protocol}`));
            if ((status === 303 && sentMethod !== 'HEAD') || (status < 303 && sentMethod === 'POST')) {
              sentMethod = 'GET';
              sentBody = null;
              for (const name of ['content-type', 'content-length', 'content-encoding', 'content-language', 'content-location']) sentHeaders.delete(name);
            }
            if (next.origin !== target.origin) {
              for (const name of ['authorization', 'cookie', 'proxy-authorization', 'host']) sentHeaders.delete(name);
            }
            target = next;
            try { return send(); } catch (error) { return fail(error); }
          }

          let pairs = [];
          for (let k = 0; k < response.rawHeaders.length; k += 2) pairs.push([response.rawHeaders[k], response.rawHeaders[k + 1]]);
          const isEmpty = sentMethod === 'HEAD' || status === 204 || status === 205 || status === 304;
          const zlib = builtins.zlib;
          const encoding = String(headers['content-encoding'] || '').trim().toLowerCase();
          const decoder = decompress === false || isEmpty ? undefined
            : { gzip: zlib.createGunzip, 'x-gzip': zlib.createGunzip, deflate: zlib.createInflate, br: zlib.createBrotliDecompress, zstd: zlib.createZstdDecompress }[encoding];
          body = response;
          if (decoder) {
            body = decoder();
            response.on('error', error => body.destroy(error));
            response.on('aborted', () => body.destroy(Object.assign(new Error('The connection was closed before the response was complete'), { code: 'ECONNRESET' })));
            response.pipe(body);
            pairs = pairs.filter(([name]) => !['content-encoding', 'content-length'].includes(name.toLowerCase()));
          }
          const describe = { status, statusText: response.statusMessage, headers: pairs, url: target.href, redirected: redirects > 0 };
          globalThis.performance?.markResourceTiming?.(
            { startTime, endTime: globalThis.performance.now() }, target.href, 'fetch', globalThis, '', { encodedBodySize: 0, decodedBodySize: 0 }, status,
          );
          if (isEmpty) {
            response.resume();
            finished();
            return resolve(new HomeResponse(null, describe));
          }
          let received = 0;
          const incoming = body;
          const stream = new globalThis.ReadableStream({
            start(controller) {
              let open = true;
              const end = (error) => {
                if (!open) return;
                open = false;
                finished();
                if (error) controller.error(error);
                else controller.close();
              };
              incoming.on('data', (chunk) => {
                if (!open) return;
                received += chunk.length;
                if (maxDecompressedBytes > 0 && received > maxDecompressedBytes) {
                  end(Object.assign(new RangeError(`Decompressed fetch response (${received} bytes) exceeds maxDecompressedBytes (${maxDecompressedBytes})`), { code: 'ERR_BUFFER_TOO_LARGE' }));
                  request.destroy();
                  return;
                }
                controller.enqueue(new Uint8Array(chunk));
                if (controller.desiredSize <= 0) incoming.pause();
              });
              incoming.on('end', () => end());
              incoming.on('error', end);
              incoming.on('close', () => end(new TypeError('The connection was closed before the response was complete')));
            },
            pull() { incoming.resume(); },
            cancel() { finished(); request.destroy(); },
          });
          resolve(new HomeResponse(stream, describe));
        };

        if (signal) signal.addEventListener('abort', abort, { once: true });
        try { send(); } catch (error) { fail(error); }
      };

      const startNativeFetch = () => {
        if (signal && signal.aborted) {
          reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
          return;
        }
        // Packaged apps have no node:tls. There, the native client encrypts, with the certificates of the system.
        const secure = /^https:/i.test(url);
        const options = secure && init && init.tls && typeof init.tls === 'object' && Object.keys(init.tls).length > 0;
        if (proxyUrl || options || (secure && (unixSocketPath || builtins.tls?.[Symbol.for('home.tls.internals')]))) {
          startNodeFetch();
          return;
        }
        const headersJson = JSON.stringify(headersToPairs(reqHeaders));
        const followRedirects = redirect === 'follow';
        const perfStartTime = (globalThis.performance && typeof globalThis.performance.now === 'function') ? globalThis.performance.now() : 0;
        const ah = globalThis.__home_async_hooks_internal;
        const fetchFrame = ah ? ah.captureFrame() : undefined;
        // -2 means that all the slots are taken: the event loop tries again when one is free.
        const start = () => fetchStart(method, url, headersJson, reqBody, false, followRedirects, decompress, unixSocketPath);
        const id = start();
        if (id < 0 && id !== -2) {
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
          id, start, live: null, url, method, reqHeaders, reqBody, decompress, maxDecompressedBytes,
          perfStartTime, fetchFrame, resolve: resolveWrapped, reject, signal, done: false,
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', () => {
            if (entry.done) return;
            const reason = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
            endFetch(entry);
            if (entry.live) entry.live.controller.error(reason);
            else reject(reason);
          }, { once: true });
        }
        activeFetches.push(entry);
      };

      if (pendingFormData) {
        serializeFormDataAsync(pendingFormData).then((ser) => {
          reqBody = ser.bytes;
          if (!reqHeaders.has('content-type')) reqHeaders.set('content-type', ser.contentType);
          startNativeFetch();
        }).catch(reject);
        return;
      }
      if (pendingBodyAsync) {
        pendingBodyAsync().then((bytes) => {
          reqBody = bytes;
          startNativeFetch();
        }).catch(reject);
        return;
      }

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
    });
  };

  // -------------------------------------------------------------------------
  // Concurrent HTTP/1.1 Server: Bun.serve / Home.serve
  // -------------------------------------------------------------------------

  function serve(options) {
    if (!options || typeof options.fetch !== 'function') {
      throw new TypeError('Bun.serve requires a fetch(request) handler');
    }
    const unixPath = typeof options.unix === 'string' && options.unix.length > 0 ? options.unix : null;
    const hostname = options.hostname || '0.0.0.0';
    const requestedPort = options.port !== undefined ? Number(options.port) : 3000;
    let fetchHandler = options.fetch;
    let errorHandler = typeof options.error === 'function' ? options.error : null;
    const pendingReqs = new Map();
    const reqIpMap = new WeakMap();
    const reqIds = new WeakMap();
    let serverStopped = false;
    let stopHandle = null;
    const pendingStopResolvers = [];
    const flushDeferredStop = () => {
      if (serverStopped && pendingReqs.size === 0 && stopHandle !== null) {
        const handle = stopHandle;
        stopHandle = null;
        setImmediate(() => {
          httpStop(handle);
          while (pendingStopResolvers.length > 0) pendingStopResolvers.shift()();
        });
      }
    };
    const finishPending = (reqId) => {
      const rec = pendingReqs.get(reqId);
      if (!rec) return false;
      pendingReqs.delete(reqId);
      rec.settled = true;
      flushDeferredStop();
      return true;
    };

    const onHttpRequest = function onHttpRequest(reqId, method, url, headersJson, bodyBytes, remoteAddress, remotePort) {
      let parsedHeaders = [];
      try { parsedHeaders = JSON.parse(headersJson || '[]'); } catch {}
      const maxHdrSize = (builtins.http && typeof builtins.http.maxHeaderSize === 'number' && builtins.http.maxHeaderSize > 0)
        ? builtins.http.maxHeaderSize
        : 16384;
      let rawHdrBytes = String(method || 'GET').length + String(url || '/').length + 12;
      for (let i = 0; i < parsedHeaders.length; i++) {
        const pair = parsedHeaders[i];
        if (pair && pair.length >= 2) rawHdrBytes += String(pair[0]).length + String(pair[1]).length + 4;
      }
      if (rawHdrBytes > maxHdrSize) {
        httpFinish(reqId, 431, '[["content-type","text/plain"]]', encodeUtf8('Request Header Fields Too Large'), null);
        return;
      }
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
      reqIds.set(req, reqId);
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
        const rs = responseState.get(resp);
        const hdrPairs = headersToPairs(resp.headers);
        const hasCt = hdrPairs.some(p => p[0].toLowerCase() === 'content-type');
        if (!hasCt && rs && rs.implicitContentType) {
          hdrPairs.push(['content-type', rs.implicitContentType]);
        }
        // A connection that stays open would keep a stopped server busy.
        if (serverStopped && !hdrPairs.some(p => p[0].toLowerCase() === 'connection')) hdrPairs.push(['connection', 'close']);
        const hdrJson = JSON.stringify(hdrPairs);

        const filePath = rs ? rs.homeFilePath : resp.__homeFilePath;
        const bodyStream = rs ? rs.bodyStream : resp._bodyStream;
        const bodyBytes = rs ? rs.bodyBytes : resp._bodyBytes;

        if (typeof filePath === 'string' && filePath.length > 0) {
          httpFinish(reqId, status, hdrJson, null, filePath);
          return;
        }
        if (bodyStream) {
          if (typeof httpStreamStart === 'function' && typeof bodyStream.getReader === 'function') {
            if (!httpStreamStart(reqId, status, hdrJson)) {
              reqAbort.abort();
              if (typeof bodyStream.cancel === 'function') {
                try { Promise.resolve(bodyStream.cancel()).catch(() => {}); } catch {}
              }
              return;
            }
            const reader = bodyStream.getReader();
            let streamDone = false;
            const streamEntry = {
              reqId,
              resume: null,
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
                const unsent = chunk.byteLength > 0 ? httpStreamChunk(reqId, chunk) : 0;
                if (unsent < 0) {
                  cleanup();
                  reqAbort.abort();
                  try { Promise.resolve(reader.cancel()).catch(() => {}); } catch {}
                  return;
                }
                if (unsent >= HTTP_STREAM_HIGH_WATER) {
                  streamEntry.resume = pump;
                  return;
                }
                pump();
              }, () => {
                cleanup();
                httpStreamEnd(reqId, true);
              });
            };
            pump();
            return;
          }
          drainStreamToBytes(bodyStream).then(
            bytes => httpFinish(reqId, status, hdrJson, bytes, null),
            () => httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Stream Error'), null)
          );
          return;
        }
        if (bodyBytes instanceof Uint8Array) {
          httpFinish(reqId, status, hdrJson, bodyBytes, null);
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
    };

    // Bun takes a list, for several names, and objects that say nothing for no TLS.
    const tlsList = (options.tls ? [options.tls].flat() : []).filter((item) => {
      if (item === null || typeof item !== 'object') throw new TypeError('TLSOptions must be an object');
      return Object.keys(item).some(name => item[name] !== undefined);
    });
    const hasTls = tlsList.length > 0;
    // Its contexts have to last until the server has them.
    const secure = hasTls ? builtins.tls[Symbol.for('home.tls.internals')].serveOptions(tlsList) : undefined;
    const rawHandle = unixPath
      ? (typeof httpServeUnix === 'function' ? httpServeUnix(unixPath, onHttpRequest, secure && secure.text) : null)
      : httpServe(hostname, requestedPort, onHttpRequest, secure && secure.text);

    if (rawHandle === null || rawHandle === undefined) {
      const err = new Error(unixPath
        ? `Failed to start unix server on ${unixPath}`
        : `Failed to start server on ${hostname}:${requestedPort}`);
      err.code = 'EADDRINUSE';
      throw err;
    }
    stopHandle = rawHandle;
    const actualPort = unixPath ? undefined : rawHandle;

    const displayHost = hostname === '0.0.0.0' ? 'localhost' : hostname;
    const urlScheme = hasTls ? 'https' : 'http';
    const server = {
      port: actualPort,
      hostname: unixPath ? undefined : hostname,
      unix: unixPath || undefined,
      url: unixPath
        ? (typeof URL === 'function' ? new URL(`${urlScheme}://localhost/`) : `${urlScheme}://localhost/`)
        : (typeof URL === 'function' ? new URL(`${urlScheme}://${displayHost}:${actualPort}/`) : `${urlScheme}://${displayHost}:${actualPort}/`),
      development: Boolean(options.development),
      get pendingRequests() { return pendingReqs.size; },
      abortPendingRequests() {
        for (const [id, rec] of Array.from(pendingReqs.entries())) {
          pendingReqs.delete(id);
          rec.settled = true;
          try { rec.reqAbort.abort(); } catch {}
        }
      },
      stop(closeActiveConnections) {
        if (serverStopped) {
          if (closeActiveConnections && stopHandle !== null) {
            const handle = stopHandle;
            stopHandle = null;
            server.abortPendingRequests();
            httpStop(handle);
            while (pendingStopResolvers.length > 0) pendingStopResolvers.shift()();
          }
          return Promise.resolve();
        }
        serverStopped = true;
        if (closeActiveConnections || pendingReqs.size === 0) {
          const handle = stopHandle;
          stopHandle = null;
          if (closeActiveConnections) server.abortPendingRequests();
          if (handle !== null) httpStop(handle);
          return Promise.resolve();
        }
        return new Promise((resolve) => {
          pendingStopResolvers.push(resolve);
        });
      },
      reload(nextOpts) {
        if (nextOpts && typeof nextOpts.fetch === 'function') fetchHandler = nextOpts.fetch;
        if (nextOpts && typeof nextOpts.error === 'function') errorHandler = nextOpts.error;
      },
      requestIP(req) {
        return req && typeof req === 'object' ? (reqIpMap.get(req) || null) : null;
      },
      timeout(_req, _seconds) {},
      // Hands over a request's connection, for a protocol that replaces HTTP on
      // it. Whatever the handler returns afterwards has nowhere to go.
      [Symbol.for('home.serve.detach')](req) {
        const reqId = reqIds.get(req);
        if (reqId === undefined || !pendingReqs.has(reqId) || typeof httpDetach !== 'function') return null;
        const taken = httpDetach(reqId);
        if (!taken) return null;
        reqIds.delete(req);
        finishPending(reqId);
        return { fd: taken[0], rest: taken[1], session: taken[2] };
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
    if (typeof Symbol.dispose === 'symbol') {
      server[Symbol.dispose] = function () { server.stop(true); };
    }
    if (typeof Symbol.asyncDispose === 'symbol') {
      server[Symbol.asyncDispose] = async function () { await server.stop(true); };
    }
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
      if (netBits & 4) return netBits;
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
      if (typeof syncSignalMask === 'function') syncSignalMask();
    }

    // 2. Background native TLS fetches
    // By index: a program may have taken the iterator away from arrays.
    for (let i = 0; i < activeFetches.length; i++) {
      const f = activeFetches[i];
      if (f.id !== -2 || f.done) continue;
      f.id = f.start();
      if (f.id === -2) break;
      if (f.id < 0) {
        f.done = true;
        f.reject(new TypeError('fetch failed: unable to start HTTP request'));
      }
    }
    for (let i = activeFetches.length - 1; i >= 0; i--) {
      const f = activeFetches[i];
      if (f.id < 0) {
        if (f.done) activeFetches.splice(i, 1);
        else hasActive = true;
        continue;
      }
      // Its reader is busy with the last part, so the rest can wait where it is.
      if (f.live && !f.live.wanted && !f.done) continue;
      const res = fetchPoll(f.id);
      if (res === null || res === undefined) {
        if (!f.done) hasActive = true;
        continue;
      }
      didWork = true;
      const over = res.done || !(res.live || res.chunk);
      if (over) activeFetches.splice(i, 1);
      if (f.done) {
        if (res.bodyFile) { try { fs.unlinkSync(res.bodyFile); } catch {} }
        continue;
      }
      if (f.live) {
        readLiveFetch(f, res);
        continue;
      }
      if (!res.live) f.done = true;
      const ah = globalThis.__home_async_hooks_internal;
      const prevFrame = ah && f.fetchFrame !== undefined ? ah.swapFrame(f.fetchFrame) : undefined;
      try {
        if (res.error) {
          // Zig 0.17 std.http.Client rejects Content-Encoding: br as HttpHeadersInvalid;
          // transparently fall back to raw HTTP/1.1 socket client with full br/gzip/deflate decoding (#529).
          if (String(res.error).includes('HttpHeadersInvalid') && typeof f.url === 'string' && f.url.startsWith('http://')) {
            const netMod = builtins['node:net'] || builtins.net;
            if (netMod && typeof netMod.connect === 'function') {
              const tu = new URL(f.url);
              const sock = netMod.connect({ host: tu.hostname, port: Number(tu.port || 80) });
              let rawBuf = BufferCtor.alloc(0);
              let done = false;
              const failRaw = (e) => { if (!done) { done = true; try { sock.destroy(); } catch {} f.reject(e); } };
              sock.on('connect', () => {
                const pairs = f.reqHeaders ? headersToPairs(f.reqHeaders) : [];
                const bodyBuf = f.reqBody ? BufferCtor.from(f.reqBody) : BufferCtor.alloc(0);
                const hasHost = pairs.some(([k]) => String(k).toLowerCase() === 'host');
                let head = `${f.method || 'GET'} ${(tu.pathname || '/') + (tu.search || '')} HTTP/1.1\r\n${hasHost ? '' : `Host: ${tu.host}\r\n`}Connection: close\r\n`;
                if (bodyBuf.length > 0) head += `Content-Length: ${bodyBuf.length}\r\n`;
                for (const [k, v] of pairs) head += `${k}: ${v}\r\n`;
                head += '\r\n';
                sock.write(BufferCtor.from(head, 'utf8'));
                if (bodyBuf.length > 0) sock.write(bodyBuf);
              });
              sock.on('data', (chunk) => {
                rawBuf = BufferCtor.concat([rawBuf, BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk)]);
              });
              sock.on('end', () => {
                if (done) return;
                done = true;
                const idx = rawBuf.indexOf('\r\n\r\n');
                if (idx < 0) { f.reject(new TypeError(res.error)); return; }
                const lines = rawBuf.subarray(0, idx).toString('latin1').split('\r\n');
                const status = Number(((lines[0] || '').split(' ')[1]) || 200);
                let hdrs = [];
                for (let hi = 1; hi < lines.length; hi++) {
                  const col = lines[hi].indexOf(':');
                  if (col > 0) hdrs.push([lines[hi].slice(0, col).trim(), lines[hi].slice(col + 1).trim()]);
                }
                let finalBody = rawBuf.subarray(idx + 4);
                const te = hdrs.find(([k]) => k.toLowerCase() === 'transfer-encoding');
                if (te && String(te[1]).toLowerCase().includes('chunked')) {
                  const chunks = [];
                  let p = 0;
                  while (p < finalBody.length) {
                    const nl = finalBody.indexOf('\r\n', p);
                    if (nl < 0) break;
                    const sz = parseInt(finalBody.subarray(p, nl).toString('ascii').trim(), 16);
                    if (!Number.isFinite(sz) || sz <= 0) break;
                    chunks.push(finalBody.subarray(nl + 2, nl + 2 + sz));
                    p = nl + 2 + sz + 2;
                  }
                  finalBody = BufferCtor.concat(chunks);
                }
                if (f.decompress !== false && finalBody.length > 0) {
                  const ce = hdrs.find(([k]) => k.toLowerCase() === 'content-encoding');
                  const ceVal = ce ? String(ce[1]).trim().toLowerCase() : '';
                  const zlibMod = builtins.zlib || builtins['node:zlib'];
                  const decOpts = f.maxDecompressedBytes > 0 ? { maxOutputLength: f.maxDecompressedBytes } : undefined;
                  try {
                    if (ceVal === 'br' && zlibMod && typeof zlibMod.brotliDecompressSync === 'function') {
                      finalBody = zlibMod.brotliDecompressSync(finalBody, decOpts);
                    } else if (ceVal === 'zstd' && zlibMod && typeof zlibMod.zstdDecompressSync === 'function') {
                      finalBody = zlibMod.zstdDecompressSync(finalBody, decOpts);
                    } else if (ceVal === 'gzip' && zlibMod && typeof zlibMod.gunzipSync === 'function') {
                      finalBody = zlibMod.gunzipSync(finalBody, decOpts);
                    } else if (ceVal === 'deflate' && zlibMod && typeof zlibMod.inflateSync === 'function') {
                      finalBody = zlibMod.inflateSync(finalBody, decOpts);
                    }
                    if (ceVal === 'br' || ceVal === 'zstd' || ceVal === 'gzip' || ceVal === 'deflate') {
                      hdrs = hdrs.filter(([k]) => k.toLowerCase() !== 'content-encoding' && k.toLowerCase() !== 'content-length');
                    }
                  } catch (decErr) {
                    f.reject(decErr);
                    return;
                  }
                }
                if (f.maxDecompressedBytes > 0 && finalBody.length > f.maxDecompressedBytes) {
                  const limErr = new RangeError(`Decompressed fetch response (${finalBody.length} bytes) exceeds maxDecompressedBytes (${f.maxDecompressedBytes})`);
                  limErr.code = 'ERR_BUFFER_TOO_LARGE';
                  f.reject(limErr);
                  return;
                }
                const stText = (builtins.http && builtins.http.STATUS_CODES && builtins.http.STATUS_CODES[status]) || (status === 200 ? 'OK' : '');
                f.resolve(new HomeResponse(new Uint8Array(finalBody), { status, statusText: stText, headers: hdrs, url: f.url }));
              });
              sock.on('error', (err) => failRaw(new TypeError(`fetch failed: ${err && err.message ? err.message : String(err)}`)));
              continue;
            }
          }
          f.reject(new TypeError(res.error));
        } else {
          let hdrs = [];
          try { hdrs = JSON.parse(res.headersJson || '[]'); } catch {}
          let finalBody = res.live ? openLiveFetch(f) : res.body || null;
          if (f.decompress !== false && !res.live && finalBody && finalBody.byteLength > 0) {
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
          const respStatus = res.status || 200;
          const respStatusText = res.statusText !== undefined && res.statusText !== ''
            ? String(res.statusText)
            : ((builtins.http && builtins.http.STATUS_CODES && builtins.http.STATUS_CODES[respStatus]) || (respStatus === 200 ? 'OK' : ''));
          let respUrl = res.url || f.url || '';
          if (respUrl) {
            try { respUrl = new globalThis.URL(respUrl).href; } catch {}
          }
          const resp = new HomeResponse(finalBody, {
            status: respStatus,
            statusText: respStatusText,
            headers: hdrs,
            url: respUrl,
          });
          if (res.bodyFile) {
            const rs = getRespState(resp);
            rs.bodyBytes = null;
            rs.bodyFileTemp = res.bodyFile;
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
      if (i >= activePipes.length) continue;
      const p = activePipes[i];
      if (!p || p._fd < 0 || p._ended) {
        activePipes.splice(i, 1);
        continue;
      }
      const canReadPipe = !p._paused || (p.listenerCount('readable') > 0 && p._queue.length < 16);
      if (canReadPipe) {
        let rounds = 0;
        while (rounds < 16 && (!p._paused || (p.listenerCount('readable') > 0 && p._queue.length < 16)) && !p._ended && p._fd >= 0) {
          rounds++;
          const n = fdReadInto(p._fd, scratchPipeBuf, 0, scratchPipeBuf.byteLength);
          if (n > 0) {
            didWork = true;
            const copy = new Uint8Array(n);
            copy.set(scratchPipeBuf.subarray(0, n));
            p._pushBytes(copy);
          } else if (n === 0 || n === -2) {
            didWork = true;
            p._finish();
            const idx = activePipes.indexOf(p);
            if (idx >= 0) activePipes.splice(idx, 1);
            break;
          } else {
            break; // EAGAIN
          }
        }
      }
      if (!p._ended && p._fd >= 0 && p._referenced !== false) hasActive = true;
      if (i > activePipes.length) i = activePipes.length;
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
        const unsent = httpStreamOpen(st.reqId);
        if (unsent < 0) {
          activeHttpStreams.splice(i, 1);
          didWork = true;
          st.abort();
        } else {
          hasActive = true;
          if (st.resume && unsent < HTTP_STREAM_HIGH_WATER) {
            const resume = st.resume;
            st.resume = null;
            didWork = true;
            resume();
          }
        }
      }
    }

    // 4. Active async child processes
    const drainPipeOnExit = (p) => {
      if (!p || p._fd < 0 || p._ended || p._paused) return;
      let rounds = 0;
      while (rounds < 32 && !p._paused && !p._ended && p._fd >= 0) {
        rounds++;
        const n = fdReadInto(p._fd, scratchPipeBuf, 0, scratchPipeBuf.byteLength);
        if (n > 0) {
          const copy = new Uint8Array(n);
          copy.set(scratchPipeBuf.subarray(0, n));
          p._pushBytes(copy);
        } else if (n === 0 || n === -2) {
          p._finish();
          const idx = activePipes.indexOf(p);
          if (idx >= 0) activePipes.splice(idx, 1);
          break;
        } else {
          break;
        }
      }
    };
    for (let i = activeChildren.length - 1; i >= 0; i--) {
      const ch = activeChildren[i];
      if (!ch._exited) {
        const st = waitpidNative(ch.pid, true);
        if (st && st.done) {
          didWork = true;
          ch._exited = true;
          ch._exitCode = st.exitCode !== undefined ? st.exitCode : null;
          ch._signalCode = st.signalNumber ? (SIGNAL_NAMES[st.signalNumber] || ('SIG' + st.signalNumber)) : null;
          ch._signalNumber = st.signalNumber || 0;
          drainPipeOnExit(ch._stdoutPipe);
          drainPipeOnExit(ch._stderrPipe);
          if (ch._onExit) ch._onExit(ch._exitCode, ch._signalCode, ch._signalNumber);
        }
      }
      if (ch._exited) {
        const stdoutDone = !ch._stdoutPipe || ch._stdoutPipe._ended;
        const stderrDone = !ch._stderrPipe || ch._stderrPipe._ended;
        if (stdoutDone && stderrDone) {
          didWork = true;
          activeChildren.splice(i, 1);
          if (ch._onClose) ch._onClose(ch._exitCode, ch._signalCode);
        } else if (ch._referenced) {
          hasActive = true;
        }
      } else if (ch._referenced) {
        hasActive = true;
      }
    }

    return (hasActive ? 1 : 0) | (didWork ? 2 : 0);
  }

  globalThis.__home_tool_net_host_integrated = true;
  if (typeof globalThis.__home_tool_net_sync_host_mode === 'function') {
    globalThis.__home_tool_net_sync_host_mode();
  }
  setEventTick(eventTick);

  // Dynamically toggle POSIX SIGINT/SIGTERM/SIGHUP trapping based on JS listeners
  // without polluting process.eventNames() with internal newListener/removeListener hooks.
  let syncSignalMask = null;
  if (typeof setSignalMask === 'function' && globalThis.process) {
    const proc = globalThis.process;
    let curSigMask = 0;
    syncSignalMask = function syncSignalMaskImpl() {
      let mask = 0;
      if (typeof proc.listenerCount === 'function') {
        if (proc.listenerCount('SIGINT') > 0) mask |= 1;
        if (proc.listenerCount('SIGTERM') > 0) mask |= 2;
        if (proc.listenerCount('SIGHUP') > 0) mask |= 4;
      }
      if (mask !== curSigMask) {
        curSigMask = mask;
        setSignalMask(mask);
      }
    };
    syncSignalMask();
    const sigMethods = ['on', 'addListener', 'once', 'prependListener', 'prependOnceListener', 'off', 'removeListener', 'removeAllListeners'];
    for (let i = 0; i < sigMethods.length; i++) {
      const m = sigMethods[i];
      if (typeof proc[m] === 'function') {
        const orig = proc[m];
        proc[m] = function wrappedProcessSignalHook() {
          const res = orig.apply(this, arguments);
          const ev = arguments[0];
          if (ev === undefined || ev === 'SIGINT' || ev === 'SIGTERM' || ev === 'SIGHUP') {
            syncSignalMask();
          }
          return res;
        };
      }
    }
  }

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
      const m = typeof mode === 'number' ? mode : 0o666;
      let res;
      if (typeof flags === 'number' && Number.isFinite(flags) && flags >= 0) {
        res = fsFdOpen(p, Math.trunc(flags), m);
      } else {
        const rawFlags = typeof flags === 'string' ? flags : 'r';
        if (rawFlags === 'wx+' || rawFlags === 'xw+') {
          const excl = fsFdOpen(p, 'wx', m);
          if (!excl || excl.error) throw makeErrnoError((excl && excl.error) || 'EIO', 'open', p);
          fdClose(excl.fd);
          res = fsFdOpen(p, 'r+', m);
        } else if (rawFlags === 'ax' || rawFlags === 'xa' || rawFlags === 'ax+' || rawFlags === 'xa+') {
          const excl = fsFdOpen(p, 'wx', m);
          if (!excl || excl.error) throw makeErrnoError((excl && excl.error) || 'EIO', 'open', p);
          fdClose(excl.fd);
          res = fsFdOpen(p, rawFlags.includes('+') ? 'a+' : 'a', m);
        } else {
          let f = rawFlags;
          if (f === 'xw') f = 'wx';
          else if (f === 'sr') f = 'r';
          else if (f === 'sr+') f = 'r+';
          else if (f === 'as' || f === 'sa') f = 'a';
          else if (f === 'as+' || f === 'sa+') f = 'a+';
          res = fsFdOpen(p, f, m);
        }
      }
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
        if (typeof n === 'string') throw makeErrnoError(n, 'read');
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
      if (typeof n === 'string') throw makeErrnoError(n, 'write');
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
            if (typeof bytesRead === 'string') throw makeErrnoError(bytesRead, 'read');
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
              if (typeof n === 'string') throw makeErrnoError(n, 'read');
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
            if (typeof n === 'string' || n < 0) { done = true; throw makeReadError(n, p); }
            if (n === 0) { done = true; return { done: true, value: undefined }; }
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
      builtins._fastReadFileUtf8 = function fastReadFileUtf8(p) { return readFileZeroCopy(String(p)).toString('utf8'); };
      fs.readFileSync = function readFileSync(targetPath, opts) {
        if (typeof targetPath === 'number') {
          const st = fs.fstatSync(targetPath);
          const buf = BufferCtor.allocUnsafe(st.size);
          let off = 0;
          while (off < st.size) {
            const n = fsFdPread(targetPath, buf, off, st.size - off, off);
            if (typeof n === 'string') throw makeErrnoError(n, 'read');
            if (n <= 0) break;
            off += n;
          }
          const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
          return enc ? buf.subarray(0, off).toString(enc) : buf.subarray(0, off);
        }
        const p = String(targetPath);
        const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
        try {
          const st = rawStatSyncForZeroCopy ? rawStatSyncForZeroCopy(p) : fs.statSync(p);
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

  function normalizeEnv(envObj) {
    if (!envObj || typeof envObj !== 'object') return undefined;
    const out = {};
    const keys = Object.keys(envObj);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      if (envObj[k] !== undefined) out[k] = String(envObj[k]);
    }
    return out;
  }

  function spawnAsyncCore(argv, opts) {
    const o = opts || {};
    let stdio = o.stdio;
    let stdinMode = 'ignore', stdoutMode = 'pipe', stderrMode = 'pipe';
    if (typeof stdio === 'string') {
      stdinMode = stdoutMode = stderrMode = stdio;
    } else if (Array.isArray(stdio)) {
      stdinMode = stdio[0] || 'pipe';
      stdoutMode = stdio[1] || 'pipe';
      stderrMode = stdio[2] || 'pipe';
    } else {
      if (o.stdin !== undefined) stdinMode = o.stdin;
      if (o.stdout !== undefined) stdoutMode = o.stdout;
      if (o.stderr !== undefined) stderrMode = o.stderr;
    }

    const resolveStdioFd = (m) => {
      if (typeof m === 'number' && Number.isInteger(m) && m >= 0) return m;
      if (m && typeof m === 'object' && typeof m.fd === 'number' && Number.isInteger(m.fd) && m.fd >= 0) return m.fd;
      if (m && typeof m === 'object' && m._handle && typeof m._handle.fd === 'number' && Number.isInteger(m._handle.fd) && m._handle.fd >= 0) return m._handle.fd;
      return -1;
    };
    if (stdinMode === 0) stdinMode = 'inherit';
    if (stdoutMode === 1) stdoutMode = 'inherit';
    if (stderrMode === 2) stderrMode = 'inherit';
    const extraFds = [];
    const inTargetFd = resolveStdioFd(stdinMode);
    if (inTargetFd >= 0) {
      stdinMode = 'inherit';
      if (inTargetFd !== 0) extraFds.push({ target: 0, src: inTargetFd });
    }
    const outTargetFd = resolveStdioFd(stdoutMode);
    if (outTargetFd >= 0) stdoutMode = 'pipe';
    const errTargetFd = resolveStdioFd(stderrMode);
    if (errTargetFd >= 0) stderrMode = 'pipe';
    const extraPipePairs = [];
    if (Array.isArray(stdio)) {
      let hasExtraPipe = false;
      for (let i = 3; i < stdio.length; i++) {
        if (stdio[i] === 'pipe') { hasExtraPipe = true; break; }
      }
      if (hasExtraPipe && !globalThis.__home_tool_ipc_sockets && builtins) {
        void (builtins.net && builtins.net.Socket);
      }
      const ipcSocks = globalThis.__home_tool_ipc_sockets;
      for (let i = 3; i < stdio.length; i++) {
        const entry = stdio[i];
        if (entry === 'pipe' && ipcSocks && typeof ipcSocks.unixSocketPair === 'function') {
          const pair = ipcSocks.unixSocketPair();
          if (pair && typeof pair.fd0 === 'number' && pair.fd0 >= 0 && typeof pair.fd1 === 'number' && pair.fd1 >= 0) {
            extraFds.push({ target: i, src: pair.fd1 });
            extraPipePairs.push({ index: i, parentFd: pair.fd0, childFd: pair.fd1 });
          }
        } else {
          const srcFd = resolveStdioFd(entry);
          if (srcFd >= 0) extraFds.push({ target: i, src: srcFd });
        }
      }
    }

    const nativeOpts = {
      cwd: o.cwd ? String(o.cwd) : undefined,
      stdin: stdinMode,
      stdout: stdoutMode,
      stderr: stderrMode,
      detached: Boolean(o.detached),
      env: o.env ? normalizeEnv(o.env) : undefined,
      extraFds: extraFds.length > 0 ? extraFds : undefined,
    };

    // Only double-fork orphan when detached AND no pipes/extraFds are requested; when
    // pipes or extraFds are requested with detached:true (Node process-group / fd-inherit pattern),
    // fork+setsid keeps pipes/fds and waitpid/kill(pid) intact.
    const hasIpcStdio = Boolean(o.env && (o.env.HOME_IPC_SOCKET || o.env.HOME_IPC_SOCK)) || (Array.isArray(o.stdio) && o.stdio.indexOf('ipc') !== -1);
    const wantsPipes = stdinMode === 'pipe' || stdoutMode === 'pipe' || stderrMode === 'pipe' || hasIpcStdio || extraFds.length > 0;
    if (o.detached && !wantsPipes) {
      const dpid = spawnDetachedNative(JSON.stringify(argv), JSON.stringify(nativeOpts));
      return { detached: true, pid: dpid, stdinFd: -1, stdoutFd: -1, stderrFd: -1, outTargetFd: -1, errTargetFd: -1 };
    }

    const started = spawnAsyncNative(JSON.stringify(argv), JSON.stringify(nativeOpts));
    if (extraPipePairs.length > 0) {
      const ipcSocks = globalThis.__home_tool_ipc_sockets;
      for (let i = 0; i < extraPipePairs.length; i++) {
        if (ipcSocks && typeof ipcSocks.close === 'function') {
          try { ipcSocks.close(extraPipePairs[i].childFd); } catch {}
        }
        if ((!started || started.error) && ipcSocks && typeof ipcSocks.close === 'function') {
          try { ipcSocks.close(extraPipePairs[i].parentFd); } catch {}
        }
      }
    }
    if (!started) {
      const fsMod = builtins && builtins.fs;
      if (fsMod && typeof fsMod.openSync === 'function') {
        let probeFd = -1;
        try {
          probeFd = fsMod.openSync('/dev/null', 'r');
        } catch (probeErr) {
          if (probeErr && (probeErr.code === 'EMFILE' || probeErr.code === 'ENFILE')) {
            return { error: probeErr.code, errno: probeErr.errno || -24, detached: false, pid: undefined, stdinFd: -1, stdoutFd: -1, stderrFd: -1, outTargetFd: -1, errTargetFd: -1 };
          }
        } finally {
          if (probeFd >= 0 && typeof fsMod.closeSync === 'function') {
            try { fsMod.closeSync(probeFd); } catch {}
          }
        }
      }
      throw new Error(`Failed to spawn process: ${argv[0]}`);
    }
    if (started.error) {
      return { error: started.error, errno: started.errno, detached: false, pid: undefined, stdinFd: -1, stdoutFd: -1, stderrFd: -1, outTargetFd: -1, errTargetFd: -1 };
    }
    return { detached: false, pid: started.pid, stdinFd: started.stdinFd, stdoutFd: started.stdoutFd, stderrFd: started.stderrFd, outTargetFd, errTargetFd, extraPipePairs };
  }

  function makeSpawnError(code, errno, command, args) {
    const err = new Error(`spawn ${command} ${code}`);
    err.code = code;
    err.errno = errno;
    err.syscall = `spawn ${command}`;
    err.path = command;
    err.spawnargs = args;
    return err;
  }

  const CP_KNOWN_SIGNALS = {
    SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGIOT: 6,
    SIGBUS: 7, SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12,
    SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15, SIGSTKFLT: 16, SIGCHLD: 17, SIGCONT: 18,
    SIGSTOP: 19, SIGTSTP: 20, SIGTTIN: 21, SIGTTOU: 22, SIGURG: 23, SIGXCPU: 24,
    SIGXFSZ: 25, SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 29, SIGPOLL: 29,
    SIGPWR: 30, SIGSYS: 31, SIGINFO: 29, SIGEMT: 7,
  };
  function makeCpErr(code, msg, Ctor = TypeError) {
    const e = new Ctor(msg);
    e.code = code;
    return e;
  }
  function getKnownSignalTable() {
    const osMod = builtins['node:os'] || builtins.os;
    if (osMod && osMod.constants && osMod.constants.signals && typeof osMod.constants.signals === 'object') {
      return osMod.constants.signals;
    }
    return CP_KNOWN_SIGNALS;
  }
  function validateSpawnArgsAndOptions(command, args, options) {
    if (typeof command !== 'string') {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "file" argument must be of type string.');
    }
    if (command.length === 0) {
      throw makeCpErr('ERR_INVALID_ARG_VALUE', 'The argument "file" cannot be empty.');
    }
    let normArgs;
    let normOpts;
    if (args === undefined || args === null) {
      normArgs = [];
      normOpts = options;
    } else if (Array.isArray(args)) {
      normArgs = args;
      normOpts = options;
    } else if (typeof args === 'object' && options === undefined) {
      normArgs = [];
      normOpts = args;
    } else {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "args" argument must be an instance of Array.');
    }
    if (normOpts !== undefined) {
      if (normOpts === null || typeof normOpts !== 'object' || Array.isArray(normOpts)) {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      }
    }
    const opts = Object.assign({}, normOpts || {});
    if (opts.cwd !== undefined && opts.cwd !== null) {
      const isUrl = typeof opts.cwd === 'object' && typeof URL === 'function' && opts.cwd instanceof URL;
      if (typeof opts.cwd !== 'string' && !isUrl) {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.cwd" property must be of type string or an instance of URL.');
      }
    }
    for (const bk of ['detached', 'windowsHide', 'windowsVerbatimArguments']) {
      if (opts[bk] !== undefined && opts[bk] !== null && typeof opts[bk] !== 'boolean') {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', `The "options.${bk}" property must be of type boolean.`);
      }
    }
    for (const ik of ['uid', 'gid']) {
      if (opts[ik] !== undefined && opts[ik] !== null) {
        const v = opts[ik];
        if (typeof v !== 'number' || !Number.isInteger(v) || v < -2147483648 || v > 4294967295) {
          throw makeCpErr('ERR_INVALID_ARG_TYPE', `The "options.${ik}" property must be a 32-bit integer.`);
        }
      }
    }
    if (opts.shell !== undefined && opts.shell !== null && typeof opts.shell !== 'boolean' && typeof opts.shell !== 'string') {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.shell" property must be of type boolean or string.');
    }
    if (opts.argv0 !== undefined && opts.argv0 !== null && typeof opts.argv0 !== 'string') {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.argv0" property must be of type string.');
    }
    if (opts.timeout !== undefined && opts.timeout !== null) {
      const t = opts.timeout;
      if (typeof t !== 'number' || !Number.isInteger(t) || t < 0 || t > 0xffffffff) {
        throw makeCpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${t}`, RangeError);
      }
    }
    if (opts.maxBuffer !== undefined && opts.maxBuffer !== null) {
      const mb = opts.maxBuffer;
      if (typeof mb !== 'number' || Number.isNaN(mb) || mb < 0) {
        throw makeCpErr('ERR_OUT_OF_RANGE', `The value of "options.maxBuffer" is out of range. Received ${mb}`, RangeError);
      }
    }
    if (opts.killSignal !== undefined && opts.killSignal !== null) {
      const ks = opts.killSignal;
      const sigTable = getKnownSignalTable();
      if (typeof ks === 'string') {
        const up = ks.toUpperCase();
        if (!Object.prototype.hasOwnProperty.call(sigTable, up)) {
          throw makeCpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`);
        }
        opts.killSignal = up;
      } else if (typeof ks === 'number') {
        let found = false;
        if (Number.isInteger(ks) && ks > 0) {
          for (const k of Object.keys(sigTable)) {
            if (sigTable[k] === ks) { found = true; break; }
          }
        }
        if (!found) throw makeCpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`);
      } else {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.killSignal" property must be of type string or number.');
      }
    }
    if (opts.serialization !== undefined && opts.serialization !== 'json' && opts.serialization !== 'advanced') {
      const utilMod = builtins['node:util'] || builtins.util;
      const rec = utilMod && typeof utilMod.inspect === 'function' ? utilMod.inspect(opts.serialization) : String(opts.serialization);
      throw makeCpErr('ERR_INVALID_ARG_VALUE', `The argument 'options.serialization' must be one of: undefined, 'json', 'advanced'. Received ${rec}`);
    }
    if (typeof opts.stdio === 'string') {
      if (opts.stdio !== 'pipe' && opts.stdio !== 'ignore' && opts.stdio !== 'inherit' && opts.stdio !== 'overlapped') {
        throw makeCpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio' is invalid. Received '${opts.stdio}'`);
      }
    } else if (Array.isArray(opts.stdio)) {
      let ipcCount = 0;
      for (let i = 0; i < opts.stdio.length; i++) {
        const s = opts.stdio[i];
        if (s === 'ipc') ipcCount++;
        else if (typeof s === 'string' && s !== 'pipe' && s !== 'ignore' && s !== 'inherit' && s !== 'overlapped') {
          throw makeCpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio[${i}]' is invalid. Received '${s}'`);
        }
      }
      if (ipcCount > 1) {
        throw makeCpErr('ERR_IPC_ONE_PIPE', 'Child process can have only one IPC pipe', Error);
      }
      if (fs && typeof fs.fstatSync === 'function') {
        for (let i = 0; i < opts.stdio.length; i++) {
          const s = opts.stdio[i];
          if (typeof s === 'number' && Number.isInteger(s) && s > 2) {
            try {
              fs.fstatSync(s);
            } catch (fdErr) {
              if (fdErr && fdErr.code === 'EBADF') {
                const e = new Error('spawn EBADF');
                e.code = 'EBADF';
                e.errno = -9;
                e.syscall = 'spawn';
                throw e;
              }
            }
          }
        }
      }
    }
    return { command, args: normArgs, opts };
  }

  let nodeSpawnIpcSeq = 0;
  function nodeSpawn(command, args, options) {
    const validated = validateSpawnArgsAndOptions(command, args, options);
    const rawArgs = validated.args.map(String);
    const opts = validated.opts;
    if (opts.env && typeof opts.env === 'object') {
      const flatEnv = {};
      for (const k in opts.env) {
        const v = opts.env[k];
        if (v !== undefined) flatEnv[k] = String(v);
      }
      opts.env = flatEnv;
    }
    if (opts.stdio === undefined && opts.stdin === undefined) {
      opts.stdin = 'pipe';
    }
    let resolvedCwd = undefined;
    if (opts.cwd !== undefined && opts.cwd !== null && opts.cwd !== '') {
      if (typeof opts.cwd === 'object' && typeof URL === 'function' && opts.cwd instanceof URL) {
        const urlMod = builtins['node:url'] || builtins.url;
        if (urlMod && typeof urlMod.fileURLToPath === 'function') {
          resolvedCwd = urlMod.fileURLToPath(opts.cwd);
        } else {
          resolvedCwd = String(opts.cwd);
        }
      } else {
        resolvedCwd = String(opts.cwd);
      }
      opts.cwd = resolvedCwd;
    } else {
      delete opts.cwd;
    }

    const argv = opts.shell
      ? [typeof opts.shell === 'string' ? opts.shell : '/bin/sh', '-c', rawArgs.length > 0 ? String(command) + ' ' + rawArgs.join(' ') : String(command)]
      : [String(command)].concat(rawArgs);

    const ee = new EventEmitter();
    const _spawnAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
    const _spawnAlsSnap = (_spawnAls && typeof _spawnAls._hasActiveContext === 'function' && _spawnAls._hasActiveContext()) ? _spawnAls.snapshot() : null;
    if (_spawnAlsSnap) {
      const _origSpawnEmit = ee.emit;
      ee.emit = function emit(...args) { return _spawnAlsSnap.call(this, _origSpawnEmit, ...args); };
    }
    ee.spawnfile = argv[0];
    ee.spawnargs = opts.argv0 !== undefined ? [String(opts.argv0)].concat(argv.slice(1)) : argv.slice();
    ee.exitCode = null;
    ee.signalCode = null;
    ee.killed = false;
    ee.connected = false;

    const fsMod = builtins['node:fs'] || builtins.fs;
    if (resolvedCwd !== undefined && fsMod && typeof fsMod.existsSync === 'function' && !fsMod.existsSync(resolvedCwd)) {
      ee.pid = undefined;
      ee.stdin = createWritablePipe(-1);
      ee.stdout = createPipeStream(-1);
      ee.stderr = createPipeStream(-1);
      ee.stdio = [ee.stdin, ee.stdout, ee.stderr];
      ee.kill = function () { ee.killed = true; return false; };
      ee.unref = function () {};
      ee.ref = function () {};
      queueMicrotask(() => {
        const err = makeSpawnError('ENOENT', -2, String(command), rawArgs);
        ee.exitCode = -1;
        ee.emit('error', err);
        ee.emit('exit', -1, null);
        ee.emit('close', -1, null);
      });
      return ee;
    }

    const wantsIpc = Array.isArray(opts.stdio) && opts.stdio.indexOf('ipc') !== -1;
    let ipcServer = null;
    let ipcSocket = null;
    let ipcSockPath = null;
    let ipcConnected = false;
    const pendingIpcOut = [];
    let ipcRecvBuf = '';
    const existingIpcEnv = opts.env && opts.env.HOME_IPC_SOCKET;
    const useAdvIpc = opts.serialization === 'advanced';
    let pendingIpcMsgs = 0;
    if (wantsIpc && !existingIpcEnv) {
      const netMod = builtins['node:net'] || builtins.net;
      const osMod = builtins['node:os'] || builtins.os;
      if (netMod && typeof netMod.createServer === 'function' && osMod && pathMod) {
        ipcSockPath = pathMod.join(osMod.tmpdir(), `home-ipc-${process.pid}-${Date.now()}-${++nodeSpawnIpcSeq}.sock`);
        try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {}
        ipcConnected = true;
        const ipcExtraEnv = { HOME_IPC_SOCKET: ipcSockPath };
        if (useAdvIpc) ipcExtraEnv.HOME_IPC_SERIALIZATION = 'advanced';
        opts.env = Object.assign({}, opts.env || process.env, ipcExtraEnv);
        const cleanupIpc = () => {
          if (ipcSocket) { try { ipcSocket.destroy(); } catch {} ipcSocket = null; }
          if (ipcServer) { try { ipcServer.close(); } catch {} ipcServer = null; }
          if (ipcSockPath) { try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {} ipcSockPath = null; }
        };
        ipcServer = netMod.createServer((sock) => {
          ipcSocket = sock;
          sock.on('error', () => {});
          while (pendingIpcOut.length > 0) {
            const item = pendingIpcOut.shift();
            try { sock.write(item.payload, item.cb); } catch (err) { if (item.cb) item.cb(err); }
          }
          const ipcChunks = [];
          let advNeed = -1;
          let advAvail = 0;
          const consumeAdv = (n) => {
            if (n === 0) return BufferCtor.alloc(0);
            if (ipcChunks.length === 1 && ipcChunks[0].byteLength === n) {
              advAvail -= n;
              return ipcChunks.pop();
            }
            const out = BufferCtor.allocUnsafe(n);
            let off = 0;
            while (off < n) {
              const head = ipcChunks[0];
              const take = Math.min(n - off, head.byteLength);
              head.copy(out, off, 0, take);
              off += take;
              if (take === head.byteLength) ipcChunks.shift();
              else ipcChunks[0] = head.subarray(take);
            }
            advAvail -= n;
            return out;
          };
          sock.on('data', (chunk) => {
            const b = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk);
            if (useAdvIpc) {
              if (b.byteLength === 0) return;
              ipcChunks.push(b);
              advAvail += b.byteLength;
              const v8Mod = builtins['node:v8'] || builtins.v8;
              while (true) {
                if (advNeed === -1) {
                  if (advAvail < 4) break;
                  const hdr = consumeAdv(4);
                  advNeed = hdr.readUInt32BE(0);
                }
                if (advAvail < advNeed) break;
                const msgBuf = consumeAdv(advNeed);
                advNeed = -1;
                let parsed;
                try {
                  parsed = v8Mod && typeof v8Mod.deserialize === 'function'
                    ? v8Mod.deserialize(msgBuf)
                    : JSON.parse(msgBuf.toString('utf8'));
                } catch { continue; }
                const msgToEmit = parsed;
                const schedIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                  ? globalThis.process.nextTick
                  : queueMicrotask;
                pendingIpcMsgs++;
                schedIpc(() => { pendingIpcMsgs--; ee.emit('message', msgToEmit); });
              }
              return;
            }
            let pos = 0;
            let nl;
            while ((nl = b.indexOf(0x0a, pos)) !== -1) {
              let lineBuf;
              if (ipcChunks.length === 0) {
                lineBuf = b.subarray(pos, nl);
              } else {
                if (nl > pos) ipcChunks.push(b.subarray(pos, nl));
                lineBuf = BufferCtor.concat(ipcChunks);
                ipcChunks.length = 0;
              }
              pos = nl + 1;
              if (lineBuf.length === 0) continue;
              let parsed;
              try {
                parsed = JSON.parse(lineBuf.toString('utf8'));
              } catch { continue; }
              const msgToEmit = parsed;
              const schedIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                ? globalThis.process.nextTick
                : queueMicrotask;
              pendingIpcMsgs++;
              schedIpc(() => { pendingIpcMsgs--; ee.emit('message', msgToEmit); });
            }
            if (pos < b.length) ipcChunks.push(pos === 0 ? b : b.subarray(pos));
          });
          sock.on('close', () => {
            if (ipcConnected) {
              ipcConnected = false;
              const schedClose = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                ? globalThis.process.nextTick
                : queueMicrotask;
              schedClose(() => { ee.emit('disconnect'); });
            }
            cleanupIpc();
          });
        });
        ipcServer.listen(ipcSockPath);
        ee._cleanupIpc = cleanupIpc;
        Object.defineProperty(ee, 'connected', {
          get() { return ipcConnected; },
          enumerable: true,
          configurable: true,
        });
        ee.send = function send(message, sendHandle, sendOpts, callback) {
          if (message === undefined) {
            const err = new TypeError('The "message" argument must be specified');
            err.code = 'ERR_MISSING_ARGS';
            throw err;
          }
          if (typeof message === 'symbol' || typeof message === 'function' || (!useAdvIpc && typeof message === 'bigint')) {
            const rec = typeof message === 'symbol' ? `type symbol (${String(message)})`
              : (typeof message === 'bigint' ? `type bigint (${message}n)` : `function ${message.name}`);
            const err = new TypeError(`The "message" argument must be one of type string, object, number, or boolean. Received ${rec}`);
            err.code = 'ERR_INVALID_ARG_TYPE';
            throw err;
          }
          const cb = typeof sendHandle === 'function' ? sendHandle
            : (typeof sendOpts === 'function' ? sendOpts : (typeof callback === 'function' ? callback : null));
          if (typeof sendHandle !== 'function' && typeof sendOpts !== 'function' && sendOpts !== undefined) {
            if (sendOpts === null || typeof sendOpts !== 'object') {
              const err = new TypeError('The "options" argument must be of type object.');
              err.code = 'ERR_INVALID_ARG_TYPE';
              throw err;
            }
            if (sendOpts.keepOpen !== undefined && typeof sendOpts.keepOpen !== 'boolean') {
              const err = new TypeError('The "options.keepOpen" property must be of type boolean.');
              err.code = 'ERR_INVALID_ARG_TYPE';
              throw err;
            }
          }
          if (!ipcConnected) {
            const err = new Error('Channel closed');
            err.code = 'ERR_IPC_CHANNEL_CLOSED';
            const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
            if (cb) { sched(() => cb(err)); return false; }
            sched(() => ee.emit('error', err));
            return false;
          }
          let payload;
          if (useAdvIpc) {
            const v8Mod = builtins['node:v8'] || builtins.v8;
            const rawSer = v8Mod && typeof v8Mod.serialize === 'function'
              ? v8Mod.serialize(message)
              : BufferCtor.from(JSON.stringify(message), 'utf8');
            const serBuf = BufferCtor.isBuffer(rawSer) ? rawSer : BufferCtor.from(rawSer.buffer, rawSer.byteOffset, rawSer.byteLength);
            const frame = BufferCtor.allocUnsafe(4 + serBuf.byteLength);
            frame.writeUInt32BE(serBuf.byteLength, 0);
            serBuf.copy(frame, 4);
            payload = frame;
          } else {
            payload = JSON.stringify(message) + '\n';
          }
          if (ipcSocket) {
            try { ipcSocket.write(payload, cb || undefined); } catch (err) { if (cb) cb(err); return false; }
          } else {
            pendingIpcOut.push({ payload, cb });
          }
          return true;
        };
        ee.disconnect = function disconnect() {
          if (!ipcConnected) {
            const err = new Error('IPC channel is already disconnected');
            err.code = 'ERR_IPC_DISCONNECTED';
            throw err;
          }
          ipcConnected = false;
          if (ipcSocket) { try { ipcSocket.end(); } catch {} ipcSocket = null; }
          cleanupIpc();
          const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
          sched(() => ee.emit('disconnect'));
        };
      }
    }

    const info = spawnAsyncCore(argv, opts);

    if (info.error) {
      ipcConnected = false;
      if (ee._cleanupIpc) ee._cleanupIpc();
      ee.pid = undefined;
      ee.exitCode = null;
      ee.signalCode = null;
      ee.killed = false;
      if (info.error === 'EMFILE' || info.error === 'ENFILE') {
        ee.stdin = undefined;
        ee.stdout = undefined;
        ee.stderr = undefined;
        ee.stdio = undefined;
      } else {
        const stdioOpt = opts.stdio;
        const wantsIn = stdioOpt === undefined || stdioOpt === 'pipe' || (Array.isArray(stdioOpt) && (stdioOpt[0] === undefined || stdioOpt[0] === 'pipe'));
        const wantsOut = stdioOpt === undefined || stdioOpt === 'pipe' || (Array.isArray(stdioOpt) && (stdioOpt[1] === undefined || stdioOpt[1] === 'pipe'));
        const wantsErr = stdioOpt === undefined || stdioOpt === 'pipe' || (Array.isArray(stdioOpt) && (stdioOpt[2] === undefined || stdioOpt[2] === 'pipe'));
        ee.stdin = wantsIn ? createWritablePipe(-1) : null;
        ee.stdout = wantsOut ? createPipeStream(-1) : null;
        ee.stderr = wantsErr ? createPipeStream(-1) : null;
        ee.stdio = [ee.stdin, ee.stdout, ee.stderr];
      }
      ee.kill = function () { return false; };
      ee.unref = function () {};
      ee.ref = function () {};
      const err = makeSpawnError(info.error, info.errno, String(command), rawArgs);
      setImmediate(() => ee.emit('error', err));
      return ee;
    }

    ee.pid = info.pid;
    ee.stdin = info.stdinFd >= 0 ? createWritablePipe(info.stdinFd) : null;
    const rawStdoutPipe = info.stdoutFd >= 0 ? createPipeStream(info.stdoutFd) : null;
    const rawStderrPipe = info.stderrFd >= 0 ? createPipeStream(info.stderrFd) : null;
    if (rawStdoutPipe && info.outTargetFd >= 0) {
      const targetFd = info.outTargetFd;
      rawStdoutPipe.on('data', (chunk) => {
        const fsMod = builtins && builtins.fs;
        if (fsMod && typeof fsMod.writeSync === 'function') {
          try { fsMod.writeSync(targetFd, chunk); } catch {}
        }
      });
      ee.stdout = null;
    } else {
      ee.stdout = rawStdoutPipe;
    }
    if (rawStderrPipe && info.errTargetFd >= 0) {
      const targetFd = info.errTargetFd;
      rawStderrPipe.on('data', (chunk) => {
        const fsMod = builtins && builtins.fs;
        if (fsMod && typeof fsMod.writeSync === 'function') {
          try { fsMod.writeSync(targetFd, chunk); } catch {}
        }
      });
      ee.stderr = null;
    } else {
      ee.stderr = rawStderrPipe;
    }
    ee.stdio = [ee.stdin, ee.stdout, ee.stderr];
    const extraParentSockets = [];
    if (Array.isArray(opts.stdio) && opts.stdio.length > 3) {
      while (ee.stdio.length < opts.stdio.length) ee.stdio.push(null);
    }
    if (Array.isArray(info.extraPipePairs) && info.extraPipePairs.length > 0) {
      const netMod = builtins && (builtins.net || builtins['node:net']);
      for (let i = 0; i < info.extraPipePairs.length; i++) {
        const pair = info.extraPipePairs[i];
        while (ee.stdio.length <= pair.index) ee.stdio.push(null);
        if (netMod && typeof netMod.Socket === 'function') {
          try {
            const s = new netMod.Socket({ fd: pair.parentFd, readable: true, writable: true });
            if (typeof s.unref === 'function') s.unref();
            ee.stdio[pair.index] = s;
            extraParentSockets.push(s);
          } catch {
            const ipcSocks = globalThis.__home_tool_ipc_sockets;
            if (ipcSocks && typeof ipcSocks.close === 'function') {
              try { ipcSocks.close(pair.parentFd); } catch {}
            }
          }
        } else {
          const ipcSocks = globalThis.__home_tool_ipc_sockets;
          if (ipcSocks && typeof ipcSocks.close === 'function') {
            try { ipcSocks.close(pair.parentFd); } catch {}
          }
        }
      }
    }

    if (info.detached) {
      ee.kill = function (sig) {
        ee.killed = true;
        if (ee.pid > 0) killNative(ee.pid, toSignalNumber(sig));
        return true;
      };
      ee.unref = function () {};
      ee.ref = function () {};
      setImmediate(() => ee.emit('spawn'));
      return ee;
    }

    let timeoutTimer = null;
    let onAbort = null;
    let lastKillSig = null;
    let exitEmitted = false;
    let deferredClose = null;
    const clearAux = () => {
      if (timeoutTimer) { clearTimeout(timeoutTimer); timeoutTimer = null; }
      if (opts.signal && onAbort && typeof opts.signal.removeEventListener === 'function') {
        try { opts.signal.removeEventListener('abort', onAbort); } catch {}
      }
      for (let i = 0; i < extraParentSockets.length; i++) {
        try { if (!extraParentSockets[i].destroyed) extraParentSockets[i].destroy(); } catch {}
      }
      extraParentSockets.length = 0;
    };
    const record = {
      pid: info.pid,
      _exited: false,
      _exitCode: null,
      _signalCode: null,
      _signalNumber: 0,
      _referenced: true,
      _stdoutPipe: rawStdoutPipe,
      _stderrPipe: rawStderrPipe,
      _onExit(code, sig) {
        clearAux();
        if (sig === null && lastKillSig && code === 128 + lastKillSig.num) {
          code = null;
          sig = lastKillSig.name;
          record._exitCode = null;
          record._signalCode = sig;
        } else if (sig === null && command === process.execPath && (code === 130 || code === 143)) {
          sig = code === 130 ? 'SIGINT' : 'SIGTERM';
          code = null;
          record._exitCode = null;
          record._signalCode = sig;
        }
        ee.exitCode = code;
        ee.signalCode = sig;
        const extIpc = ee._homeIpcState;
        const getIpcSock = () => ipcSocket || (extIpc && extIpc.socket) || null;
        const getPendingMsgs = () => pendingIpcMsgs + (extIpc ? extIpc.pending : 0);
        const hadIpc = Boolean((wantsIpc && !existingIpcEnv) || extIpc);
        const drainIpcSock = (limit) => {
          if (typeof globalThis.__home_tool_net_pump !== 'function') return;
          for (let d = 0; d < limit; d++) {
            const s = getIpcSock();
            if (!s || s.destroyed || s.readableEnded) break;
            let bits = 0;
            try { bits = globalThis.__home_tool_net_pump(); } catch { break; }
            if (!(bits & 2)) break;
          }
        };
        drainIpcSock(64);
        if (ee.stdin && typeof ee.stdin.destroy === 'function') ee.stdin.destroy();
        const schedExit = (globalThis.process && typeof globalThis.process.nextTick === 'function')
          ? globalThis.process.nextTick
          : queueMicrotask;
        const emitExitNow = () => {
          drainIpcSock(16);
          if (getPendingMsgs() > 0) {
            schedExit(emitExitNow);
            return;
          }
          ipcConnected = false;
          if (ee._cleanupIpc) ee._cleanupIpc();
          exitEmitted = true;
          ee.emit('exit', code, sig);
          if (deferredClose) {
            const dc = deferredClose;
            deferredClose = null;
            ee.emit('close', dc[0], dc[1]);
          }
        };
        if (hadIpc) {
          queueMicrotask(() => {
            drainIpcSock(16);
            schedExit(emitExitNow);
          });
        } else {
          emitExitNow();
        }
      },
      _onClose(code, sig) {
        if (!exitEmitted && ((wantsIpc && !existingIpcEnv) || ee._homeIpcState)) {
          deferredClose = [code, sig];
          return;
        }
        ee.emit('close', code, sig);
      },
    };
    activeChildren.push(record);

    ee.kill = function (sig) {
      ee.killed = true;
      const sigNum = toSignalNumber(sig);
      const sigName = typeof sig === 'string' ? sig.toUpperCase() : (SIGNAL_NAMES[sigNum] || 'SIGTERM');
      lastKillSig = { num: sigNum, name: sigName };
      if (ee.pid > 0 && !record._exited) killNative(ee.pid, sigNum);
      return true;
    };
    if (typeof Symbol.dispose === 'symbol') {
      ee[Symbol.dispose] = function () {
        if (!ee.killed) ee.kill();
      };
    }
    ee.unref = function () { record._referenced = false; };
    ee.ref = function () { record._referenced = true; };
    if (opts.timeout > 0) {
      timeoutTimer = setTimeout(() => { ee.kill(opts.killSignal || 'SIGTERM'); }, opts.timeout);
      if (timeoutTimer && typeof timeoutTimer.unref === 'function') timeoutTimer.unref();
    }
    if (opts.signal) {
      const makeAbortErr = () => {
        const e = new Error('The operation was aborted');
        e.name = 'AbortError';
        e.code = 'ABORT_ERR';
        if (opts.signal.reason !== undefined) e.cause = opts.signal.reason;
        return e;
      };
      onAbort = () => {
        ee.kill(opts.killSignal || 'SIGTERM');
        ee.emit('error', makeAbortErr());
      };
      if (opts.signal.aborted) queueMicrotask(onAbort);
      else if (typeof opts.signal.addEventListener === 'function') opts.signal.addEventListener('abort', onAbort, { once: true });
    }
    setImmediate(() => ee.emit('spawn'));
    return ee;
  }

  if (childProc) {
    if (fullAppMode && typeof childProc.spawnSync === 'function') {
      const origSpawnSync = childProc.spawnSync.bind(childProc);
      function normalizeStdioSync(stdio) {
        if (stdio === undefined || stdio === null) return ['pipe', 'pipe', 'pipe'];
        if (typeof stdio === 'string') return [stdio, stdio, stdio];
        if (Array.isArray(stdio)) {
          return [
            stdio[0] === 'inherit' || stdio[0] === 'ignore' ? stdio[0] : 'pipe',
            stdio[1] === 'inherit' || stdio[1] === 'ignore' ? stdio[1] : 'pipe',
            stdio[2] === 'inherit' || stdio[2] === 'ignore' ? stdio[2] : 'pipe',
          ];
        }
        return ['pipe', 'pipe', 'pipe'];
      }
      childProc.spawnSync = function spawnSync(command, args, options) {
        const validated = validateSpawnArgsAndOptions(command, args, options);
        const opts = validated.opts;
        let cmd = String(validated.command);
        let argv = validated.args.map(String);
        if (opts.shell) {
          const plat = globalThis.process && globalThis.process.platform;
          const defaultShell = plat === 'win32'
            ? ((globalThis.process.env && (globalThis.process.env.comspec || globalThis.process.env.COMSPEC)) || 'cmd.exe')
            : (plat === 'android' ? '/system/bin/sh' : '/bin/sh');
          const shellBin = typeof opts.shell === 'string' ? opts.shell : defaultShell;
          const full = argv.length ? cmd + ' ' + argv.join(' ') : cmd;
          cmd = shellBin;
          argv = plat === 'win32' ? ['/d', '/s', '/c', full] : ['-c', full];
        }
        const nativeOpts = {
          stdio: normalizeStdioSync(opts.stdio),
        };
        if (opts.cwd !== undefined && opts.cwd !== null) {
          if (typeof opts.cwd === 'object' && typeof URL === 'function' && opts.cwd instanceof URL) {
            const urlMod = builtins['node:url'] || builtins.url;
            nativeOpts.cwd = (urlMod && typeof urlMod.fileURLToPath === 'function') ? urlMod.fileURLToPath(opts.cwd) : String(opts.cwd);
          } else {
            nativeOpts.cwd = String(opts.cwd);
          }
        }
        if (opts.env !== undefined && opts.env !== null) nativeOpts.env = normalizeEnv(opts.env);
        if (opts.timeout !== undefined && opts.timeout !== null) nativeOpts.timeout = opts.timeout;
        if (opts.killSignal !== undefined && opts.killSignal !== null) nativeOpts.killSignal = opts.killSignal;
        if (opts.input !== undefined && opts.input !== null) {
          nativeOpts.input = typeof opts.input === 'string' ? BufferCtor.from(opts.input, 'utf8') : toUint8(opts.input);
        }
        if (opts.maxBuffer !== undefined && opts.maxBuffer !== null) {
          const mb = Number(opts.maxBuffer);
          nativeOpts.maxBuffer = Number.isFinite(mb) ? Math.min(Math.max(0, Math.trunc(mb)), 16 * 1024 * 1024) : 16 * 1024 * 1024;
        }
        const res = origSpawnSync(cmd, argv, nativeOpts);
        const enc = opts.encoding;
        if (enc && enc !== 'buffer') {
          if (res.stdout && typeof res.stdout !== 'string') res.stdout = BufferCtor.from(res.stdout).toString(enc);
          if (res.stderr && typeof res.stderr !== 'string') res.stderr = BufferCtor.from(res.stderr).toString(enc);
          if (Array.isArray(res.output)) {
            if (res.output[1] && typeof res.output[1] !== 'string') res.output[1] = res.stdout;
            if (res.output[2] && typeof res.output[2] !== 'string') res.output[2] = res.stderr;
          }
        }
        return res;
      };
      childProc.execFileSync = function execFileSync(file, args, options) {
        if (args && !Array.isArray(args) && typeof args === 'object') {
          options = args;
          args = [];
        }
        const opts = options || {};
        const res = childProc.spawnSync(file, args || [], opts);
        if (res.error) {
          if (res.error.stdout === undefined) res.error.stdout = res.stdout;
          if (res.error.stderr === undefined) res.error.stderr = res.stderr;
          if (res.error.output === undefined) res.error.output = res.output;
          if (res.error.status === undefined) res.error.status = res.status;
          if (res.error.signal === undefined) res.error.signal = res.signal;
          if (res.error.pid === undefined) res.error.pid = res.pid;
          throw res.error;
        }
        if (res.status !== 0 || res.signal) {
          const stderrText = res.stderr ? (typeof res.stderr === 'string' ? res.stderr : BufferCtor.from(res.stderr).toString('utf8')) : '';
          const cmdLabel = (args && args.length > 0) ? `${file} ${args.join(' ')}` : String(file);
          const msg = stderrText ? `Command failed: ${cmdLabel}\n${stderrText}` : `Command failed: ${cmdLabel}`;
          const err = new Error(msg);
          err.pid = res.pid;
          err.status = res.status;
          err.signal = res.signal;
          err.stdout = res.stdout;
          err.stderr = res.stderr;
          err.output = res.output;
          throw err;
        }
        return res.stdout !== null && res.stdout !== undefined
          ? res.stdout
          : (opts.encoding && opts.encoding !== 'buffer' ? '' : BufferCtor.alloc(0));
      };
      childProc.execSync = function execSync(command, options) {
        const opts = options || {};
        const shellBin = typeof opts.shell === 'string' ? opts.shell : '/bin/sh';
        const cmdStr = String(command);
        let shellCmd = cmdStr;
        if (opts.timeout > 0) {
          const trimmed = cmdStr.trim();
          const unquoted = trimmed.replace(/"(?:\\.|[^"\\])*"|'(?:[^']*)'/g, '');
          if (/^["'/$]/.test(trimmed) && !/[;&|\n<>`]/.test(unquoted)) {
            shellCmd = `exec ${cmdStr}`;
          }
        }
        const effOpts = Object.assign({}, opts, { shell: false, _origCmd: cmdStr });
        try {
          return childProc.execFileSync(shellBin, ['-c', shellCmd], effOpts);
        } catch (err) {
          if (err && typeof err.message === 'string' && err.message.startsWith('Command failed: ')) {
            err.message = `Command failed: ${cmdStr}`;
          }
          throw err;
        }
      };
    }

    if (typeof childProc.spawn !== 'function' || fullAppMode) {
      childProc.spawn = nodeSpawn;
    }
    if (typeof childProc.execFile !== 'function' || fullAppMode) {
      childProc.execFile = function execFile(file, args, options, callback) {
        if (typeof file !== 'string') {
          throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "file" argument must be of type string.');
        }
        if (file.length === 0) {
          throw makeCpErr('ERR_INVALID_ARG_VALUE', 'The argument "file" cannot be empty.');
        }
        if (typeof args === 'function') {
          callback = args;
          args = [];
          options = {};
        } else if (Array.isArray(args)) {
          if (typeof options === 'function') {
            callback = options;
            options = {};
          } else {
            if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
            }
            if (callback !== undefined && callback !== null && typeof callback !== 'function') {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
            }
          }
        } else if (args === undefined || args === null) {
          args = [];
          if (typeof options === 'function') {
            callback = options;
            options = {};
          } else {
            if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
            }
            if (callback !== undefined && callback !== null && typeof callback !== 'function') {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
            }
          }
        } else if (typeof args === 'object') {
          const maybeCb = options;
          options = args;
          args = [];
          if (typeof maybeCb === 'function') {
            callback = maybeCb;
          } else if (maybeCb !== undefined && maybeCb !== null) {
            throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
          } else {
            callback = undefined;
          }
        } else {
          throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "args" argument must be an instance of Array.');
        }
        const _efAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
        if (typeof callback === 'function' && _efAls && typeof _efAls._hasActiveContext === 'function' && _efAls._hasActiveContext()) callback = _efAls.bind(callback);
        const opts = options || {};
        const signal = opts.signal;
        if (signal !== undefined) {
          if (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function') {
            const err = new TypeError('The "options.signal" property must be an instance of AbortSignal.');
            err.code = 'ERR_INVALID_ARG_TYPE';
            throw err;
          }
        }
        if (opts.timeout !== undefined && opts.timeout !== null) {
          const t = opts.timeout;
          if (typeof t !== 'number') {
            throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.timeout" property must be of type number.');
          }
          if (!Number.isInteger(t) || t < 0 || t > 0xffffffff) {
            throw makeCpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${t}`, RangeError);
          }
        }
        const killSignal = opts.killSignal !== undefined ? opts.killSignal : 'SIGTERM';
        const maxBuffer = opts.maxBuffer !== undefined ? opts.maxBuffer : (1024 * 1024);
        const makeAbortErr = (sig) => {
          const e = sig && sig.reason !== undefined
            ? new Error('The operation was aborted', { cause: sig.reason })
            : new Error('The operation was aborted');
          e.name = 'AbortError';
          e.code = 'ABORT_ERR';
          return e;
        };
        const cmdStr = opts._origCmd !== undefined ? opts._origCmd : `${file}${(args && args.length) ? ' ' + args.join(' ') : ''}`;
        const child = nodeSpawn(file, args || [], Object.assign({}, opts, { stdio: ['ignore', 'pipe', 'pipe'], timeout: 0, signal: undefined }));
        const hasExplicitEnc = Object.prototype.hasOwnProperty.call(opts, 'encoding');
        const rawEnc = hasExplicitEnc ? opts.encoding : 'utf8';
        const streamEnc = (typeof rawEnc === 'string' && rawEnc !== 'buffer' && rawEnc.length > 0 && typeof BufferCtor.isEncoding === 'function' && BufferCtor.isEncoding(rawEnc)) ? rawEnc : null;
        if (streamEnc) {
          if (child.stdout && typeof child.stdout.setEncoding === 'function') child.stdout.setEncoding(streamEnc);
          if (child.stderr && typeof child.stderr.setEncoding === 'function') child.stderr.setEncoding(streamEnc);
        }
        const outChunks = [];
        const errChunks = [];
        let outBytes = 0;
        let errBytes = 0;
        let maxBufStream = null;
        let settled = false;
        let killedByTimeout = false;
        let timer = null;
        let onAbort = null;
        const cleanup = () => {
          if (timer) { clearTimeout(timer); timer = null; }
          if (signal && onAbort && typeof signal.removeEventListener === 'function') {
            try { signal.removeEventListener('abort', onAbort); } catch {}
            onAbort = null;
          }
        };
        const finishWithErr = (err) => {
          if (settled) return;
          settled = true;
          cleanup();
          if (typeof callback === 'function') {
            const outBuf = BufferCtor.from(concatUint8(outChunks));
            const errBuf = BufferCtor.from(concatUint8(errChunks));
            const stdout = streamEnc ? outBuf.toString(streamEnc) : outBuf;
            const stderr = streamEnc ? errBuf.toString(streamEnc) : errBuf;
            if (err && typeof err === 'object') {
              if (err.cmd === undefined) err.cmd = cmdStr;
              if (err.stdout === undefined) err.stdout = stdout;
              if (err.stderr === undefined) err.stderr = stderr;
            }
            callback(err, stdout, stderr);
          }
        };
        const closeChildPipes = () => {
          if (child.stdout && typeof child.stdout.destroy === 'function') { try { child.stdout.destroy(); } catch {} }
          if (child.stderr && typeof child.stderr.destroy === 'function') { try { child.stderr.destroy(); } catch {} }
        };
        if (signal) {
          onAbort = () => {
            try { child.kill(killSignal); } catch {}
            closeChildPipes();
            if (typeof child.unref === 'function') { try { child.unref(); } catch {} }
            finishWithErr(makeAbortErr(signal));
          };
          if (signal.aborted) {
            queueMicrotask(onAbort);
          } else {
            signal.addEventListener('abort', onAbort, { once: true });
          }
        }
        if (child.stdout) {
          child.stdout.on('data', (c) => {
            if (maxBufStream) return;
            const bytes = typeof c === 'string' ? BufferCtor.from(c, streamEnc || 'utf8') : toUint8(c);
            outChunks.push(bytes);
            outBytes += bytes.byteLength;
            if (outBytes > maxBuffer) {
              maxBufStream = 'stdout';
              try { child.kill(killSignal); } catch {}
              closeChildPipes();
            }
          });
        }
        if (child.stderr) {
          child.stderr.on('data', (c) => {
            if (maxBufStream) return;
            const bytes = typeof c === 'string' ? BufferCtor.from(c, streamEnc || 'utf8') : toUint8(c);
            errChunks.push(bytes);
            errBytes += bytes.byteLength;
            if (errBytes > maxBuffer) {
              maxBufStream = 'stderr';
              try { child.kill(killSignal); } catch {}
              closeChildPipes();
            }
          });
        }
        if (opts.timeout > 0) {
          timer = setTimeout(() => {
            timer = null;
            killedByTimeout = true;
            try { child.kill(killSignal); } catch {}
            closeChildPipes();
          }, opts.timeout);
          if (timer && typeof timer.unref === 'function') timer.unref();
        }
        child.on('exit', () => {
          if (killedByTimeout || maxBufStream) {
            setImmediate(closeChildPipes);
          }
        });
        child.on('error', (err) => {
          finishWithErr(err);
        });
        child.on('close', (code, sig) => {
          if (settled) return;
          settled = true;
          cleanup();
          if (typeof callback !== 'function') return;
          const outBuf = BufferCtor.from(concatUint8(outChunks));
          const errBuf = BufferCtor.from(concatUint8(errChunks));
          const effOutEnc = streamEnc || (child.stdout && child.stdout._encoding) || null;
          const effErrEnc = streamEnc || (child.stderr && child.stderr._encoding) || null;
          const stdout = effOutEnc ? outBuf.toString(effOutEnc) : outBuf;
          const stderr = effErrEnc ? errBuf.toString(effErrEnc) : errBuf;
          if (maxBufStream || outBuf.byteLength > maxBuffer || errBuf.byteLength > maxBuffer) {
            const which = maxBufStream || (outBuf.byteLength > maxBuffer ? 'stdout' : 'stderr');
            const truncStdout = effOutEnc
              ? (stdout.length > maxBuffer ? stdout.slice(0, maxBuffer) : stdout)
              : (outBuf.byteLength > maxBuffer ? outBuf.subarray(0, maxBuffer) : outBuf);
            const truncStderr = effErrEnc
              ? (stderr.length > maxBuffer ? stderr.slice(0, maxBuffer) : stderr)
              : (errBuf.byteLength > maxBuffer ? errBuf.subarray(0, maxBuffer) : errBuf);
            const err = new RangeError(`${which} maxBuffer length exceeded`);
            err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
            err.stdout = truncStdout;
            err.stderr = truncStderr;
            callback(err, truncStdout, truncStderr);
            return;
          }
          if (code === 0 && !sig && !killedByTimeout) {
            callback(null, stdout, stderr);
          } else {
            const err = new Error(`Command failed: ${cmdStr}${stderr ? '\n' + stderr : ''}`);
            err.killed = Boolean(child.killed || sig || killedByTimeout);
            let errCode = (sig || killedByTimeout) ? null : code;
            if (typeof errCode === 'number' && errCode < 0) {
              const utilMod = builtins['node:util'] || builtins.util;
              if (utilMod && typeof utilMod.getSystemErrorName === 'function') {
                try { errCode = utilMod.getSystemErrorName(errCode); } catch {}
              }
            }
            err.code = errCode;
            err.signal = sig || (killedByTimeout ? killSignal : null);
            err.cmd = cmdStr;
            err.stdout = stdout;
            err.stderr = stderr;
            callback(err, stdout, stderr);
          }
        });
        return child;
      };
    }
    if (typeof childProc.exec !== 'function' || fullAppMode) {
      childProc.exec = function exec(command, options, callback) {
        if (typeof options === 'function') { callback = options; options = {}; }
        const opts = options || {};
        const shellBin = typeof opts.shell === 'string' && opts.shell.length > 0 ? opts.shell : '/bin/sh';
        const cmdStr = String(command);
        let shellCmd = cmdStr;
        const trimmed = cmdStr.trim();
        const unquoted = trimmed.replace(/"(?:\\.|[^"\\])*"|'(?:[^']*)'/g, '');
        if (/^["'/$]/.test(trimmed) && !/[;&|\n<>`]/.test(unquoted)) {
          shellCmd = `exec ${cmdStr}`;
        }
        const effOpts = Object.assign({}, opts, { shell: false, _origCmd: cmdStr });
        return childProc.execFile(shellBin, ['-c', shellCmd], effOpts, callback);
      };
    }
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
          const fam = item.family || 'IPv4';
          result[item.name].push({
            address: item.address,
            netmask: fam === 'IPv6' ? (item.internal ? 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff' : 'ffff:ffff:ffff:ffff::') : (item.internal ? '255.0.0.0' : '255.255.255.0'),
            family: fam,
            mac: '00:00:00:00:00:00',
            internal: Boolean(item.internal),
            cidr: item.address + (fam === 'IPv6' ? (item.internal ? '/128' : '/64') : (item.internal ? '/8' : '/24')),
            ...(fam === 'IPv6' ? { scopeid: 0 } : {}),
          });
        }
        const loName = Object.keys(result).find((n) => /^lo\d*$/.test(n));
        if (loName && !result[loName].some((e) => e.family === 'IPv6')) {
          let hasLoopbackV6 = process.platform === 'darwin';
          if (process.platform === 'linux' && fs && typeof fs.readFileSync === 'function') {
            try {
              const v6Table = String(fs.readFileSync('/proc/net/if_inet6', 'utf8'));
              if (/00000000000000000000000000000001\s+\S+\s+\S+\s+\S+\s+\S+\s+lo\b/.test(v6Table)) hasLoopbackV6 = true;
            } catch {}
          }
          if (hasLoopbackV6) {
            result[loName].push({
              address: '::1',
              netmask: 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
              family: 'IPv6',
              mac: '00:00:00:00:00:00',
              internal: true,
              cidr: '::1/128',
              scopeid: 0,
            });
          }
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
    if (typeof processExecve === 'function') {
      process.execve = function execve(file, args, env) {
        const wt = builtins['node:worker_threads'] || builtins.worker_threads;
        if ((wt && wt.isMainThread === false) || (process.env && process.env.HOME_WORKER_THREAD_ID)) {
          const err = new TypeError('process.execve is not supported in workers');
          err.code = 'ERR_WORKER_UNSUPPORTED_OPERATION';
          throw err;
        }
        if (typeof file !== 'string') {
          const err = new TypeError('The "file" argument must be of type string.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        if (file.length === 0 || file.indexOf('\0') !== -1) {
          const err = new TypeError('The argument \'file\' must be a non-empty string without null bytes.');
          err.code = 'ERR_INVALID_ARG_VALUE';
          throw err;
        }
        let argvList;
        if (args === undefined) {
          argvList = [file];
        } else if (!Array.isArray(args)) {
          const err = new TypeError('The "args" argument must be an instance of Array.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        } else {
          argvList = [];
          for (let i = 0; i < args.length; i++) {
            const a = args[i];
            if (typeof a !== 'string' || a.indexOf('\0') !== -1) {
              const err = new TypeError('The argument \'args\' must contain only strings without null bytes.');
              err.code = 'ERR_INVALID_ARG_VALUE';
              throw err;
            }
            argvList.push(a);
          }
          if (argvList.length === 0) argvList.push(file);
        }
        let envObj;
        if (env === undefined) {
          envObj = process.env || {};
        } else if (env === null || typeof env !== 'object' || Array.isArray(env)) {
          const err = new TypeError('The "env" argument must be of type object.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        } else {
          envObj = env;
        }
        const envList = [];
        for (const k of Object.keys(envObj)) {
          const v = envObj[k];
          if (v === undefined) continue;
          if (env !== undefined && typeof v !== 'string') {
            const err = new TypeError(`The property 'env.${k}' must be of type string.`);
            err.code = 'ERR_INVALID_ARG_VALUE';
            throw err;
          }
          const sv = String(v);
          if (k.indexOf('\0') !== -1 || k.indexOf('=') !== -1 || sv.indexOf('\0') !== -1) {
            const err = new TypeError('The argument \'env\' must not contain null bytes.');
            err.code = 'ERR_INVALID_ARG_VALUE';
            throw err;
          }
          envList.push(`${k}=${sv}`);
        }
        const errCode = processExecve(file, JSON.stringify(argvList), JSON.stringify(envList)) || 'EIO';
        const msg = `process.execve failed with error code ${errCode}\n    at execve (node:internal/process/per_thread.js:1:1)\n`;
        try {
          if (process.stderr && typeof process.stderr.write === 'function') process.stderr.write(msg);
        } catch {}
        if (typeof process.exit === 'function') process.exit(134);
        throw makeErrnoError(errCode, 'execve', file);
      };
    }
    const ipcSockPath = process.env && process.env.HOME_IPC_SOCKET;
    const childAdvIpc = process.env && process.env.HOME_IPC_SERIALIZATION === 'advanced';
    if (ipcSockPath) {
      delete process.env.HOME_IPC_SOCKET;
      delete process.env.HOME_IPC_SERIALIZATION;
      const netMod = builtins['node:net'] || builtins.net;
      if (netMod && typeof netMod.createConnection === 'function') {
        const sock = netMod.createConnection(ipcSockPath);
        sock.on('error', () => {});
        let pendingIpcWrites = 0;
        const updateIpcRef = () => {
          const msgCount = typeof process.listenerCount === 'function' ? process.listenerCount('message') : 0;
          const discCount = typeof process.listenerCount === 'function' ? process.listenerCount('disconnect') : 0;
          if (msgCount > 0 || discCount > 0 || pendingIpcWrites > 0) { if (typeof sock.ref === 'function') sock.ref(); }
          else { if (typeof sock.unref === 'function') sock.unref(); }
        };
        updateIpcRef();
        if (typeof process.on === 'function') {
          process.on('newListener', (ev) => {
            if ((ev === 'message' || ev === 'disconnect') && typeof sock.ref === 'function') sock.ref();
          });
          process.on('removeListener', (ev) => {
            if (ev === 'message' || ev === 'disconnect') updateIpcRef();
          });
        }
        process.connected = true;
        const childChannel = {
          ref() { if (typeof sock.ref === 'function') sock.ref(); },
          unref() { if (typeof sock.unref === 'function') sock.unref(); },
        };
        Object.defineProperty(process, 'channel', {
          get() { return process.connected ? childChannel : null; },
          enumerable: true,
          configurable: true,
        });
        const recvChunks = [];
        let childAdvNeed = -1;
        let childAdvAvail = 0;
        const consumeChildAdv = (n) => {
          if (n === 0) return BufferCtor.alloc(0);
          if (recvChunks.length === 1 && recvChunks[0].byteLength === n) {
            childAdvAvail -= n;
            return recvChunks.pop();
          }
          const out = BufferCtor.allocUnsafe(n);
          let off = 0;
          while (off < n) {
            const head = recvChunks[0];
            const take = Math.min(n - off, head.byteLength);
            head.copy(out, off, 0, take);
            off += take;
            if (take === head.byteLength) recvChunks.shift();
            else recvChunks[0] = head.subarray(take);
          }
          childAdvAvail -= n;
          return out;
        };
        sock.on('data', (chunk) => {
          const b = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk);
          if (childAdvIpc) {
            if (b.byteLength === 0) return;
            recvChunks.push(b);
            childAdvAvail += b.byteLength;
            const v8Mod = builtins['node:v8'] || builtins.v8;
            while (true) {
              if (childAdvNeed === -1) {
                if (childAdvAvail < 4) break;
                const hdr = consumeChildAdv(4);
                childAdvNeed = hdr.readUInt32BE(0);
              }
              if (childAdvAvail < childAdvNeed) break;
              const msgBuf = consumeChildAdv(childAdvNeed);
              childAdvNeed = -1;
              let parsed;
              try {
                parsed = v8Mod && typeof v8Mod.deserialize === 'function'
                  ? v8Mod.deserialize(msgBuf)
                  : JSON.parse(msgBuf.toString('utf8'));
              } catch { continue; }
              if (parsed && typeof parsed === 'object' && parsed.cmd === 'HOME_CLUSTER' && typeof process._onHomeClusterMsg === 'function') {
                try { process._onHomeClusterMsg(parsed); } catch {}
              } else {
                const msgToEmit = parsed;
                const schedIpc = (typeof process.nextTick === 'function') ? process.nextTick : queueMicrotask;
                schedIpc(() => { process.emit('message', msgToEmit); });
              }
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
              lineBuf = BufferCtor.concat(recvChunks);
              recvChunks.length = 0;
            }
            pos = nl + 1;
            if (lineBuf.length === 0) continue;
            let parsed;
            try {
              parsed = JSON.parse(lineBuf.toString('utf8'));
            } catch { continue; }
            if (parsed && typeof parsed === 'object' && parsed.cmd === 'HOME_CLUSTER' && typeof process._onHomeClusterMsg === 'function') {
              try { process._onHomeClusterMsg(parsed); } catch {}
            } else {
              const msgToEmit = parsed;
              const schedIpc = (typeof process.nextTick === 'function') ? process.nextTick : queueMicrotask;
              schedIpc(() => { process.emit('message', msgToEmit); });
            }
          }
          if (pos < b.length) recvChunks.push(pos === 0 ? b : b.subarray(pos));
        });
        sock.on('close', () => {
          if (process.connected) {
            process.connected = false;
            const schedClose = (typeof process.nextTick === 'function') ? process.nextTick : queueMicrotask;
            schedClose(() => { process.emit('disconnect'); });
          }
        });
        process.send = function send(message, sendHandle, options, callback) {
          if (message === undefined) {
            const err = new TypeError('The "message" argument must be specified');
            err.code = 'ERR_MISSING_ARGS';
            throw err;
          }
          if (typeof message === 'symbol' || typeof message === 'function' || (!childAdvIpc && typeof message === 'bigint')) {
            const err = new TypeError('The "message" argument must be one of type string, object, number, or boolean.');
            err.code = 'ERR_INVALID_ARG_TYPE';
            throw err;
          }
          const cb = typeof sendHandle === 'function' ? sendHandle
            : (typeof options === 'function' ? options : (typeof callback === 'function' ? callback : null));
          if (typeof sendHandle !== 'function' && typeof options !== 'function' && options !== undefined) {
            if (options === null || typeof options !== 'object') {
              const err = new TypeError('The "options" argument must be of type object.');
              err.code = 'ERR_INVALID_ARG_TYPE';
              throw err;
            }
            if (options.keepOpen !== undefined && typeof options.keepOpen !== 'boolean') {
              const err = new TypeError('The "options.keepOpen" property must be of type boolean.');
              err.code = 'ERR_INVALID_ARG_TYPE';
              throw err;
            }
          }
          if (!process.connected) {
            const err = new Error('Channel closed');
            err.code = 'ERR_IPC_CHANNEL_CLOSED';
            if (cb) { queueMicrotask(() => cb(err)); return false; }
            throw err;
          }
          let payload;
          if (childAdvIpc) {
            const v8Mod = builtins['node:v8'] || builtins.v8;
            const rawSer = v8Mod && typeof v8Mod.serialize === 'function'
              ? v8Mod.serialize(message)
              : BufferCtor.from(JSON.stringify(message), 'utf8');
            const serBuf = BufferCtor.isBuffer(rawSer) ? rawSer : BufferCtor.from(rawSer.buffer, rawSer.byteOffset, rawSer.byteLength);
            const frame = BufferCtor.allocUnsafe(4 + serBuf.byteLength);
            frame.writeUInt32BE(serBuf.byteLength, 0);
            serBuf.copy(frame, 4);
            payload = frame;
          } else {
            payload = JSON.stringify(message) + '\n';
          }
          pendingIpcWrites++;
          if (typeof sock.ref === 'function') sock.ref();
          sock.write(payload, (err) => {
            pendingIpcWrites = Math.max(0, pendingIpcWrites - 1);
            updateIpcRef();
            if (cb) cb(err);
          });
          return true;
        };
        process.disconnect = function disconnect() {
          if (!process.connected) {
            const err = new Error('IPC channel is already disconnected');
            err.code = 'ERR_IPC_DISCONNECTED';
            throw err;
          }
          process.connected = false;
          try { sock.end(); } catch {}
          const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
          sched(() => process.emit('disconnect'));
        };
      }
    }
    if (typeof process.kill !== 'function' || fullAppMode) {
      process.kill = function kill(pid, signal) {
        const sig = signal === 0 ? 0 : toSignalNumber(signal);
        const numPid = Number(pid);
        if (sig !== 0 && numPid === process.pid && typeof process.listenerCount === 'function') {
          const sigName = typeof signal === 'string' ? signal.toUpperCase() : (SIGNAL_NAMES[sig] || '');
          if ((sigName === 'SIGUSR1' || sigName === 'SIGUSR2') && process.listenerCount(sigName) > 0) {
            setImmediate(() => {
              if (process.listenerCount(sigName) > 0) process.emit(sigName, sigName);
            });
            return true;
          }
        }
        const rc = killNative(numPid, sig);
        if (rc === 0) return true;
        const errno = -rc;
        const code = errno === 3 ? 'ESRCH' : errno === 1 ? 'EPERM' : 'EINVAL';
        throw makeErrnoError(code, 'kill', undefined, `kill ${code}`);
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
  if (!Object.getOwnPropertyDescriptor(bunApi, 'sleep')) {
    bunApi.sleep = function sleep(ms) { return new Promise(r => setTimeout(r, Math.max(0, Number(ms) || 0))); };
  }
  if (typeof gcRequestNative === 'function') {
    const prevBunGc = typeof bunApi.gc === 'function' ? bunApi.gc : null;
    const scheduleAsyncGc = () => new Promise((resolve) => {
      const sched = typeof globalThis.setImmediate === 'function' ? globalThis.setImmediate : (fn) => setTimeout(fn, 0);
      sched(() => {
        gcRequestNative();
        sched(() => {
          resolve();
          gcRequestNative();
        });
      });
    });
    bunApi.gc = function gc(forceOrOpts) {
      if (forceOrOpts && typeof forceOrOpts === 'object' && forceOrOpts.execution === 'async') {
        return scheduleAsyncGc();
      }
      if (forceOrOpts === true && prevBunGc) {
        try { prevBunGc(true); } catch {}
      }
      gcRequestNative();
    };
    if (typeof globalThis.gc === 'function') {
      globalThis.gc = function gc(forceOrOpts) {
        if (forceOrOpts && typeof forceOrOpts === 'object' && forceOrOpts.execution === 'async') {
          return scheduleAsyncGc();
        }
        if (forceOrOpts !== false && prevBunGc) {
          try { prevBunGc(true); } catch {}
        }
        gcRequestNative();
      };
    }
  }
  if (!bunApi.version) bunApi.version = '1.2.0-home';
  if (!bunApi.main) bunApi.main = (process.argv && process.argv[1]) || '';
  if (typeof bunApi.CryptoHasher !== 'function' && cryptoMod && typeof cryptoMod.createHash === 'function') {
    bunApi.CryptoHasher = class CryptoHasher {
      constructor(alg) { this._h = cryptoMod.createHash(alg); }
      update(data, enc) {
        const input = (data instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && data instanceof SharedArrayBuffer))
          ? new Uint8Array(data)
          : data;
        this._h.update(input, enc);
        return this;
      }
      digest(enc) { return this._h.digest(enc); }
    };
  }

  if (typeof bunApi.spawnSync !== 'function' || fullAppMode) {
    bunApi.spawnSync = function bunSpawnSync(cmdOrOpts, maybeOpts) {
      let argv, opts;
      if (Array.isArray(cmdOrOpts)) { argv = cmdOrOpts; opts = maybeOpts || {}; }
      else { argv = cmdOrOpts.cmd; opts = cmdOrOpts; }
      const res = childProc.spawnSync(argv[0], argv.slice(1), {
        cwd: opts.cwd,
        env: opts.env,
        input: opts.stdin && ArrayBuffer.isView(opts.stdin) ? opts.stdin : undefined,
        stdio: [
          opts.stdin === 'inherit' ? 'inherit' : 'pipe',
          opts.stdout === 'inherit' ? 'inherit' : (opts.stdout === 'ignore' ? 'ignore' : 'pipe'),
          opts.stderr === 'inherit' ? 'inherit' : (opts.stderr === 'ignore' ? 'ignore' : 'pipe'),
        ],
      });
      const exitCode = res.status !== null && res.status !== undefined ? res.status : 1;
      return {
        exitCode,
        success: exitCode === 0,
        pid: res.pid || 0,
        signalCode: res.signal || null,
        stdout: res.stdout ? BufferCtor.from(res.stdout) : BufferCtor.alloc(0),
        stderr: res.stderr ? BufferCtor.from(res.stderr) : BufferCtor.alloc(0),
      };
    };
  }

  if (fullAppMode) {
    function normalizeBunFilePath(target) {
      if (typeof target === 'string') return target;
      if (target && typeof target === 'object') {
        if (typeof target.__homeFilePath === 'string') return target.__homeFilePath;
        if ((typeof URL === 'function' && target instanceof URL) ||
            (typeof target.href === 'string' && typeof target.protocol === 'string' && typeof target.pathname === 'string')) {
          if (target.protocol !== 'file:') {
            throw new TypeError('URL must be a non-empty "file:" path');
          }
          if (urlBuilt && typeof urlBuilt.fileURLToPath === 'function') {
            return urlBuilt.fileURLToPath(target);
          }
          return decodeURIComponent(target.pathname);
        }
        if (ArrayBuffer.isView(target)) {
          return decodeUtf8(new Uint8Array(target.buffer, target.byteOffset, target.byteLength));
        }
        if (target instanceof ArrayBuffer) {
          return decodeUtf8(new Uint8Array(target));
        }
      }
      return String(target);
    }

    // Full app-runtime Bun.file(path): zero-copy, unlimited size, Blob subclass tagged for Bun.serve streaming
    const bunFileState = new WeakMap();
    function BunFile(filePath, mime, start, end) {
      bunFileState.set(this, {
        path: filePath,
        type: mime,
        start: start === undefined ? null : start,
        end: end === undefined ? null : end,
      });
    }
    if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
      Object.setPrototypeOf(BunFile.prototype, globalThis.Blob.prototype);
    }
    function sliceBoundsFor(s, totalSize) {
      if (s.start === null && s.end === null) return [0, totalSize];
      let lo = s.start === null ? 0 : s.start;
      let hi = s.end === null ? totalSize : s.end;
      if (lo < 0) lo = Math.max(totalSize + lo, 0);
      else if (lo > totalSize) lo = totalSize;
      if (hi < 0) hi = Math.max(totalSize + hi, 0);
      else if (hi > totalSize) hi = totalSize;
      if (hi < lo) hi = lo;
      return [lo, hi];
    }
    Object.defineProperties(BunFile.prototype, {
      __homeFilePath: {
        get() { const s = bunFileState.get(this); return s && s.start === null && s.end === null ? s.path : undefined; },
        enumerable: false,
        configurable: true,
      },
      name: {
        get() { const s = bunFileState.get(this); return s ? s.path : ''; },
        enumerable: true,
        configurable: true,
      },
      type: {
        get() { const s = bunFileState.get(this); return s ? s.type : ''; },
        set(v) { const s = bunFileState.get(this); if (s) s.type = String(v); },
        enumerable: true,
        configurable: true,
      },
      size: {
        get() {
          const s = bunFileState.get(this);
          if (!s) return 0;
          try {
            const total = fs.statSync(s.path).size;
            const [lo, hi] = sliceBoundsFor(s, total);
            return hi - lo;
          } catch { return 0; }
        },
        enumerable: true,
        configurable: true,
      },
      lastModified: {
        get() {
          const s = bunFileState.get(this);
          if (!s) return 0;
          try { return Math.trunc(fs.statSync(s.path).mtimeMs); } catch { return 0; }
        },
        enumerable: true,
        configurable: true,
      },
    });
    function getBunFileState(file) {
      const s = bunFileState.get(file);
      if (!s) throw new TypeError('Invalid BunFile receiver');
      return s;
    }
    function readBunFileSlice(file) {
      const s = getBunFileState(file);
      const b = readFileZeroCopy(s.path);
      if (s.start === null && s.end === null) return b;
      const [lo, hi] = sliceBoundsFor(s, b.byteLength);
      return b.subarray(lo, hi);
    }
    function readBunFileText(file) {
      const s = decodeUtf8(readBunFileSlice(file));
      return s.charCodeAt(0) === 0xfeff ? s.slice(1) : s;
    }
    BunFile.prototype.exists = async function exists() {
      const s = getBunFileState(this);
      try { return fs.statSync(s.path).isFile(); } catch { return false; }
    };
    BunFile.prototype.bytes = async function bytes() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      const b = readBunFileSlice(this);
      return new Uint8Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
    };
    BunFile.prototype.arrayBuffer = async function arrayBuffer() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      const b = readBunFileSlice(this);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    };
    BunFile.prototype.text = async function text() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      return readBunFileText(this);
    };
    BunFile.prototype.json = async function json() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      return JSON.parse(readBunFileText(this));
    };
    BunFile.prototype.slice = function slice(start, end, contentType) {
      const s = getBunFileState(this);
      const baseStart = s.start === null ? 0 : s.start;
      const nextStart = start === undefined || start === null ? s.start : (s.start === null ? Number(start) : baseStart + Number(start));
      const nextEnd = end === undefined || end === null ? s.end : (s.start === null ? Number(end) : baseStart + Number(end));
      const nextType = contentType !== undefined ? String(contentType) : s.type;
      return new BunFile(s.path, nextType, nextStart, nextEnd);
    };
    BunFile.prototype.delete = async function deleteFile() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      fs.unlinkSync(s.path);
    };
    BunFile.prototype.unlink = BunFile.prototype.delete;
    BunFile.prototype.write = function writeFile(data) {
      const s = getBunFileState(this);
      const p = bunApi.write(this, data);
      s.pendingWrite = p;
      p.then(
        () => { if (s.pendingWrite === p) s.pendingWrite = null; },
        () => { if (s.pendingWrite === p) s.pendingWrite = null; },
      );
      return p;
    };
    BunFile.prototype.stat = async function statFile() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      return fs.statSync(s.path);
    };
    BunFile.prototype.writer = function fileWriter() {
      const s = getBunFileState(this);
      const chunks = [];
      let ended = false;
      const flushSync = () => {
        const total = chunks.reduce((acc, b) => acc + b.byteLength, 0);
        if (chunks.length > 0 || !ended) {
          const out = chunks.length > 0 ? concatUint8(chunks) : new Uint8Array(0);
          fs.writeFileSync(s.path, BufferCtor.from(out.buffer, out.byteOffset, out.byteLength));
          chunks.length = 0;
        }
        return total;
      };
      return {
        write(chunk) {
          if (chunk === undefined || chunk === null) return 0;
          const b = toUint8(chunk);
          chunks.push(b);
          return b.byteLength;
        },
        flush() { return flushSync(); },
        end() {
          const n = flushSync();
          ended = true;
          return Promise.resolve(n);
        },
        ref() {},
        unref() {},
      };
    };
    if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
      const readOnlyErr = () => new Error('Cannot write to a Blob backed by bytes, which are always read-only');
      if (typeof globalThis.Blob.prototype.write !== 'function') {
        globalThis.Blob.prototype.write = function write() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.unlink !== 'function') {
        globalThis.Blob.prototype.unlink = function unlink() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.delete !== 'function') {
        globalThis.Blob.prototype.delete = function deleteBlob() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.writer !== 'function') {
        globalThis.Blob.prototype.writer = function writer() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.stat !== 'function') {
        globalThis.Blob.prototype.stat = async function stat() { return undefined; };
      }
      if (typeof globalThis.Blob.prototype.json !== 'function') {
        globalThis.Blob.prototype.json = async function json() {
          return JSON.parse(await this.text());
        };
      }
      if (typeof globalThis.Blob.prototype.formData !== 'function') {
        globalThis.Blob.prototype.formData = async function formData() {
          const ab = await this.arrayBuffer();
          return parseFormDataBytes(new Uint8Array(ab), this.type || 'application/x-www-form-urlencoded');
        };
      }
    }
    BunFile.prototype.stream = function stream() {
      return makeFileBackingStream(getBunFileState(this).path, false);
    };
    bunApi.file = function bunFile(targetPath) {
      const p = normalizeBunFilePath(targetPath);
      return new BunFile(p, mimeForPath(p));
    };

    bunApi.write = async function bunWrite(dest, data) {
      let bytes;
      if (data && typeof data === 'object' && typeof data.__homeFilePath === 'string') {
        bytes = readFileZeroCopy(data.__homeFilePath);
      } else if (data && typeof data === 'object' && typeof data.bytes === 'function') {
        bytes = await data.bytes();
      } else {
        bytes = toUint8(data);
      }
      if (dest === bunApi.stdout || dest === process.stdout) {
        return fdWriteFrom(1, bytes, 0, bytes.byteLength);
      }
      if (dest === bunApi.stderr || dest === process.stderr) {
        return fdWriteFrom(2, bytes, 0, bytes.byteLength);
      }
      if (typeof dest === 'number') {
        return fdWriteFrom(dest, bytes, 0, bytes.byteLength);
      }
      const p = normalizeBunFilePath(dest);
      try {
        return writeFileZeroCopy(p, bytes, false);
      } catch (err) {
        if (pathMod) {
          try { fs.mkdirSync(pathMod.dirname(p), { recursive: true }); } catch {}
        }
        return writeFileZeroCopy(p, bytes, false);
      }
    };

    // Full app-runtime Bun.spawn with real streaming stdout/stderr pipes
    bunApi.spawn = function bunSpawn(cmdOrOpts, maybeOpts) {
      let argv, opts;
      if (Array.isArray(cmdOrOpts)) { argv = cmdOrOpts; opts = maybeOpts || {}; }
      else { argv = cmdOrOpts.cmd; opts = cmdOrOpts; }
      if (opts && opts.terminal && typeof globalThis.__home_tool_spawn_with_terminal === 'function') {
        return globalThis.__home_tool_spawn_with_terminal(argv, opts);
      }
      const rawStdin = opts.stdin !== undefined ? opts.stdin : (Array.isArray(opts.stdio) ? opts.stdio[0] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
      const rawStdout = opts.stdout !== undefined ? opts.stdout : (Array.isArray(opts.stdio) ? opts.stdio[1] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
      const rawStderr = opts.stderr !== undefined ? opts.stderr : (Array.isArray(opts.stdio) ? opts.stdio[2] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
      const isStdinData = rawStdin !== undefined && rawStdin !== null
        && rawStdin !== 'ignore' && rawStdin !== 'pipe' && rawStdin !== 'inherit' && rawStdin !== 'null'
        && (rawStdin instanceof Uint8Array || rawStdin instanceof ArrayBuffer || ArrayBuffer.isView(rawStdin)
          || typeof rawStdin.arrayBuffer === 'function' || typeof rawStdin.bytes === 'function');
      const isStdinBunFile = Boolean(rawStdin && typeof rawStdin === 'object' && typeof rawStdin.__homeFilePath === 'string');
      const spawnEnv = isStdinBunFile
        ? Object.assign({}, opts.env || (globalThis.process ? globalThis.process.env : {}), { HOME_STDIN_IS_FILE: '1' })
        : opts.env;
      const info = spawnAsyncCore(argv, {
        cwd: opts.cwd,
        env: spawnEnv,
        detached: opts.detached,
        stdin: isStdinData ? 'pipe' : (rawStdin !== undefined && rawStdin !== null ? rawStdin : 'ignore'),
        stdout: rawStdout !== undefined && rawStdout !== null ? rawStdout : 'pipe',
        stderr: rawStderr !== undefined && rawStderr !== null ? rawStderr : 'inherit',
      });
      if (info.error) {
        throw makeSpawnError(info.error, info.errno, String(argv[0]), argv.slice(1));
      }

      const stdoutStream = info.stdoutFd >= 0 ? createPipeStream(info.stdoutFd) : null;
      const stderrStream = info.stderrFd >= 0 ? createPipeStream(info.stderrFd) : null;
      const stdinStream = info.stdinFd >= 0 ? createWritablePipe(info.stdinFd) : null;

      if (isStdinData && info.stdinFd >= 0) {
        const stdinFd = info.stdinFd;
        const pumpBytes = (bytes) => {
          let offset = 0;
          const step = () => {
            while (offset < bytes.byteLength) {
              const written = fdWriteFrom(stdinFd, bytes, offset, bytes.byteLength - offset);
              if (written > 0) {
                offset += written;
              } else if (written === -1) {
                setTimeout(step, 1);
                return;
              } else {
                break;
              }
            }
            fdClose(stdinFd);
          };
          step();
        };
        if (rawStdin instanceof Uint8Array || rawStdin instanceof ArrayBuffer || ArrayBuffer.isView(rawStdin)) {
          pumpBytes(toUint8(rawStdin));
        } else if (typeof rawStdin.bytes === 'function') {
          Promise.resolve(rawStdin.bytes()).then(b => pumpBytes(toUint8(b)), () => fdClose(stdinFd));
        } else if (typeof rawStdin.arrayBuffer === 'function') {
          Promise.resolve(rawStdin.arrayBuffer()).then(ab => pumpBytes(new Uint8Array(ab)), () => fdClose(stdinFd));
        }
      }

      let exitCode = null;
      let signalCode = null;
      let resolveExited;
      const exited = new Promise(r => { resolveExited = r; });

      const proc = {
        pid: info.pid,
        stdin: stdinStream,
        stdout: stdoutStream,
        stderr: stderrStream,
        exited,
        get exitCode() { return exitCode; },
        get signalCode() { return signalCode; },
        kill(sig) {
          if (info.pid > 0) killNative(info.pid, toSignalNumber(sig));
        },
        ref() { if (record) record._referenced = true; },
        unref() { if (record) record._referenced = false; },
      };
      if (typeof Symbol.dispose === 'symbol') {
        proc[Symbol.dispose] = function () {
          if (exitCode === null && signalCode === null) proc.kill();
        };
      }
      if (typeof Symbol.asyncDispose === 'symbol') {
        proc[Symbol.asyncDispose] = async function () {
          if (exitCode === null && signalCode === null) proc.kill();
          await exited;
        };
      }

      const alsCtor = builtins && builtins['node:async_hooks'] && builtins['node:async_hooks'].AsyncLocalStorage;
      const boundOnExit = (typeof opts.onExit === 'function' && alsCtor && typeof alsCtor.bind === 'function')
        ? alsCtor.bind(opts.onExit)
        : opts.onExit;
      let record = null;
      if (info.detached) {
        exitCode = 0;
        resolveExited(0);
      } else {
        record = {
          pid: info.pid,
          _exited: false,
          _exitCode: null,
          _signalCode: null,
          _signalNumber: 0,
          _referenced: true,
          _stdoutPipe: stdoutStream,
          _stderrPipe: stderrStream,
          _onExit(code, sig, sigNum) {
            exitCode = code;
            signalCode = sig;
            if (stdinStream && typeof stdinStream.destroy === 'function') stdinStream.destroy();
            resolveExited(code !== null ? code : 128 + (sigNum || 0));
            if (typeof boundOnExit === 'function') boundOnExit(proc, code, sig, undefined);
          },
          _onClose() {},
        };
        activeChildren.push(record);
      }
      return proc;
    };

    if (!bunApi.stdin) {
      const readAllStdinBytes = async () => {
        const s = (globalThis.process && globalThis.process.stdin && globalThis.process.stdin._isRealHomeStdin)
          ? globalThis.process.stdin
          : (() => {
              const p = createPipeStream(0);
              if (typeof registerPipeFdNative === 'function') registerPipeFdNative(0);
              return p;
            })();
        const chunks = [];
        let total = 0;
        for await (const chunk of s) {
          const u8 = chunk instanceof Uint8Array ? chunk : toUint8(chunk);
          chunks.push(u8);
          total += u8.byteLength;
        }
        const out = new Uint8Array(total);
        let off = 0;
        for (const c of chunks) { out.set(c, off); off += c.byteLength; }
        return out;
      };
      bunApi.stdin = {
        stream() {
          if (globalThis.process && globalThis.process.stdin && globalThis.process.stdin._isRealHomeStdin) {
            globalThis.process.stdin.resume();
            return globalThis.process.stdin;
          }
          const p = createPipeStream(0);
          if (typeof registerPipeFdNative === 'function') registerPipeFdNative(0);
          return p;
        },
        bytes: readAllStdinBytes,
        async arrayBuffer() {
          const b = await readAllStdinBytes();
          return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
        },
        async text() {
          const b = await readAllStdinBytes();
          return typeof TextDecoder === 'function' ? new TextDecoder('utf-8').decode(b) : BufferCtor.from(b).toString('utf8');
        },
        async json() {
          const t = await this.text();
          return JSON.parse(t);
        },
        async blob() {
          const b = await readAllStdinBytes();
          return typeof Blob === 'function' ? new Blob([b]) : b;
        },
      };
    }
    if (globalThis.process && globalThis.process.stdout && typeof globalThis.process.stdout.write === 'function' && !globalThis.process.stdout._homeBinaryWrite) {
      const wrapStdWrite = (streamObj, fd) => {
        const origWrite = streamObj.write.bind(streamObj);
        streamObj._homeBinaryWrite = true;
        streamObj.write = function (chunk, encoding, cb) {
          if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
          if (chunk instanceof Uint8Array || ArrayBuffer.isView(chunk)) {
            const u8 = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
            let off = 0;
            while (off < u8.byteLength) {
              const n = fdWriteFrom(fd, u8, off, u8.byteLength - off);
              if (n > 0) { off += n; continue; }
              if (n === -1) continue;
              break;
            }
            if (typeof cb === 'function') cb();
            return true;
          }
          return origWrite(chunk, encoding, cb);
        };
      };
      wrapStdWrite(globalThis.process.stdout, 1);
      if (globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
        wrapStdWrite(globalThis.process.stderr, 2);
      }
    }
    if (!bunApi.stdout) bunApi.stdout = process.stdout;
    if (!bunApi.stderr) bunApi.stderr = process.stderr;
    const attachBunStdWriter = (target, fallbackStream) => {
      if (!target || typeof target.writer === 'function') return;
      target.writer = function writer() {
        const dest = (fallbackStream && typeof fallbackStream.write === 'function') ? fallbackStream : target;
        let buffered = [];
        return {
          write(chunk) {
            if (chunk === undefined || chunk === null) return 0;
            const bytes = typeof chunk === 'string' ? chunk : (ArrayBuffer.isView(chunk) ? BufferCtor.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : String(chunk));
            buffered.push(bytes);
            return typeof bytes === 'string' ? BufferCtor.byteLength(bytes, 'utf8') : bytes.byteLength;
          },
          flush() {
            let total = 0;
            while (buffered.length > 0) {
              const item = buffered.shift();
              total += typeof item === 'string' ? BufferCtor.byteLength(item, 'utf8') : item.byteLength;
              if (dest && typeof dest.write === 'function') dest.write(item);
            }
            return total;
          },
          end() {
            return this.flush();
          },
          ref() {},
          unref() {},
        };
      };
    };
    attachBunStdWriter(bunApi.stdout, process.stdout);
    attachBunStdWriter(bunApi.stderr, process.stderr);

    // Native Bun.listen (TCP listener / port probe fallback — preserve full tool_net_dgram Bun.listen if installed)
    if (typeof tcpListenOpen === 'function' && typeof bunApi.listen !== 'function') {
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
          [Symbol.dispose]() { this.stop(); },
          async [Symbol.asyncDispose]() { this.stop(); },
        };
      };
    }

    // Native Bun.which (PATH executable resolution)
    if (!Object.getOwnPropertyDescriptor(bunApi, 'which') || fullAppMode) {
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

    if (!Object.getOwnPropertyDescriptor(builtins, 'node:http')) {
      builtins['node:http'] = builtins.http = {
        STATUS_CODES: { 200: 'OK', 201: 'Created', 204: 'No Content', 400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 500: 'Internal Server Error' },
      };
    }
    if (!Object.getOwnPropertyDescriptor(builtins, 'node:https')) {
      builtins['node:https'] = builtins.https = builtins['node:http'];
    }
    if (!Object.getOwnPropertyDescriptor(builtins, 'node:tls')) {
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
    if (globalThis.process && (!globalThis.process.stdin || !globalThis.process.stdin._isRealHomeStdin)) {
      const stdinStream = createPipeStream(-1);
      stdinStream._ended = false;
      stdinStream.readable = true;
      stdinStream._isRealHomeStdin = true;
      stdinStream._started = false;
      const hadHomeStdinIsFile = Boolean(globalThis.process && globalThis.process.env && globalThis.process.env.HOME_STDIN_IS_FILE === '1');
      if (hadHomeStdinIsFile) {
        try { delete globalThis.process.env.HOME_STDIN_IS_FILE; } catch {}
      }
      let stdinIsFile = hadHomeStdinIsFile;
      if (!stdinIsFile && typeof fsFdFstat === 'function') {
        try {
          const st0 = fsFdFstat(0);
          if (st0) stdinIsFile = Boolean(st0.isFile);
        } catch {}
      }
      const ttyMod = builtins['node:tty'] || builtins.tty;
      const stdinIsTty = !stdinIsFile && Boolean((globalThis.process.stdin && globalThis.process.stdin.isTTY) || (ttyMod && typeof ttyMod.isatty === 'function' && ttyMod.isatty(0)));
      stdinStream.isTTY = stdinIsTty ? true : undefined;
      if (stdinIsTty) stdinStream.isRaw = false;
      stdinStream.setRawMode = function (flag) {
        const raw = Boolean(flag);
        const setRawFn = typeof ptySetRawModeNative === 'function'
          ? ptySetRawModeNative
          : globalThis.__home_tool_pty_set_raw_mode;
        if (stdinIsTty && typeof setRawFn === 'function') {
          try { setRawFn(0, raw); } catch {}
        }
        stdinStream.isRaw = raw;
        return stdinStream;
      };
      if (!stdinIsFile) {
        stdinStream.ref = function () { stdinStream._referenced = true; return stdinStream; };
        stdinStream.unref = function () { stdinStream._referenced = false; return stdinStream; };
      }
      const activateStdin = () => {
        if (stdinStream._started || stdinStream._ended) return;
        stdinStream._started = true;
        stdinStream._fd = 0;
        if (typeof registerPipeFdNative === 'function') registerPipeFdNative(0);
        if (activePipes.indexOf(stdinStream) === -1) activePipes.push(stdinStream);
      };
      stdinStream._finish = function () {
        if (stdinStream._fd === 0 && typeof unregisterPipeFdNative === 'function') {
          unregisterPipeFdNative(0);
        }
        stdinStream._fd = -1;
        if (stdinStream._ended) return;
        stdinStream._ended = true;
        stdinStream.readable = false;
        if (stdinStream._decoder && stdinStream.listenerCount('data') > 0) {
          const tail = stdinStream._decoder.decode();
          if (tail) stdinStream.emit('data', tail);
        }
        while (stdinStream._waiters.length > 0) stdinStream._waiters.shift().resolve({ done: true, value: undefined });
        stdinStream.emit('end');
        stdinStream.emit('close');
      };
      stdinStream.destroy = function () {
        if (stdinStream._fd === 0 && typeof unregisterPipeFdNative === 'function') {
          unregisterPipeFdNative(0);
        }
        stdinStream._fd = -1;
        stdinStream._queue.length = 0;
        const idx = activePipes.indexOf(stdinStream);
        if (idx >= 0) activePipes.splice(idx, 1);
        if (!stdinStream._ended) {
          stdinStream._ended = true;
          stdinStream.readable = false;
          while (stdinStream._waiters.length > 0) stdinStream._waiters.shift().resolve({ done: true, value: undefined });
          stdinStream.emit('end');
          stdinStream.emit('close');
        }
        return stdinStream;
      };
      const origOn = stdinStream.on.bind(stdinStream);
      const origOnce = stdinStream.once.bind(stdinStream);
      const origAddListener = stdinStream.addListener.bind(stdinStream);
      const origResume = stdinStream.resume.bind(stdinStream);
      const origPause = stdinStream.pause.bind(stdinStream);
      const origGetReader = stdinStream.getReader.bind(stdinStream);
      stdinStream.readableFlowing = null;
      stdinStream._resumeScheduled = false;
      stdinStream.on = function (ev, fn) {
        const res = origOn(ev, fn);
        if (ev === 'data') {
          if (stdinStream.readableFlowing !== false) stdinStream.resume();
          else activateStdin();
        } else if (ev === 'readable') {
          activateStdin();
        }
        return res;
      };
      stdinStream.once = function (ev, fn) {
        const res = origOnce(ev, fn);
        if (ev === 'data') {
          if (stdinStream.readableFlowing !== false) stdinStream.resume();
          else activateStdin();
        } else if (ev === 'readable') {
          activateStdin();
        }
        return res;
      };
      stdinStream.addListener = function (ev, fn) {
        const res = origAddListener(ev, fn);
        if (ev === 'data') {
          if (stdinStream.readableFlowing !== false) stdinStream.resume();
          else activateStdin();
        } else if (ev === 'readable') {
          activateStdin();
        }
        return res;
      };
      stdinStream.resume = function () {
        if (stdinStream.readableFlowing !== true) {
          stdinStream.readableFlowing = true;
          if (!stdinStream._resumeScheduled) {
            stdinStream._resumeScheduled = true;
            const emitResume = () => {
              stdinStream._resumeScheduled = false;
              stdinStream.emit('resume');
            };
            if (globalThis.process && typeof globalThis.process.nextTick === 'function') {
              globalThis.process.nextTick(emitResume);
            } else {
              queueMicrotask(emitResume);
            }
          }
        }
        activateStdin();
        return origResume();
      };
      stdinStream.pause = function () {
        const shouldEmitPause = stdinStream.readableFlowing !== false;
        stdinStream.readableFlowing = false;
        const res = origPause();
        if (stdinStream.listenerCount('readable') === 0) {
          if (stdinStream._fd === 0 && typeof unregisterPipeFdNative === 'function') {
            unregisterPipeFdNative(0);
          }
          const idx = activePipes.indexOf(stdinStream);
          if (idx >= 0) activePipes.splice(idx, 1);
          stdinStream._started = false;
          stdinStream._fd = -1;
        }
        if (shouldEmitPause) stdinStream.emit('pause');
        return res;
      };
      stdinStream.getReader = function () {
        activateStdin();
        return origGetReader();
      };
      globalThis.process.stdin = stdinStream;
    }
    if (globalThis.console && typeof globalThis.console[Symbol.asyncIterator] !== 'function') {
      globalThis.console[Symbol.asyncIterator] = async function* consoleAsyncIterator() {
        const rl = builtins['node:readline'] || builtins.readline;
        if (rl && typeof rl.createInterface === 'function' && globalThis.process && globalThis.process.stdin) {
          for await (const line of rl.createInterface({ input: globalThis.process.stdin, crlfDelay: Infinity })) {
            yield line;
          }
        }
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
    if (typeof globalThis.setTimeout === 'function' && typeof globalThis.clearTimeout === 'function' && !globalThis.setTimeout.__homeCompatTimers) {
      const origST = globalThis.setTimeout;
      const origCT = globalThis.clearTimeout;
      const origSI = globalThis.setInterval;
      const origCI = globalThis.clearInterval;
      globalThis.clearTimeout = (t) => origCT(t && typeof t === 'object' && '_id' in t ? t._id : t);
      globalThis.clearInterval = (t) => origCI(t && typeof t === 'object' && '_id' in t ? t._id : t);
      globalThis.setTimeout = (fn, delay, ...args) => {
        const id = Reflect.apply(origST, undefined, [fn, delay].concat(args));
        if (id && typeof id === 'object' && typeof id.unref === 'function') return id;
        return { _id: id, [Symbol.toPrimitive]() { return id; }, unref() { return this; }, ref() { return this; } };
      };
      globalThis.setInterval = (fn, delay, ...args) => {
        const id = Reflect.apply(origSI, undefined, [fn, delay].concat(args));
        if (id && typeof id === 'object' && typeof id.unref === 'function') return id;
        return { _id: id, [Symbol.toPrimitive]() { return id; }, unref() { return this; }, ref() { return this; } };
      };
    }
    // RESP2/RESP3 TCP/TLS RedisClient implementation for Bun.RedisClient and `bun` module.
    const makeRedisClientClass = () => {
      const RESP_ERR_TAG = Symbol('home.redisRespError');
      const encodeArg = (arg) => {
        if (BufferCtor && BufferCtor.isBuffer(arg)) return arg;
        if (ArrayBuffer.isView(arg)) return BufferCtor.from(arg.buffer, arg.byteOffset, arg.byteLength);
        if (arg instanceof ArrayBuffer) return BufferCtor.from(arg);
        return BufferCtor.from(String(arg), 'utf8');
      };
      const encodeCommand = (parts) => {
        const chunks = [BufferCtor.from(`*${parts.length}\r\n`, 'utf8')];
        for (let i = 0; i < parts.length; i++) {
          const b = encodeArg(parts[i]);
          chunks.push(BufferCtor.from(`$${b.length}\r\n`, 'utf8'), b, BufferCtor.from('\r\n', 'utf8'));
        }
        return BufferCtor.concat(chunks);
      };
      const findCrlf = (buf, start) => {
        for (let i = start; i + 1 < buf.length; i++) {
          if (buf[i] === 13 && buf[i + 1] === 10) return i;
        }
        return -1;
      };
      const makeRespError = (msg) => {
        const err = new Error(msg);
        err.name = 'RedisError';
        err.code = 'ERR_REDIS_ERROR';
        return { [RESP_ERR_TAG]: err };
      };
      const parseRespFrame = (buf, offset) => {
        if (offset >= buf.length) return null;
        const prefix = buf[offset];
        const lineEnd = findCrlf(buf, offset + 1);
        if (lineEnd === -1) return null;
        const line = buf.subarray(offset + 1, lineEnd).toString('utf8');
        const next = lineEnd + 2;
        if (prefix === 43) return { value: line, nextOffset: next }; // '+'
        if (prefix === 45) return { value: makeRespError(line), nextOffset: next }; // '-'
        if (prefix === 58) { // ':'
          const n = Number(line);
          return { value: Number.isSafeInteger(n) ? n : BigInt(line), nextOffset: next };
        }
        if (prefix === 95) return { value: null, nextOffset: next }; // '_'
        if (prefix === 35) return { value: line === 't', nextOffset: next }; // '#'
        if (prefix === 44) { // ','
          const v = line === 'inf' ? Infinity : (line === '-inf' ? -Infinity : (line === 'nan' ? NaN : Number(line)));
          return { value: v, nextOffset: next };
        }
        if (prefix === 40) return { value: BigInt(line), nextOffset: next }; // '('
        if (prefix === 36 || prefix === 33 || prefix === 61) { // '$', '!', '='
          const len = parseInt(line, 10);
          if (len < 0) return { value: null, nextOffset: next };
          if (next + len + 2 > buf.length) return null;
          const body = buf.subarray(next, next + len).toString('utf8');
          const after = next + len + 2;
          if (prefix === 33) return { value: makeRespError(body), nextOffset: after };
          if (prefix === 61) return { value: body.length >= 4 && body[3] === ':' ? body.slice(4) : body, nextOffset: after };
          return { value: body, nextOffset: after };
        }
        if (prefix === 42 || prefix === 126 || prefix === 62) { // '*', '~', '>'
          const count = parseInt(line, 10);
          if (count < 0) return { value: null, nextOffset: next };
          const arr = new Array(count);
          let cur = next;
          for (let i = 0; i < count; i++) {
            const elem = parseRespFrame(buf, cur);
            if (!elem) return null;
            arr[i] = elem.value && typeof elem.value === 'object' && elem.value[RESP_ERR_TAG]
              ? elem.value[RESP_ERR_TAG]
              : elem.value;
            cur = elem.nextOffset;
          }
          return { value: arr, nextOffset: cur, isPush: prefix === 62 };
        }
        if (prefix === 37) { // '%'
          const count = parseInt(line, 10);
          if (count < 0) return { value: null, nextOffset: next };
          const mapObj = {};
          let cur = next;
          for (let i = 0; i < count; i++) {
            const kFrame = parseRespFrame(buf, cur);
            if (!kFrame) return null;
            const vFrame = parseRespFrame(buf, kFrame.nextOffset);
            if (!vFrame) return null;
            const k = kFrame.value === null ? 'null' : String(kFrame.value);
            mapObj[k] = vFrame.value && typeof vFrame.value === 'object' && vFrame.value[RESP_ERR_TAG]
              ? vFrame.value[RESP_ERR_TAG]
              : vFrame.value;
            cur = vFrame.nextOffset;
          }
          return { value: mapObj, nextOffset: cur };
        }
        return { value: makeRespError(`Invalid RESP prefix byte: ${prefix}`), nextOffset: next };
      };
      const parseRedisUrl = (rawUrl, options) => {
        const opts = options && typeof options === 'object' ? options : {};
        const fallback = (globalThis.process && globalThis.process.env && (globalThis.process.env.VALKEY_URL || globalThis.process.env.REDIS_URL)) || 'redis://localhost:6379';
        const urlStr = rawUrl === undefined || rawUrl === null || rawUrl === '' ? fallback : String(rawUrl);
        let parsed;
        try { parsed = new globalThis.URL(urlStr); } catch {
          throw new TypeError(`Invalid Redis URL: ${urlStr}`);
        }
        const proto = parsed.protocol.toLowerCase();
        const isUnix = proto === 'redis+unix:' || proto === 'valkey+unix:';
        const useTls = proto === 'rediss:' || proto === 'valkeys:' || proto === 'redis+tls:' || proto === 'valkey+tls:' || Boolean(opts.tls);
        const host = parsed.hostname || '127.0.0.1';
        const port = parsed.port ? Number(parsed.port) : 6379;
        const username = parsed.username ? decodeURIComponent(parsed.username) : '';
        const password = parsed.password ? decodeURIComponent(parsed.password) : '';
        const dbMatch = !isUnix && parsed.pathname ? /^\/(\d+)$/.exec(parsed.pathname) : null;
        const db = dbMatch ? parseInt(dbMatch[1], 10) : 0;
        const socketPath = isUnix ? decodeURIComponent(parsed.pathname) : null;
        return { host, port, username, password, db, useTls, socketPath, opts };
      };
      return class RedisClient {
        constructor(url, options) {
          this._cfg = parseRedisUrl(url, options);
          this._socket = null;
          this._connected = false;
          this._closed = false;
          this._connectPromise = null;
          this._recvBuf = BufferCtor.alloc(0);
          this._inFlight = [];
          this._offlineQueue = [];
          this.onconnect = null;
          this.onclose = null;
        }
        get connected() { return this._connected; }
        get bufferedAmount() { return this._socket && typeof this._socket.writableLength === 'number' ? this._socket.writableLength : 0; }
        connect() {
          if (this._connected && this._socket && !this._socket.destroyed) return Promise.resolve();
          if (this._connectPromise) return this._connectPromise;
          this._closed = false;
          this._connectPromise = new Promise((resolve, reject) => {
            const netMod = builtins.net || builtins['node:net'];
            const tlsMod = builtins.tls || builtins['node:tls'];
            const cfg = this._cfg;
            let sock;
            const onConn = () => {
              this._connected = true;
              const helloArgs = ['HELLO', '3'];
              if (cfg.password) {
                helloArgs.push('AUTH', cfg.username || 'default', cfg.password);
              }
              const handshake = this._sendRaw(helloArgs, true).catch(() => {
                if (cfg.password) {
                  const authArgs = cfg.username ? ['AUTH', cfg.username, cfg.password] : ['AUTH', cfg.password];
                  return this._sendRaw(authArgs, true);
                }
                return null;
              }).then(() => {
                if (cfg.db > 0) return this._sendRaw(['SELECT', String(cfg.db)], true);
                return null;
              });
              handshake.then(() => {
                this._connectPromise = null;
                this._flushOfflineQueue();
                if (typeof this.onconnect === 'function') {
                  try { this.onconnect(); } catch {}
                }
                resolve();
              }, (err) => {
                this._connectPromise = null;
                this._failAll(err);
                reject(err);
              });
            };
            try {
              if (cfg.useTls && tlsMod && typeof tlsMod.connect === 'function') {
                const tlsOpts = typeof cfg.opts.tls === 'object' && cfg.opts.tls !== null ? Object.assign({}, cfg.opts.tls) : {};
                tlsOpts.host = cfg.host;
                tlsOpts.port = cfg.port;
                sock = tlsMod.connect(tlsOpts, onConn);
              } else if (cfg.socketPath) {
                sock = netMod.createConnection({ path: cfg.socketPath }, onConn);
              } else {
                sock = netMod.createConnection({ host: cfg.host, port: cfg.port }, onConn);
              }
            } catch (err) {
              this._connectPromise = null;
              reject(err);
              return;
            }
            this._socket = sock;
            sock.on('data', (chunk) => this._onData(chunk));
            sock.on('error', (err) => {
              if (this._connectPromise) {
                this._connectPromise = null;
                reject(err);
              }
              this._failAll(err);
            });
            sock.on('close', () => {
              const wasConnected = this._connected;
              this._connected = false;
              this._socket = null;
              const closeErr = new Error('Connection closed');
              closeErr.code = 'ERR_REDIS_CONNECTION_CLOSED';
              if (this._connectPromise) {
                this._connectPromise = null;
                reject(closeErr);
              }
              this._failAll(closeErr);
              if (wasConnected && typeof this.onclose === 'function') {
                try { this.onclose(closeErr); } catch {}
              }
            });
          });
          return this._connectPromise;
        }
        _onData(chunk) {
          const buf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk);
          this._recvBuf = this._recvBuf.length > 0 ? BufferCtor.concat([this._recvBuf, buf]) : buf;
          let offset = 0;
          while (offset < this._recvBuf.length) {
            const parsed = parseRespFrame(this._recvBuf, offset);
            if (!parsed) break;
            offset = parsed.nextOffset;
            if (parsed.isPush) continue;
            const pending = this._inFlight.shift();
            if (!pending) continue;
            if (parsed.value && typeof parsed.value === 'object' && parsed.value[RESP_ERR_TAG]) {
              pending.reject(parsed.value[RESP_ERR_TAG]);
            } else {
              pending.resolve(parsed.value);
            }
          }
          if (offset > 0) {
            this._recvBuf = offset < this._recvBuf.length ? this._recvBuf.subarray(offset) : BufferCtor.alloc(0);
          }
        }
        _failAll(err) {
          while (this._inFlight.length > 0) {
            this._inFlight.shift().reject(err);
          }
          while (this._offlineQueue.length > 0) {
            this._offlineQueue.shift().reject(err);
          }
        }
        _flushOfflineQueue() {
          while (this._offlineQueue.length > 0 && this._socket && !this._socket.destroyed) {
            const item = this._offlineQueue.shift();
            this._inFlight.push({ resolve: item.resolve, reject: item.reject });
            this._socket.write(item.payload);
          }
        }
        _sendRaw(parts, immediate) {
          const payload = encodeCommand(parts);
          return new Promise((resolve, reject) => {
            if (immediate && this._socket && !this._socket.destroyed) {
              this._inFlight.push({ resolve, reject });
              this._socket.write(payload);
              return;
            }
            if (this._connected && !this._connectPromise && this._socket && !this._socket.destroyed) {
              this._inFlight.push({ resolve, reject });
              this._socket.write(payload);
              return;
            }
            this._offlineQueue.push({ payload, resolve, reject });
            this.connect().catch(() => {});
          });
        }
        send(command, args) {
          if (this._closed) {
            const err = new Error('Connection closed');
            err.code = 'ERR_REDIS_CONNECTION_CLOSED';
            return Promise.reject(err);
          }
          const parts = [String(command)];
          if (Array.isArray(args)) {
            for (let i = 0; i < args.length; i++) parts.push(args[i]);
          }
          return this._sendRaw(parts, false);
        }
        ping(msg) { return this.send('PING', msg !== undefined ? [msg] : []); }
        get(key) { return this.send('GET', [key]); }
        set(key, value, ...rest) { return this.send('SET', [key, value, ...rest]); }
        del(...keys) { return this.send('DEL', keys); }
        exists(key) { return this.send('EXISTS', [key]).then((n) => Boolean(n)); }
        incr(key) { return this.send('INCR', [key]); }
        decr(key) { return this.send('DECR', [key]); }
        expire(key, seconds) { return this.send('EXPIRE', [key, seconds]); }
        ttl(key) { return this.send('TTL', [key]); }
        hget(key, field) { return this.send('HGET', [key, field]); }
        hset(key, ...pairs) { return this.send('HSET', [key, ...pairs]); }
        hmget(key, fields) { return this.send('HMGET', [key, ...(Array.isArray(fields) ? fields : [fields])]); }
        hmset(key, fields) { return this.send('HMSET', [key, ...(Array.isArray(fields) ? fields : [fields])]); }
        hdel(key, ...fields) { return this.send('HDEL', [key, ...fields]); }
        hgetall(key) { return this.send('HGETALL', [key]); }
        sadd(key, ...members) { return this.send('SADD', [key, ...members]); }
        srem(key, ...members) { return this.send('SREM', [key, ...members]); }
        smembers(key) { return this.send('SMEMBERS', [key]); }
        sismember(key, member) { return this.send('SISMEMBER', [key, member]).then((n) => Boolean(n)); }
        lpush(key, ...values) { return this.send('LPUSH', [key, ...values]); }
        rpush(key, ...values) { return this.send('RPUSH', [key, ...values]); }
        lpop(key) { return this.send('LPOP', [key]); }
        rpop(key) { return this.send('RPOP', [key]); }
        lrange(key, start, stop) { return this.send('LRANGE', [key, start, stop]); }
        publish(channel, message) { return this.send('PUBLISH', [channel, message]); }
        close() {
          this._closed = true;
          this._connected = false;
          const sock = this._socket;
          this._socket = null;
          const err = new Error('Connection closed');
          err.code = 'ERR_REDIS_CONNECTION_CLOSED';
          this._failAll(err);
          if (sock) {
            try { sock.destroy(); } catch {}
          }
        }
      };
    };
    const RedisClientCtor = makeRedisClientClass();
    if (typeof bunApi.RedisClient !== 'function') {
      bunApi.RedisClient = RedisClientCtor;
    }
    let defaultRedisClient = null;
    const getDefaultRedis = () => {
      if (!defaultRedisClient) defaultRedisClient = new RedisClientCtor();
      return defaultRedisClient;
    };
    const defineRedisProp = (target) => {
      if (!Object.getOwnPropertyDescriptor(target, 'redis')) {
        Object.defineProperty(target, 'redis', {
          get: getDefaultRedis,
          set(v) {
            Object.defineProperty(target, 'redis', { value: v, writable: true, enumerable: true, configurable: true });
          },
          enumerable: true,
          configurable: true,
        });
      }
    };
    defineRedisProp(bunApi);
    if (builtins.bun === undefined) {
      builtins.bun = {
        ...bunApi,
        default: bunApi,
        RedisClient: RedisClientCtor,
      };
      defineRedisProp(builtins.bun);
    } else {
      if (!builtins.bun.RedisClient) builtins.bun.RedisClient = RedisClientCtor;
      if (builtins.bun !== bunApi) defineRedisProp(builtins.bun);
    }
    const ensureBuiltin = (name, mod) => {
      if (!Object.getOwnPropertyDescriptor(builtins, 'node:' + name) && !Object.getOwnPropertyDescriptor(builtins, name)) {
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
    const isIpFn = (s) => (/^(\d{1,3}\.){3}\d{1,3}$/.test(String(s)) ? 4 : String(s).includes(':') ? 6 : 0);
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
    if (!Object.prototype.hasOwnProperty.call(builtins, 'dns')) {
      builtins['node:dns'] = builtins.dns = osDnsMod;
    }
    if (!Object.prototype.hasOwnProperty.call(builtins, 'dns/promises')) {
      builtins['node:dns/promises'] = builtins['dns/promises'] = osDnsPromises;
    }
    if (typeof globalThis.Home === 'object' && globalThis.Home && typeof globalThis.Home.createRequire !== 'function') {
      globalThis.Home.createRequire = () => homeRequire;
    }
    if (!Object.getOwnPropertyDescriptor(bunApi, 'password') && cryptoMod && typeof cryptoMod.pbkdf2Sync === 'function') {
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
    if (typeof globalThis.CompressionStream !== 'function' && (Object.prototype.hasOwnProperty.call(builtins, 'zlib') || Object.prototype.hasOwnProperty.call(builtins, 'node:zlib'))) {
      const zlibMod = builtins.zlib || builtins['node:zlib'];
      function makeZlibTransform(format, compress) {
        const fmt = String(format || '').toLowerCase();
        const chunks = [];
        let ctrl;
        const readable = new globalThis.ReadableStream({
          start(c) { ctrl = c; },
        });
        const writable = {
          getWriter() {
            return {
              async write(chunk) {
                if (chunk !== undefined && chunk !== null) chunks.push(toUint8(chunk));
              },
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
        constructor(format) {
          const pair = makeZlibTransform(format, true);
          this.readable = pair.readable;
          this.writable = pair.writable;
        }
      };
      globalThis.DecompressionStream = class DecompressionStream {
        constructor(format) {
          const pair = makeZlibTransform(format, false);
          this.readable = pair.readable;
          this.writable = pair.writable;
        }
      };
    }
    if (typeof globalThis.Intl === 'undefined') {
      const MONTHS_EN = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
      const MONTHS_EN_LONG = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
      const MONTHS_ES = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];
      const WEEKDAYS_EN_SHORT = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
      const WEEKDAYS_EN_LONG = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
      const pad2 = n => String(n).padStart(2, '0');
      const resolveLocalTz = () => {
        if (typeof tzLocalNameNative === 'function') {
          const z = tzLocalNameNative();
          if (typeof z === 'string' && z.length > 0) return z;
        }
        return (process.env && process.env.TZ) || 'UTC';
      };
      const computeTzParts = (dt, tz) => {
        const ms = dt.getTime();
        if (!Number.isFinite(ms)) throw new RangeError('Invalid time value');
        if (typeof tzPartsNative === 'function') {
          const raw = tzPartsNative(ms, tz);
          if (typeof raw === 'string' && raw.length > 2) {
            const arr = JSON.parse(raw);
            return { y: arr[0], m: arr[1], day: arr[2], h: arr[3], min: arr[4], sec: arr[5], wd: arr[6] };
          }
        }
        return {
          y: dt.getUTCFullYear(),
          m: dt.getUTCMonth() + 1,
          day: dt.getUTCDate(),
          h: dt.getUTCHours(),
          min: dt.getUTCMinutes(),
          sec: dt.getUTCSeconds(),
          wd: dt.getUTCDay(),
        };
      };
      function DateTimeFormat(locale, opts) {
        if (!(this instanceof DateTimeFormat)) return new DateTimeFormat(locale, opts);
        const o = opts && typeof opts === 'object' ? { ...opts } : {};
        this._locale = Array.isArray(locale) ? (locale[0] || 'en-US') : (locale || 'en-US');
        this._opts = o;
        this._tz = o.timeZone ? String(o.timeZone) : resolveLocalTz();
        if (o.timeZone && typeof tzPartsNative === 'function') {
          if (tzPartsNative(0, this._tz) === null) {
            throw new RangeError(`Invalid time zone specified: ${this._tz}`);
          }
        }
      }
      DateTimeFormat.prototype.resolvedOptions = function resolvedOptions() {
        return { locale: this._locale, timeZone: this._tz, calendar: 'gregory', numberingSystem: 'latn' };
      };
      DateTimeFormat.prototype.formatToParts = function formatToParts(d) {
        const dt = d instanceof Date ? d : new Date(d ?? Date.now());
        const p = computeTzParts(dt, this._tz);
        const parts = [];
        const o = this._opts;
        if (o.weekday) {
          parts.push({ type: 'weekday', value: o.weekday === 'long' ? WEEKDAYS_EN_LONG[p.wd] : WEEKDAYS_EN_SHORT[p.wd] });
          parts.push({ type: 'literal', value: ', ' });
        }
        parts.push(
          { type: 'year', value: String(p.y) }, { type: 'literal', value: '-' },
          { type: 'month', value: o.month === 'short' ? MONTHS_EN[p.m - 1] : (o.month === 'long' ? MONTHS_EN_LONG[p.m - 1] : pad2(p.m)) }, { type: 'literal', value: '-' },
          { type: 'day', value: pad2(p.day) }, { type: 'literal', value: ' ' },
          { type: 'hour', value: pad2(p.h) }, { type: 'literal', value: ':' },
          { type: 'minute', value: pad2(p.min) }, { type: 'literal', value: ':' },
          { type: 'second', value: pad2(p.sec) },
        );
        return parts;
      };
      DateTimeFormat.prototype.format = function format(d) {
        const dt = d instanceof Date ? d : new Date(d ?? Date.now());
        const p = computeTzParts(dt, this._tz);
        const mi = p.m - 1;
        const o = this._opts;
        if (o.hour && !o.year && !o.month && !o.day) {
          return o.minute ? `${pad2(p.h)}:${pad2(p.min)}` : pad2(p.h);
        }
        if (o.month === 'short' && o.day) {
          const isEs = String(this._locale).toLowerCase().startsWith('es');
          const names = isEs ? MONTHS_ES : MONTHS_EN;
          const datePart = isEs
            ? (o.year ? `${p.day} ${names[mi]} ${p.y}` : `${p.day} ${names[mi]}`)
            : (o.year ? `${names[mi]} ${p.day}, ${p.y}` : `${names[mi]} ${p.day}`);
          return o.hour ? `${datePart}, ${pad2(p.h)}:${pad2(p.min)}` : datePart;
        }
        if (o.year && o.month && o.day) {
          const base = `${p.y}-${pad2(p.m)}-${pad2(p.day)}`;
          return o.hour ? `${base}, ${pad2(p.h)}:${pad2(p.min)}` : base;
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
