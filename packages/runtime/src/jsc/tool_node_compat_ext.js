// Extended Node.js, Bun, and Web Platform compatibility layer for `home-tool`
// test/compatibility mode. Activated strictly inside `test_mode` so `home-tool run`
// profile contracts remain completely untouched.
globalThis.__home_tool_install_compat_ext = function(builtins) {
  'use strict';
  const Buffer = globalThis.Buffer;
  const { EventEmitter } = builtins.events;
  const stream = builtins.stream;
  const { Readable, Writable, Duplex, Transform, PassThrough } = stream;

  function nodeErr(code, message, Ctor = Error) {
    const e = new Ctor(message);
    e.code = code;
    return e;
  }

  // ---- 1. Timers: refresh(), [Symbol.dispose](), hasRef(), arg validation ----
  {
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const origSetInterval = globalThis.setInterval;
    const origClearInterval = globalThis.clearInterval;
    const origSetImmediate = globalThis.setImmediate;
    const origClearImmediate = globalThis.clearImmediate;

    const handleMap = new WeakMap();
    function wrapTimer(kind, fn, delay, args) {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      const d = Number(delay);
      const effDelay = Number.isFinite(d) && d > 0 ? Math.min(d, 2147483647) : 1;
      const createInner = () => (kind === 'interval'
        ? origSetInterval(fn, effDelay, ...args)
        : kind === 'immediate'
          ? origSetImmediate(fn, ...args)
          : origSetTimeout(fn, Number.isFinite(d) && d >= 0 ? Math.min(d, 2147483647) : 0, ...args));
      let inner = createInner();
      let refd = true;
      const wrapper = {
        ref() {
          refd = true;
          if (inner && typeof inner.ref === 'function') inner.ref();
          return wrapper;
        },
        unref() {
          refd = false;
          if (inner && typeof inner.unref === 'function') inner.unref();
          return wrapper;
        },
        hasRef() {
          return refd;
        },
        refresh() {
          if (kind === 'interval') origClearInterval(inner);
          else if (kind === 'immediate') origClearImmediate(inner);
          else origClearTimeout(inner);
          inner = createInner();
          if (!refd && inner && typeof inner.unref === 'function') inner.unref();
          handleMap.set(wrapper, inner);
          return wrapper;
        },
        [Symbol.toPrimitive]() {
          return typeof inner === 'number' ? inner : (inner && typeof inner[Symbol.toPrimitive] === 'function' ? Number(inner) : 0);
        },
        [Symbol.dispose]() {
          if (kind === 'interval') origClearInterval(inner);
          else if (kind === 'immediate') origClearImmediate(inner);
          else origClearTimeout(inner);
        },
      };
      handleMap.set(wrapper, inner);
      return wrapper;
    }

    globalThis.setTimeout = function setTimeout(fn, delay, ...args) {
      return wrapTimer('timeout', fn, delay, args);
    };
    globalThis.clearTimeout = function clearTimeout(id) {
      const inner = id && typeof id === 'object' && handleMap.has(id) ? handleMap.get(id) : id;
      return origClearTimeout(inner);
    };
    globalThis.setInterval = function setInterval(fn, delay, ...args) {
      return wrapTimer('interval', fn, delay, args);
    };
    globalThis.clearInterval = function clearInterval(id) {
      const inner = id && typeof id === 'object' && handleMap.has(id) ? handleMap.get(id) : id;
      return origClearInterval(inner);
    };
    globalThis.setImmediate = function setImmediate(fn, ...args) {
      return wrapTimer('immediate', fn, 0, args);
    };
    globalThis.clearImmediate = function clearImmediate(id) {
      const inner = id && typeof id === 'object' && handleMap.has(id) ? handleMap.get(id) : id;
      return origClearImmediate(inner);
    };
    if (builtins.timers) {
      builtins.timers.setTimeout = globalThis.setTimeout;
      builtins.timers.clearTimeout = globalThis.clearTimeout;
      builtins.timers.setInterval = globalThis.setInterval;
      builtins.timers.clearInterval = globalThis.clearInterval;
      builtins.timers.setImmediate = globalThis.setImmediate;
      builtins.timers.clearImmediate = globalThis.clearImmediate;
    }
  }

  // ---- 2. process POSIX identity & helpers ----
  if (globalThis.process) {
    const p = globalThis.process;
    let cachedUserInfo = null;
    function getUser() {
      if (!cachedUserInfo) {
        try { cachedUserInfo = builtins.os.userInfo(); } catch { cachedUserInfo = { uid: 501, gid: 20 }; }
      }
      return cachedUserInfo;
    }
    if (typeof p.getuid !== 'function') p.getuid = () => getUser().uid ?? 501;
    if (typeof p.geteuid !== 'function') p.geteuid = () => getUser().uid ?? 501;
    if (typeof p.getgid !== 'function') p.getgid = () => getUser().gid ?? 20;
    if (typeof p.getegid !== 'function') p.getegid = () => getUser().gid ?? 20;
    if (typeof p.getgroups !== 'function') p.getgroups = () => [getUser().gid ?? 20];
    let currentUmask = 0o022;
    if (typeof p.umask !== 'function') {
      p.umask = function umask(mask) {
        const prev = currentUmask;
        if (mask !== undefined) {
          const n = typeof mask === 'string' ? parseInt(mask, 8) : Number(mask);
          if (!Number.isInteger(n) || n < 0 || n > 0o777) {
            throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "mask" is out of range.', RangeError);
          }
          currentUmask = n;
        }
        return prev;
      };
    }
    if (typeof p.hrtime !== 'function') {
      const hrtime = function hrtime(prev) {
        const ms = typeof performance !== 'undefined' ? performance.now() : Date.now();
        let sec = Math.floor(ms / 1000);
        let ns = Math.floor((ms % 1000) * 1e6);
        if (Array.isArray(prev)) {
          sec -= prev[0];
          ns -= prev[1];
          if (ns < 0) { sec -= 1; ns += 1e9; }
        }
        return [sec, ns];
      };
      hrtime.bigint = function bigint() {
        const [s, ns] = hrtime();
        return BigInt(s) * 1000000000n + BigInt(ns);
      };
      p.hrtime = hrtime;
    } else if (typeof p.hrtime.bigint !== 'function') {
      p.hrtime.bigint = function bigint() {
        const [s, ns] = p.hrtime();
        return BigInt(s) * 1000000000n + BigInt(ns);
      };
    }
    if (typeof p.cpuUsage !== 'function') {
      p.cpuUsage = function cpuUsage(prev) {
        const us = Math.floor((typeof performance !== 'undefined' ? performance.now() : 0) * 1000);
        return { user: Math.max(0, us - (prev ? prev.user : 0)), system: 0 };
      };
    }
    if (typeof p.resourceUsage !== 'function') {
      p.resourceUsage = () => ({
        userCPUTime: 0, systemCPUTime: 0, maxRSS: 32768, sharedMemorySize: 0,
        unsharedDataSize: 0, unsharedStackSize: 0, minorPageFault: 0, majorPageFault: 0,
        swappedOut: 0, fsRead: 0, fsWrite: 0, ipcSent: 0, ipcReceived: 0, signalsCount: 0,
        voluntaryContextSwitches: 0, involuntaryContextSwitches: 0,
      });
    }
    if (p.memoryUsage && typeof p.memoryUsage.rss !== 'function') {
      p.memoryUsage.rss = () => p.memoryUsage().rss;
    }
    if (!p.features) {
      p.features = { inspector: false, debug: false, uv: true, ipv6: true, tls_alpn: false, tls_sni: false, tls_ocsp: false, tls: false, cached_builtins: true };
    }
    if (!p.release) {
      p.release = { name: 'node', lts: 'Jod', sourceUrl: '', headersUrl: '' };
    }
    if (!p.allowedNodeEnvironmentFlags) {
      p.allowedNodeEnvironmentFlags = new Set(['--no-warnings', '--no-deprecation', '--trace-warnings', '--max-old-space-size', '--conditions', '--expose-gc']);
    }
  }

  // ---- 3. node:util extensions (debuglog, parseEnv, getSystemError*, toUSVString, aborted) ----
  if (builtins.util) {
    const util = builtins.util;
    const nodeDebugRaw = (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_DEBUG) || '';
    const debugPatterns = nodeDebugRaw
      .split(',')
      .map(s => s.trim().toUpperCase())
      .filter(Boolean)
      .map(pat => new RegExp('^' + pat.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$'));

    function isDebugEnabled(section) {
      const upper = String(section).toUpperCase();
      return debugPatterns.some(re => re.test(upper));
    }

    if (typeof util.debuglog !== 'function') {
      util.debuglog = function debuglog(section, cb) {
        if (typeof section !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "section" argument must be of type string.', TypeError);
        }
        const upper = section.toUpperCase();
        const enabled = isDebugEnabled(upper);
        const fn = function(...args) {
          if (!enabled) return;
          const formatted = typeof util.format === 'function' ? util.format(...args) : args.map(String).join(' ');
          const pid = globalThis.process ? globalThis.process.pid : 0;
          if (globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
            globalThis.process.stderr.write(`${upper} ${pid}: ${formatted}\n`);
          }
        };
        Object.defineProperty(fn, 'enabled', { value: enabled, enumerable: true, configurable: true });
        if (typeof cb === 'function') cb(fn);
        return fn;
      };
      util.debug = util.debuglog;
    }

    if (typeof util.parseEnv !== 'function') {
      util.parseEnv = function parseEnv(content) {
        if (typeof content !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "content" argument must be of type string.', TypeError);
        }
        const out = Object.create(null);
        const text = content.replace(/\r\n?/g, '\n');
        let i = 0;
        const len = text.length;
        while (i < len) {
          // Skip leading whitespace and blank/comment lines
          while (i < len && (text[i] === ' ' || text[i] === '\t' || text[i] === '\n')) i++;
          if (i >= len) break;
          if (text[i] === '#') {
            while (i < len && text[i] !== '\n') i++;
            continue;
          }
          if (text.startsWith('export', i) && (text[i + 6] === ' ' || text[i + 6] === '\t')) {
            i += 6;
            while (i < len && (text[i] === ' ' || text[i] === '\t')) i++;
          }
          const eqIdx = text.indexOf('=', i);
          const nlIdx = text.indexOf('\n', i);
          if (eqIdx === -1 || (nlIdx !== -1 && nlIdx < eqIdx)) {
            i = nlIdx === -1 ? len : nlIdx + 1;
            continue;
          }
          const key = text.slice(i, eqIdx).trim();
          i = eqIdx + 1;
          while (i < len && (text[i] === ' ' || text[i] === '\t')) i++;
          let val = '';
          if (i < len && (text[i] === '"' || text[i] === "'" || text[i] === '`')) {
            const quote = text[i++];
            const start = i;
            let closed = false;
            let buf = '';
            while (i < len) {
              const ch = text[i];
              if (ch === quote) { i++; closed = true; break; }
              if (quote === '"' && ch === '\\' && i + 1 < len) {
                const nxt = text[i + 1];
                if (nxt === 'n') { buf += '\n'; i += 2; continue; }
                if (nxt === 'r') { buf += '\r'; i += 2; continue; }
                if (nxt === 't') { buf += '\t'; i += 2; continue; }
                if (nxt === '"' || nxt === '\\') { buf += nxt; i += 2; continue; }
              }
              buf += ch;
              i++;
            }
            val = closed ? buf : text.slice(start - 1, i).trim();
            while (i < len && text[i] !== '\n') i++;
          } else {
            const endLine = nlIdx === -1 ? len : nlIdx;
            let raw = text.slice(i, endLine);
            const hashIdx = raw.indexOf('#');
            if (hashIdx !== -1) raw = raw.slice(0, hashIdx);
            val = raw.trim();
            i = endLine;
          }
          if (key) out[key] = val;
        }
        return Object.assign({}, out);
      };
    }

    const SYS_ERRS = new Map([
      [-1, ['EPERM', 'operation not permitted']],
      [-2, ['ENOENT', 'no such file or directory']],
      [-9, ['EBADF', 'bad file descriptor']],
      [-13, ['EACCES', 'permission denied']],
      [-17, ['EEXIST', 'file already exists']],
      [-20, ['ENOTDIR', 'not a directory']],
      [-21, ['EISDIR', 'illegal operation on a directory']],
      [-22, ['EINVAL', 'invalid argument']],
      [-32, ['EPIPE', 'broken pipe']],
      [-35, ['EAGAIN', 'resource temporarily unavailable']],
      [-48, ['EADDRINUSE', 'address already in use']],
      [-54, ['ECONNRESET', 'connection reset by peer']],
      [-60, ['ETIMEDOUT', 'connection timed out']],
      [-61, ['ECONNREFUSED', 'connection refused']],
    ]);
    if (typeof util.getSystemErrorMap !== 'function') {
      util.getSystemErrorMap = () => new Map(SYS_ERRS);
    }
    if (typeof util.getSystemErrorName !== 'function') {
      util.getSystemErrorName = (err) => {
        if (typeof err !== 'number' || !Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[0] : `Unknown system error ${err}`;
      };
    }
    if (typeof util.getSystemErrorMessage !== 'function') {
      util.getSystemErrorMessage = (err) => {
        if (typeof err !== 'number' || !Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[1] : `Unknown system error ${err}`;
      };
    }
    if (typeof util.toUSVString !== 'function') {
      util.toUSVString = (str) => {
        const s = String(str);
        if (typeof s.toWellFormed === 'function') return s.toWellFormed();
        let out = '';
        for (let i = 0; i < s.length; i++) {
          const c = s.charCodeAt(i);
          if (c >= 0xd800 && c <= 0xdbff) {
            const next = i + 1 < s.length ? s.charCodeAt(i + 1) : 0;
            if (next >= 0xdc00 && next <= 0xdfff) { out += s[i] + s[++i]; }
            else out += '\ufffd';
          } else if (c >= 0xdc00 && c <= 0xdfff) {
            out += '\ufffd';
          } else {
            out += s[i];
          }
        }
        return out;
      };
    }
    if (typeof util.aborted !== 'function') {
      util.aborted = (signal) => {
        if (!signal || typeof signal !== 'object' || !('aborted' in signal)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.', TypeError);
        }
        if (signal.aborted) return Promise.resolve();
        return new Promise((resolve) => signal.addEventListener('abort', () => resolve(), { once: true }));
      };
    }
  }

  // ---- 4. node:zlib streaming classes + unzip + crc32 + option validation ----
  if (builtins.zlib) {
    const zlib = builtins.zlib;
    const origGzipSync = zlib.gzipSync;
    const origGunzipSync = zlib.gunzipSync;
    const origDeflateSync = zlib.deflateSync;
    const origInflateSync = zlib.inflateSync;
    const origDeflateRawSync = zlib.deflateRawSync;
    const origInflateRawSync = zlib.inflateRawSync;

    function validateZlibOpts(opts) {
      if (opts === undefined || opts === null) return {};
      if (typeof opts !== 'object') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      if (opts.chunkSize !== undefined) {
        if (typeof opts.chunkSize !== 'number' || Number.isNaN(opts.chunkSize)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.chunkSize" property must be of type number.', TypeError);
        if (opts.chunkSize < 64) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.chunkSize" is out of range. It must be >= 64.', RangeError);
      }
      if (opts.windowBits !== undefined) {
        if (typeof opts.windowBits !== 'number' || Number.isNaN(opts.windowBits)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.windowBits" property must be of type number.', TypeError);
        if (opts.windowBits < 8 || opts.windowBits > 15) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.windowBits" is out of range.', RangeError);
      }
      if (opts.level !== undefined) {
        if (typeof opts.level !== 'number' || Number.isNaN(opts.level)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.level" property must be of type number.', TypeError);
        if (opts.level < -1 || opts.level > 9) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.level" is out of range. It must be >= -1 and <= 9.', RangeError);
      }
      if (opts.memLevel !== undefined) {
        if (typeof opts.memLevel !== 'number' || Number.isNaN(opts.memLevel)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.memLevel" property must be of type number.', TypeError);
        if (opts.memLevel < 1 || opts.memLevel > 9) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.memLevel" is out of range. It must be >= 1 and <= 9.', RangeError);
      }
      if (opts.strategy !== undefined) {
        if (typeof opts.strategy !== 'number' || Number.isNaN(opts.strategy)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.strategy" property must be of type number.', TypeError);
        if (opts.strategy < 0 || opts.strategy > 4) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.strategy" is out of range.', RangeError);
      }
      if (opts.maxOutputLength !== undefined) {
        if (typeof opts.maxOutputLength !== 'number' || Number.isNaN(opts.maxOutputLength)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.maxOutputLength" property must be of type number.', TypeError);
        if (opts.maxOutputLength < 0) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.maxOutputLength" is out of range.', RangeError);
      }
      return opts;
    }

    function toZlibInput(input) {
      if (Buffer.isBuffer(input)) return input;
      if (ArrayBuffer.isView(input)) return Buffer.from(input.buffer, input.byteOffset, input.byteLength);
      if (input instanceof ArrayBuffer) return Buffer.from(input);
      if (typeof input === 'string') return Buffer.from(input, 'utf8');
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer, TypedArray, DataView, or ArrayBuffer.', TypeError);
    }

    function applyMaxOutput(buf, opts) {
      if (opts && typeof opts.maxOutputLength === 'number' && buf.byteLength > opts.maxOutputLength) {
        throw nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${opts.maxOutputLength} bytes`, RangeError);
      }
      return opts && opts.info ? { buffer: buf, engine: {} } : buf;
    }

    function wrapSync(origFn) {
      return function(input, opts) {
        const o = validateZlibOpts(opts);
        const buf = toZlibInput(input);
        const res = origFn(buf);
        return applyMaxOutput(res, o);
      };
    }

    zlib.gzipSync = wrapSync(origGzipSync);
    zlib.gunzipSync = wrapSync(origGunzipSync);
    zlib.deflateSync = wrapSync(origDeflateSync);
    zlib.inflateSync = wrapSync(origInflateSync);
    zlib.deflateRawSync = wrapSync(origDeflateRawSync);
    zlib.inflateRawSync = wrapSync(origInflateRawSync);
    zlib.unzipSync = function unzipSync(input, opts) {
      const o = validateZlibOpts(opts);
      const buf = toZlibInput(input);
      const isGzip = buf.byteLength >= 2 && buf[0] === 0x1f && buf[1] === 0x8b;
      const res = isGzip ? origGunzipSync(buf) : origInflateSync(buf);
      return applyMaxOutput(res, o);
    };

    function wrapAsync(syncFn) {
      return function(input, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => {
          try { cb(null, syncFn(input, opts)); } catch (err) { cb(err); }
        });
      };
    }
    zlib.gzip = wrapAsync(zlib.gzipSync);
    zlib.gunzip = wrapAsync(zlib.gunzipSync);
    zlib.deflate = wrapAsync(zlib.deflateSync);
    zlib.inflate = wrapAsync(zlib.inflateSync);
    zlib.deflateRaw = wrapAsync(zlib.deflateRawSync);
    zlib.inflateRaw = wrapAsync(zlib.inflateRawSync);
    zlib.unzip = wrapAsync(zlib.unzipSync);

    class ZlibBase extends Transform {
      constructor(syncFn, opts) {
        const o = validateZlibOpts(opts);
        super(o.highWaterMark !== undefined ? { highWaterMark: o.highWaterMark } : undefined);
        this._zlibSyncFn = syncFn;
        this._zlibOpts = o;
        this._zlibChunks = [];
        this.bytesWritten = 0;
        this.bytesRead = 0;
      }
      _transform(chunk, _enc, cb) {
        try {
          const b = toZlibInput(chunk);
          this.bytesWritten += b.byteLength;
          this._zlibChunks.push(b);
          cb();
        } catch (err) {
          cb(err);
        }
      }
      _flush(cb) {
        try {
          const all = this._zlibChunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(this._zlibChunks);
          this._zlibChunks = [];
          const out = this._zlibSyncFn(all, { ...this._zlibOpts, info: false });
          this.bytesRead = out.byteLength;
          if (out.byteLength > 0) this.push(out);
          cb();
        } catch (err) {
          cb(err);
        }
      }
      flush(_kind, cb) {
        if (typeof _kind === 'function') cb = _kind;
        if (typeof cb === 'function') queueMicrotask(() => cb());
      }
      params(_level, _strategy, cb) {
        if (typeof cb === 'function') queueMicrotask(() => cb());
      }
      reset() {
        this._zlibChunks = [];
      }
      close(cb) {
        this.destroy();
        if (typeof cb === 'function') queueMicrotask(() => cb());
      }
    }

    class Gzip extends ZlibBase { constructor(o) { super(zlib.gzipSync, o); } }
    class Gunzip extends ZlibBase { constructor(o) { super(zlib.gunzipSync, o); } }
    class Deflate extends ZlibBase { constructor(o) { super(zlib.deflateSync, o); } }
    class Inflate extends ZlibBase { constructor(o) { super(zlib.inflateSync, o); } }
    class DeflateRaw extends ZlibBase { constructor(o) { super(zlib.deflateRawSync, o); } }
    class InflateRaw extends ZlibBase { constructor(o) { super(zlib.inflateRawSync, o); } }
    class Unzip extends ZlibBase { constructor(o) { super(zlib.unzipSync, o); } }

    zlib.ZlibBase = ZlibBase;
    zlib.Gzip = Gzip;
    zlib.Gunzip = Gunzip;
    zlib.Deflate = Deflate;
    zlib.Inflate = Inflate;
    zlib.DeflateRaw = DeflateRaw;
    zlib.InflateRaw = InflateRaw;
    zlib.Unzip = Unzip;
    zlib.createGzip = (o) => new Gzip(o);
    zlib.createGunzip = (o) => new Gunzip(o);
    zlib.createDeflate = (o) => new Deflate(o);
    zlib.createInflate = (o) => new Inflate(o);
    zlib.createDeflateRaw = (o) => new DeflateRaw(o);
    zlib.createInflateRaw = (o) => new InflateRaw(o);
    zlib.createUnzip = (o) => new Unzip(o);

    // IEEE 802.3 CRC-32 (Node 22+ zlib.crc32)
    const crcTable = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
      let c = i;
      for (let j = 0; j < 8; j++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
      crcTable[i] = c >>> 0;
    }
    zlib.crc32 = function crc32(data, value = 0) {
      if (typeof value !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.', TypeError);
      }
      if (!Number.isInteger(value) || value < 0 || value > 0xffffffff) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "value" is out of range. It must be >= 0 and <= 4294967295.', RangeError);
      }
      const buf = toZlibInput(data);
      let crc = (value ^ 0xffffffff) >>> 0;
      for (let i = 0; i < buf.byteLength; i++) {
        crc = (crcTable[(crc ^ buf[i]) & 0xff] ^ (crc >>> 8)) >>> 0;
      }
      return (crc ^ 0xffffffff) >>> 0;
    };
  }

  // ---- 5. Web CompressionStream/DecompressionStream, stream/web, _stream_*, stream/iter ----
  if (typeof globalThis.CompressionStream !== 'function' && builtins.zlib && typeof globalThis.TransformStream === 'function') {
    const FORMATS = {
      gzip: [() => builtins.zlib.gzipSync, () => builtins.zlib.gunzipSync],
      deflate: [() => builtins.zlib.deflateSync, () => builtins.zlib.inflateSync],
      'deflate-raw': [() => builtins.zlib.deflateRawSync, () => builtins.zlib.inflateRawSync],
    };
    globalThis.CompressionStream = class CompressionStream extends globalThis.TransformStream {
      constructor(format) {
        const entry = FORMATS[format];
        if (!entry) throw new TypeError(`Unsupported compression format: ${format}`);
        const chunks = [];
        super({
          transform(chunk) { chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)); },
          flush(controller) {
            const out = entry[0]()(Buffer.concat(chunks));
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
      }
    };
    globalThis.DecompressionStream = class DecompressionStream extends globalThis.TransformStream {
      constructor(format) {
        const entry = FORMATS[format];
        if (!entry) throw new TypeError(`Unsupported decompression format: ${format}`);
        const chunks = [];
        super({
          transform(chunk) { chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)); },
          flush(controller) {
            const out = entry[1]()(Buffer.concat(chunks));
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
      }
    };
  }

  const streamWeb = {
    ReadableStream: globalThis.ReadableStream,
    WritableStream: globalThis.WritableStream,
    TransformStream: globalThis.TransformStream,
    ByteLengthQueuingStrategy: globalThis.ByteLengthQueuingStrategy || class ByteLengthQueuingStrategy { constructor(i) { this.highWaterMark = i.highWaterMark; } size(c) { return c.byteLength; } },
    CountQueuingStrategy: globalThis.CountQueuingStrategy || class CountQueuingStrategy { constructor(i) { this.highWaterMark = i.highWaterMark; } size() { return 1; } },
    TextEncoderStream: globalThis.TextEncoderStream,
    TextDecoderStream: globalThis.TextDecoderStream,
    CompressionStream: globalThis.CompressionStream,
    DecompressionStream: globalThis.DecompressionStream,
  };
  builtins['stream/web'] = streamWeb;
  builtins['node:stream/web'] = streamWeb;
  builtins._stream_readable = builtins['node:_stream_readable'] = Readable;
  builtins._stream_writable = builtins['node:_stream_writable'] = Writable;
  builtins._stream_duplex = builtins['node:_stream_duplex'] = Duplex;
  builtins._stream_transform = builtins['node:_stream_transform'] = Transform;
  builtins._stream_passthrough = builtins['node:_stream_passthrough'] = PassThrough;

  if (typeof stream.addAbortSignal !== 'function') {
    stream.addAbortSignal = function addAbortSignal(signal, s) {
      if (!signal || typeof signal !== 'object' || !('aborted' in signal)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be an instance of AbortSignal.', TypeError);
      }
      const onAbort = () => {
        const err = signal.reason !== undefined ? signal.reason : nodeErr('ABORT_ERR', 'The operation was aborted');
        if (s && typeof s.destroy === 'function') s.destroy(err);
      };
      if (signal.aborted) onAbort();
      else signal.addEventListener('abort', onAbort, { once: true });
      return s;
    };
  }
  if (typeof stream.isErrored !== 'function') stream.isErrored = (s) => Boolean(s && s.errored);
  if (typeof stream.isReadable !== 'function') stream.isReadable = (s) => Boolean(s && !s.destroyed && !s.readableEnded);
  if (typeof stream.isWritable !== 'function') stream.isWritable = (s) => Boolean(s && !s.destroyed && !s.writableEnded);
  if (typeof stream.isDestroyed !== 'function') stream.isDestroyed = (s) => Boolean(s && s.destroyed);
  if (typeof stream.isDisturbed !== 'function') stream.isDisturbed = (s) => Boolean(s && s.readableDidRead);

  // Node 24/25 `node:stream/iter` async-iterable batch stream module
  if (!builtins['stream/iter']) {
    const encoder = new TextEncoder();
    const decoder = new TextDecoder();
    const toStreamable = Symbol.for('Stream.toStreamable');
    const toAsyncStreamable = Symbol.for('Stream.toAsyncStreamable');

    function chunkToU8(val) {
      if (val instanceof Uint8Array) return val;
      if (typeof val === 'string') return encoder.encode(val);
      if (ArrayBuffer.isView(val)) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
      if (val instanceof ArrayBuffer) return new Uint8Array(val);
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Expected string, Uint8Array, ArrayBufferView, or ArrayBuffer.', TypeError);
    }

    function normalizeBatch(item) {
      if (Array.isArray(item)) return item.map(chunkToU8);
      return [chunkToU8(item)];
    }

    async function* from(source) {
      if (source === null || source === undefined) return;
      if (typeof source === 'string' || source instanceof Uint8Array || ArrayBuffer.isView(source) || source instanceof ArrayBuffer) {
        yield [chunkToU8(source)];
        return;
      }
      if (typeof source[toAsyncStreamable] === 'function') {
        yield* from(await source[toAsyncStreamable]());
        return;
      }
      if (typeof source[toStreamable] === 'function') {
        yield* from(source[toStreamable]());
        return;
      }
      if (typeof source[Symbol.asyncIterator] === 'function') {
        for await (const item of source) yield normalizeBatch(item);
        return;
      }
      if (typeof source[Symbol.iterator] === 'function') {
        for (const item of source) yield normalizeBatch(item);
        return;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Source is not streamable.', TypeError);
    }

    function* fromSync(source) {
      if (source === null || source === undefined) return;
      if (typeof source === 'string' || source instanceof Uint8Array || ArrayBuffer.isView(source) || source instanceof ArrayBuffer) {
        yield [chunkToU8(source)];
        return;
      }
      if (typeof source[toStreamable] === 'function') {
        yield* fromSync(source[toStreamable]());
        return;
      }
      if (typeof source[Symbol.iterator] === 'function') {
        for (const item of source) yield normalizeBatch(item);
        return;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Source is not sync streamable.', TypeError);
    }

    function applyTransform(src, tr, options) {
      if (typeof tr === 'function') {
        return (async function*() {
          for await (const batch of src) {
            const res = await tr(batch, options);
            if (res !== null && res !== undefined) {
              if (typeof res[Symbol.asyncIterator] === 'function') {
                for await (const sub of res) yield normalizeBatch(sub);
              } else if (Array.isArray(res)) {
                yield res.map(chunkToU8);
              } else {
                yield [chunkToU8(res)];
              }
            }
          }
          const flushRes = await tr(null, options);
          if (flushRes !== null && flushRes !== undefined) {
            yield normalizeBatch(flushRes);
          }
        })();
      }
      if (tr && typeof tr.transform === 'function') {
        return applyTransform(src, tr.transform.bind(tr), options);
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid transform.', TypeError);
    }

    function pull(source, ...rest) {
      let options = {};
      if (rest.length > 0 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].transform !== 'function') {
        options = rest.pop();
      }
      let cur = from(source);
      for (const tr of rest) cur = applyTransform(cur, tr, options);
      return cur;
    }

    function* pullSync(source, ...rest) {
      let options = {};
      if (rest.length > 0 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].transform !== 'function') {
        options = rest.pop();
      }
      let cur = fromSync(source);
      for (const tr of rest) {
        const fn = typeof tr === 'function' ? tr : tr.transform.bind(tr);
        const prev = cur;
        cur = (function*() {
          for (const batch of prev) {
            const res = fn(batch, options);
            if (res !== null && res !== undefined) yield normalizeBatch(res);
          }
          const f = fn(null, options);
          if (f !== null && f !== undefined) yield normalizeBatch(f);
        })();
      }
      yield* cur;
    }

    async function bytes(source, options) {
      const parts = [];
      let total = 0;
      const limit = options && typeof options.limit === 'number' ? options.limit : Infinity;
      for await (const batch of from(source)) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (total > limit) throw nodeErr('ERR_OUT_OF_RANGE', 'Stream exceeded byte limit.', RangeError);
          parts.push(chunk);
        }
      }
      const out = new Uint8Array(total);
      let off = 0;
      for (const p of parts) { out.set(p, off); off += p.byteLength; }
      return out;
    }

    function bytesSync(source, options) {
      const parts = [];
      let total = 0;
      const limit = options && typeof options.limit === 'number' ? options.limit : Infinity;
      for (const batch of fromSync(source)) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (total > limit) throw nodeErr('ERR_OUT_OF_RANGE', 'Stream exceeded byte limit.', RangeError);
          parts.push(chunk);
        }
      }
      const out = new Uint8Array(total);
      let off = 0;
      for (const p of parts) { out.set(p, off); off += p.byteLength; }
      return out;
    }

    async function text(source, options) {
      const b = await bytes(source, options);
      return new TextDecoder((options && options.encoding) || 'utf-8').decode(b);
    }

    function textSync(source, options) {
      const b = bytesSync(source, options);
      return new TextDecoder((options && options.encoding) || 'utf-8').decode(b);
    }

    async function arrayBuffer(source, options) {
      const b = await bytes(source, options);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }

    function arrayBufferSync(source, options) {
      const b = bytesSync(source, options);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }

    async function array(source, options) {
      const out = [];
      for await (const batch of from(source)) {
        for (const chunk of batch) out.push(chunk);
      }
      return out;
    }

    function arraySync(source) {
      const out = [];
      for (const batch of fromSync(source)) {
        for (const chunk of batch) out.push(chunk);
      }
      return out;
    }

    async function pipeTo(source, ...rest) {
      let options = {};
      if (rest.length > 1 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].write !== 'function') {
        options = rest.pop();
      }
      const writer = rest.pop();
      const src = pull(source, ...rest, options);
      let total = 0;
      for await (const batch of src) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (writer && typeof writer.write === 'function') await writer.write(chunk);
        }
      }
      if (!options.preventClose && writer && typeof writer.end === 'function') await writer.end();
      return total;
    }

    function pipeToSync(source, ...rest) {
      let options = {};
      if (rest.length > 1 && typeof rest[rest.length - 1] === 'object' && rest[rest.length - 1] !== null && typeof rest[rest.length - 1].writeSync !== 'function') {
        options = rest.pop();
      }
      const writer = rest.pop();
      const src = pullSync(source, ...rest, options);
      let total = 0;
      for (const batch of src) {
        for (const chunk of batch) {
          total += chunk.byteLength;
          if (writer && typeof writer.writeSync === 'function') writer.writeSync(chunk);
        }
      }
      if (!options.preventClose && writer && typeof writer.endSync === 'function') writer.endSync();
      return total;
    }

    function push(options) {
      const queue = [];
      let ended = false;
      let err = null;
      let waiter = null;
      const wake = () => { if (waiter) { const w = waiter; waiter = null; w(); } };
      const writer = {
        get desiredSize() { return Math.max(0, ((options && options.highWaterMark) || 16) - queue.length); },
        async write(chunk) {
          if (ended) throw nodeErr('ERR_INVALID_STATE', 'Writer already ended');
          queue.push([chunkToU8(chunk)]);
          wake();
        },
        writeSync(chunk) {
          if (ended) return false;
          queue.push([chunkToU8(chunk)]);
          wake();
          return true;
        },
        async end() { ended = true; wake(); return 0; },
        endSync() { ended = true; wake(); return 0; },
        async fail(reason) { err = reason || new Error('Failed'); ended = true; wake(); },
        failSync(reason) { err = reason || new Error('Failed'); ended = true; wake(); },
      };
      const readable = (async function*() {
        while (true) {
          while (queue.length > 0) yield queue.shift();
          if (err) throw err;
          if (ended) return;
          await new Promise(r => { waiter = r; });
        }
      })();
      return { writer, readable };
    }

    function tap(fn) {
      return async (batch) => { if (batch !== null) await fn(batch); return batch; };
    }
    function tapSync(fn) {
      return (batch) => { if (batch !== null) fn(batch); return batch; };
    }
    async function* merge(...sources) {
      for (const s of sources) yield* from(s);
    }

    function broadcast(options = {}) {
      const subscribers = new Set();
      let ended = false;
      let err = null;
      const pushBatch = (batch) => {
        for (const sub of subscribers) {
          sub.queue.push(batch);
          if (sub.wake) { const w = sub.wake; sub.wake = null; w(); }
        }
      };
      const wakeAll = () => {
        for (const sub of subscribers) {
          if (sub.wake) { const w = sub.wake; sub.wake = null; w(); }
        }
      };
      const writer = {
        get desiredSize() { return Math.max(0, (options.highWaterMark || 16)); },
        async write(chunk) {
          if (ended) throw nodeErr('ERR_INVALID_STATE', 'Broadcast already ended');
          pushBatch([chunkToU8(chunk)]);
        },
        writeSync(chunk) {
          if (ended) return false;
          pushBatch([chunkToU8(chunk)]);
          return true;
        },
        async end() { ended = true; wakeAll(); return 0; },
        endSync() { ended = true; wakeAll(); return 0; },
        async fail(reason) { err = reason || new Error('Failed'); ended = true; wakeAll(); },
        failSync(reason) { err = reason || new Error('Failed'); ended = true; wakeAll(); },
      };
      const bc = {
        get consumerCount() { return subscribers.size; },
        get bufferSize() { return 0; },
        push(...transforms) {
          const sub = { queue: [], wake: null };
          subscribers.add(sub);
          const gen = (async function*() {
            try {
              while (true) {
                while (sub.queue.length > 0) yield sub.queue.shift();
                if (err) throw err;
                if (ended) return;
                await new Promise(r => { sub.wake = r; });
              }
            } finally {
              subscribers.delete(sub);
            }
          })();
          return transforms.length > 0 ? pull(gen, ...transforms) : gen;
        },
        cancel(reason) { err = reason || null; ended = true; wakeAll(); },
      };
      return { writer, broadcast: bc };
    }

    const streamIter = {
      from, fromSync, pull, pullSync, pipeTo, pipeToSync,
      bytes, bytesSync, text, textSync, arrayBuffer, arrayBufferSync,
      array, arraySync, push, broadcast, tap, tapSync, merge,
      toStreamable, toAsyncStreamable,
      ondrain: () => Promise.resolve(true),
    };
    builtins['stream/iter'] = streamIter;
    builtins['node:stream/iter'] = streamIter;
  }

  // ---- 6. node:http Agent.prototype.createConnection & constants ----
  if (builtins.http) {
    if (builtins.http.Agent && builtins.net && typeof builtins.http.Agent.prototype.createConnection !== 'function') {
      builtins.http.Agent.prototype.createConnection = function createConnection(options, cb) {
        return builtins.net.createConnection(options, cb);
      };
    }
    if (builtins.http.maxHeaderSize === undefined) builtins.http.maxHeaderSize = 16384;
    if (typeof builtins.http.setMaxIdleHTTPParsers !== 'function') builtins.http.setMaxIdleHTTPParsers = () => {};
  }

  // ---- 7. node:assert enhanced AssertionError + partialDeepStrictEqual ----
  if (builtins.assert) {
    const assertMod = builtins.assert;
    class NodeAssertionError extends Error {
      constructor(options) {
        if (options === null || typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const hasMsg = options.message !== undefined;
        const msg = hasMsg
          ? String(options.message)
          : `Expected values to be ${options.operator || 'equal'}:\n${String(options.actual)} ${options.operator || '!=='} ${String(options.expected)}`;
        super(msg);
        this.name = 'AssertionError';
        this.code = 'ERR_ASSERTION';
        this.actual = options.actual;
        this.expected = options.expected;
        this.operator = options.operator;
        this.generatedMessage = !hasMsg;
        if (options.stackStartFn && typeof Error.captureStackTrace === 'function') {
          Error.captureStackTrace(this, options.stackStartFn);
        }
      }
      toString() {
        return `${this.name} [${this.code}]: ${this.message}`;
      }
    }
    assertMod.AssertionError = NodeAssertionError;
    if (assertMod.strict) assertMod.strict.AssertionError = NodeAssertionError;

    function isPartialMatch(actual, expected, seen = new WeakSet()) {
      if (Object.is(actual, expected)) return true;
      if (typeof actual !== 'object' || actual === null || typeof expected !== 'object' || expected === null) return false;
      if (seen.has(expected)) return true;
      seen.add(expected);
      if (Array.isArray(expected)) {
        if (!Array.isArray(actual)) return false;
        let ai = 0;
        for (const item of expected) {
          let found = false;
          while (ai < actual.length) {
            if (isPartialMatch(actual[ai++], item, seen)) { found = true; break; }
          }
          if (!found) return false;
        }
        return true;
      }
      for (const key of Object.keys(expected)) {
        if (!(key in actual)) return false;
        if (!isPartialMatch(actual[key], expected[key], seen)) return false;
      }
      return true;
    }
    assertMod.partialDeepStrictEqual = function partialDeepStrictEqual(actual, expected, message) {
      if (!isPartialMatch(actual, expected)) {
        throw new NodeAssertionError({ actual, expected, operator: 'partialDeepStrictEqual', message });
      }
    };
    if (assertMod.strict) assertMod.strict.partialDeepStrictEqual = assertMod.partialDeepStrictEqual;
  }

  // ---- 8. Buffer strict Node error codes & fs URL/flush support ----
  if (Buffer) {
    const origCompare = Buffer.compare;
    Buffer.compare = function compare(a, b) {
      if (!(a instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buf1" argument must be an instance of Buffer or Uint8Array.', TypeError);
      if (!(b instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buf2" argument must be an instance of Buffer or Uint8Array.', TypeError);
      return origCompare(a, b);
    };
    const origEquals = Buffer.prototype.equals;
    Buffer.prototype.equals = function equals(other) {
      if (!(other instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "otherBuffer" argument must be an instance of Buffer or Uint8Array.', TypeError);
      return origEquals.call(this, other);
    };
    const origConcat = Buffer.concat;
    Buffer.concat = function concat(list, totalLength) {
      if (!Array.isArray(list)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "list" argument must be an instance of Array.', TypeError);
      for (let i = 0; i < list.length; i++) {
        if (!(list[i] instanceof Uint8Array)) throw nodeErr('ERR_INVALID_ARG_TYPE', `The "list[${i}]" argument must be an instance of Buffer or Uint8Array.`, TypeError);
      }
      if (totalLength !== undefined) {
        if (typeof totalLength !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "totalLength" argument must be of type number.', TypeError);
        if (totalLength < 0 || !Number.isInteger(totalLength)) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "totalLength" is out of range.', RangeError);
      }
      return origConcat(list, totalLength);
    };
    const origByteLength = Buffer.byteLength;
    Buffer.byteLength = function byteLength(val, enc) {
      if (typeof val !== 'string' && !ArrayBuffer.isView(val) && !(val instanceof ArrayBuffer) && !(typeof SharedArrayBuffer !== 'undefined' && val instanceof SharedArrayBuffer)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "string" argument must be of type string or an instance of Buffer or ArrayBuffer.', TypeError);
      }
      return origByteLength(val, enc);
    };
  }

  // Normalize URL objects & `{ flush }` option on fs methods in test_mode
  if (builtins.fs && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
    const fs = builtins.fs;
    const toPath = (p) => (p && typeof p === 'object' && p.protocol === 'file:' && typeof p.href === 'string') ? builtins.url.fileURLToPath(p.href) : p;
    const cleanOpts = (o) => {
      if (o && typeof o === 'object' && 'flush' in o) {
        const copy = Object.assign({}, o);
        delete copy.flush;
        return copy;
      }
      return o;
    };
    for (const name of ['readFileSync', 'writeFileSync', 'appendFileSync', 'statSync', 'lstatSync', 'existsSync', 'mkdirSync', 'rmSync', 'rmdirSync', 'unlinkSync', 'readdirSync', 'realpathSync', 'openSync', 'accessSync']) {
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        const wrapped = function(p, ...rest) {
          if (rest.length > 0 && (name === 'writeFileSync' || name === 'appendFileSync')) {
            rest[rest.length - 1] = cleanOpts(rest[rest.length - 1]);
          }
          return orig.call(this, toPath(p), ...rest);
        };
        Object.assign(wrapped, orig);
        for (const sym of Object.getOwnPropertySymbols(orig)) {
          wrapped[sym] = orig[sym];
        }
        fs[name] = wrapped;
      }
    }
  }

  // ---- 9. RFC 6455 WebSocket client, Bun.cron.parse, node:tls/http2/inspector ----
  if (typeof globalThis.WebSocket !== 'function' && builtins.net && builtins.crypto) {
    const net = builtins.net;
    const crypto = builtins.crypto;
    class WebSocket extends EventTarget {
      constructor(url, protocols) {
        super();
        const u = new URL(String(url));
        if (u.protocol !== 'ws:' && u.protocol !== 'wss:') {
          throw new SyntaxError(`The URL's scheme must be either 'ws' or 'wss'. '${u.protocol}' is not allowed.`);
        }
        this.url = u.href;
        this.protocol = '';
        this.extensions = '';
        this.bufferedAmount = 0;
        this.binaryType = 'blob';
        this.readyState = 0; // CONNECTING
        this.onopen = null;
        this.onmessage = null;
        this.onerror = null;
        this.onclose = null;

        const port = Number(u.port) || (u.protocol === 'wss:' ? 443 : 80);
        const host = u.hostname || '127.0.0.1';
        const key = crypto.randomBytes(16).toString('base64');
        const sock = net.connect(port, host);
        this._sock = sock;
        let upgraded = false;
        let buf = Buffer.alloc(0);

        sock.on('connect', () => {
          const path = (u.pathname || '/') + (u.search || '');
          let req = `GET ${path} HTTP/1.1\r\nHost: ${u.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n`;
          if (protocols) req += `Sec-WebSocket-Protocol: ${Array.isArray(protocols) ? protocols.join(', ') : protocols}\r\n`;
          req += '\r\n';
          sock.write(req);
        });

        sock.on('data', (chunk) => {
          buf = Buffer.concat([buf, Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)]);
          if (!upgraded) {
            const idx = buf.indexOf('\r\n\r\n');
            if (idx === -1) return;
            const head = buf.subarray(0, idx).toString('utf8');
            buf = buf.subarray(idx + 4);
            if (!head.startsWith('HTTP/1.1 101')) {
              this._fail(new Error('WebSocket handshake failed'));
              return;
            }
            upgraded = true;
            this.readyState = 1; // OPEN
            const ev = new Event('open');
            if (typeof this.onopen === 'function') this.onopen(ev);
            this.dispatchEvent(ev);
          }
          // Parse RFC 6455 frames
          while (buf.byteLength >= 2) {
            const b0 = buf[0], b1 = buf[1];
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
              if (buf.byteLength < 4) break;
              len = (buf[2] << 8) | buf[3];
              off = 4;
            } else if (len === 127) {
              if (buf.byteLength < 10) break;
              len = Number(buf.readBigUInt64BE(2));
              off = 10;
            }
            const maskLen = masked ? 4 : 0;
            if (buf.byteLength < off + maskLen + len) break;
            let payload = buf.subarray(off + maskLen, off + maskLen + len);
            if (masked) {
              const mask = buf.subarray(off, off + 4);
              const unmasked = Buffer.allocUnsafe(len);
              for (let i = 0; i < len; i++) unmasked[i] = payload[i] ^ mask[i & 3];
              payload = unmasked;
            }
            buf = buf.subarray(off + maskLen + len);
            if (opcode === 0x8) {
              const code = payload.byteLength >= 2 ? ((payload[0] << 8) | payload[1]) : 1005;
              const reason = payload.byteLength > 2 ? payload.subarray(2).toString('utf8') : '';
              this._finishClose(code, reason, true);
              return;
            } else if (opcode === 0x9) {
              this._sendFrame(0xA, payload); // pong
            } else if (opcode === 0x1 || opcode === 0x2) {
              const data = opcode === 0x1
                ? payload.toString('utf8')
                : (this.binaryType === 'arraybuffer'
                    ? payload.buffer.slice(payload.byteOffset, payload.byteOffset + payload.byteLength)
                    : new Blob([payload]));
              const ev = new MessageEvent('message', { data });
              if (typeof this.onmessage === 'function') this.onmessage(ev);
              this.dispatchEvent(ev);
            }
          }
        });

        sock.on('error', (err) => this._fail(err));
        sock.on('close', () => {
          if (this.readyState !== 3) this._finishClose(1006, '', false);
        });
      }

      _sendFrame(opcode, payloadBuf) {
        if (!this._sock || this.readyState !== 1) return;
        const len = payloadBuf.byteLength;
        const mask = crypto.randomBytes(4);
        let header;
        if (len < 126) {
          header = Buffer.from([0x80 | opcode, 0x80 | len]);
        } else if (len < 65536) {
          header = Buffer.from([0x80 | opcode, 0x80 | 126, (len >> 8) & 0xff, len & 0xff]);
        } else {
          header = Buffer.alloc(10);
          header[0] = 0x80 | opcode;
          header[1] = 0x80 | 127;
          header.writeBigUInt64BE(BigInt(len), 2);
        }
        const masked = Buffer.allocUnsafe(len);
        for (let i = 0; i < len; i++) masked[i] = payloadBuf[i] ^ mask[i & 3];
        this._sock.write(Buffer.concat([header, mask, masked]));
      }

      send(data) {
        if (this.readyState === 0) throw new DOMException('WebSocket is still in CONNECTING state.', 'InvalidStateError');
        if (this.readyState !== 1) return;
        if (typeof data === 'string') {
          this._sendFrame(0x1, Buffer.from(data, 'utf8'));
        } else if (ArrayBuffer.isView(data)) {
          this._sendFrame(0x2, Buffer.from(data.buffer, data.byteOffset, data.byteLength));
        } else if (data instanceof ArrayBuffer) {
          this._sendFrame(0x2, Buffer.from(data));
        } else {
          this._sendFrame(0x1, Buffer.from(String(data), 'utf8'));
        }
      }

      close(code = 1000, reason = '') {
        if (this.readyState >= 2) return;
        this.readyState = 2;
        const rBuf = Buffer.from(String(reason), 'utf8');
        const payload = Buffer.alloc(2 + rBuf.byteLength);
        payload[0] = (code >> 8) & 0xff;
        payload[1] = code & 0xff;
        rBuf.copy(payload, 2);
        try { this._sendFrame(0x8, payload); } catch {}
        this._finishClose(code, String(reason), true);
      }

      _fail(err) {
        const ev = new Event('error');
        ev.error = err;
        ev.message = err && err.message || '';
        if (typeof this.onerror === 'function') this.onerror(ev);
        this.dispatchEvent(ev);
        this._finishClose(1006, '', false);
      }

      _finishClose(code, reason, wasClean) {
        if (this.readyState === 3) return;
        this.readyState = 3;
        if (this._sock && !this._sock.destroyed) this._sock.destroy();
        const ev = new Event('close');
        ev.code = code;
        ev.reason = reason;
        ev.wasClean = wasClean;
        if (typeof this.onclose === 'function') this.onclose(ev);
        this.dispatchEvent(ev);
      }
    }
    WebSocket.CONNECTING = 0;
    WebSocket.OPEN = 1;
    WebSocket.CLOSING = 2;
    WebSocket.CLOSED = 3;
    globalThis.WebSocket = WebSocket;
  }

  // Bun.cron.parse
  if (globalThis.Bun && !globalThis.Bun.cron) {
    const NICKNAMES = {
      '@yearly': '0 0 1 1 *', '@annually': '0 0 1 1 *', '@monthly': '0 0 1 * *',
      '@weekly': '0 0 * * 0', '@daily': '0 0 * * *', '@midnight': '0 0 * * *', '@hourly': '0 * * * *',
    };
    function parseField(part, min, max) {
      const set = new Set();
      for (const seg of part.split(',')) {
        const [rangePart, stepStr] = seg.split('/');
        const step = stepStr !== undefined ? Number(stepStr) : 1;
        if (!Number.isInteger(step) || step < 1) throw new Error(`Invalid cron step: ${seg}`);
        let start, end;
        if (rangePart === '*') { start = min; end = max; }
        else if (rangePart.includes('-')) {
          const [a, b] = rangePart.split('-').map(Number);
          if (!Number.isInteger(a) || !Number.isInteger(b) || a < min || b > max || a > b) throw new Error(`Invalid cron range: ${seg}`);
          start = a; end = b;
        } else {
          const n = Number(rangePart);
          if (!Number.isInteger(n) || n < min || n > max) throw new Error(`Invalid cron value: ${seg}`);
          start = n; end = stepStr !== undefined ? max : n;
        }
        for (let v = start; v <= end; v += step) set.add(v);
      }
      return set;
    }
    globalThis.Bun.cron = {
      parse(expr, relativeDate) {
        if (typeof expr !== 'string') throw new TypeError('Cron expression must be a string');
        const trimmed = expr.trim().toLowerCase();
        const expanded = NICKNAMES[trimmed] || trimmed;
        const fields = expanded.split(/\s+/);
        if (fields.length !== 5) throw new Error(`Invalid cron expression: ${expr}`);
        const mins = parseField(fields[0], 0, 59);
        const hours = parseField(fields[1], 0, 23);
        const doms = parseField(fields[2], 1, 31);
        const months = parseField(fields[3], 1, 12);
        const dows = parseField(fields[4], 0, 7);
        if (dows.has(7)) { dows.delete(7); dows.add(0); }
        const base = relativeDate !== undefined ? new Date(relativeDate) : new Date();
        if (Number.isNaN(base.getTime())) throw new TypeError('Invalid date');
        const d = new Date(base.getTime());
        d.setUTCSeconds(0, 0);
        d.setUTCMinutes(d.getUTCMinutes() + 1);
        const limit = d.getUTCFullYear() + 5;
        while (d.getUTCFullYear() <= limit) {
          if (!months.has(d.getUTCMonth() + 1)) {
            d.setUTCMonth(d.getUTCMonth() + 1, 1); d.setUTCHours(0, 0, 0, 0); continue;
          }
          if (!doms.has(d.getUTCDate()) || !dows.has(d.getUTCDay())) {
            d.setUTCDate(d.getUTCDate() + 1); d.setUTCHours(0, 0, 0, 0); continue;
          }
          if (!hours.has(d.getUTCHours())) {
            d.setUTCHours(d.getUTCHours() + 1, 0, 0, 0); continue;
          }
          if (!mins.has(d.getUTCMinutes())) {
            d.setUTCMinutes(d.getUTCMinutes() + 1, 0, 0); continue;
          }
          return d;
        }
        return null;
      },
    };
  }

  // Done.
};
