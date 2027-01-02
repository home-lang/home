// Lazy-loaded node:fs & node:fs/promises extensions (FileHandle, cp, glob, watch, ReadStream/WriteStream, Dir, statfs, POSIX validation).
globalThis.__home_tool_init_fs_ext = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, stream, Readable, Writable, nodeErr, kFileHandleBrand, normalizeFsWriteBufferArgs } = deps;
  let FileHandleCtor = null;
  if (builtins.fs && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
    const fs = builtins.fs;
    const fsRecv = (val) => {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      const t = typeof val;
      if (t === 'string') return ` Received type string ('${val}')`;
      if (t === 'number' || t === 'boolean') return ` Received type ${t} (${val})`;
      if (t === 'bigint') return ` Received type bigint (${val}n)`;
      if (t === 'symbol') return ` Received type symbol (${String(val)})`;
      if (t === 'function') return ` Received function ${val.name || ''}`;
      return ` Received an instance of ${(val.constructor && val.constructor.name) || 'Object'}`;
    };
    const toPath = (p, allowInvalid = false, argName = 'path') => {
      let resolved;
      if (typeof p === 'string') {
        resolved = p;
      } else if (p && typeof p === 'object' && typeof p.protocol === 'string' && typeof p.href === 'string' && typeof p.pathname === 'string') {
        if (p.protocol !== 'file:') {
          throw nodeErr('ERR_INVALID_URL_SCHEME', 'The URL must be of scheme file', TypeError);
        }
        if (/%00|\0/.test(p.pathname || p.href)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${argName}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
        }
        resolved = builtins.url.fileURLToPath(p);
      } else if (Buffer && Buffer.isBuffer(p)) {
        resolved = p.toString('utf8');
      } else if (p instanceof Uint8Array) {
        resolved = Buffer.from(p).toString('utf8');
      } else {
        if (allowInvalid) return p;
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${argName}" argument must be of type string or an instance of Buffer or URL.${fsRecv(p)}`, TypeError);
      }
      if (resolved.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${argName}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
      return resolved;
    };
    const parseFsMode = (mode) => {
      if (typeof mode === 'string' && /^[0-7]+$/.test(mode)) return parseInt(mode, 8);
      return mode;
    };
    const isUtf8Enc = (e) => {
      const l = String(e).toLowerCase();
      return l === 'utf8' || l === 'utf-8';
    };
    const validateEnc = (enc) => {
      if (enc === null || enc === undefined) return null;
      if (typeof enc !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "encoding" argument must be of type string.', TypeError);
      if (enc === 'buffer') return 'buffer';
      if (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(enc)) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${enc}'`, TypeError);
      }
      return enc;
    };
    const makeFsAbortError = (signal) => {
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      err.code = 'ABORT_ERR';
      if (signal && signal.reason !== undefined) err.cause = signal.reason;
      return err;
    };
    const validateAbortSignal = (opts) => {
      if (!opts || typeof opts !== 'object' || opts.signal === undefined) return null;
      const sig = opts.signal;
      if (sig === null || typeof sig !== 'object' || typeof sig.aborted !== 'boolean' || typeof sig.addEventListener !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      return sig;
    };
    const makeFsNoMemError = () => {
      const err = new Error('ENOMEM: not enough memory, read');
      err.code = 'ENOMEM';
      err.errno = -12;
      err.syscall = 'read';
      return err;
    };
    const readAllFromFdSync = (fd) => {
      if (typeof fs.readSync !== 'function') {
        throw nodeErr('ERR_HOME_UNSUPPORTED', 'fs.readSync unavailable');
      }
      const allocLimit = (typeof globalThis.__home_fs_alloc_limit === 'number' && globalThis.__home_fs_alloc_limit > 0)
        ? globalThis.__home_fs_alloc_limit
        : 512 * 1024 * 1024;
      if (typeof fs.fstatSync === 'function') {
        try {
          const st = fs.fstatSync(fd);
          if (st && typeof st.isFile === 'function' && st.isFile() && typeof st.size === 'number' && st.size > allocLimit) {
            throw makeFsNoMemError();
          }
        } catch (err) {
          if (err && err.code === 'ENOMEM') throw err;
        }
      }
      const chunks = [];
      const bufSize = 8192;
      let total = 0;
      while (true) {
        const chunk = Buffer.allocUnsafe(bufSize);
        const n = fs.readSync(fd, chunk, 0, bufSize, null);
        if (!n || n <= 0) break;
        total += n;
        if (total > allocLimit) throw makeFsNoMemError();
        chunks.push(n === bufSize ? chunk : chunk.subarray(0, n));
      }
      return chunks.length === 1 ? chunks[0] : Buffer.concat(chunks);
    };
    const writeAllToFdSync = (fd, data) => {
      if (typeof fs.writeSync !== 'function') {
        throw nodeErr('ERR_HOME_UNSUPPORTED', 'fs.writeSync unavailable');
      }
      const buf = Buffer.isBuffer(data)
        ? data
        : (typeof data === 'string'
          ? Buffer.from(data, 'utf8')
          : (ArrayBuffer.isView(data) ? Buffer.from(data.buffer, data.byteOffset, data.byteLength) : Buffer.from(String(data), 'utf8')));
      let offset = 0;
      while (offset < buf.length) {
        const written = fs.writeSync(fd, buf, offset, buf.length - offset, null);
        if (!written || written <= 0) break;
        offset += written;
      }
    };
    const collectIterableWriteData = (data, enc) => {
      if (data === null || data === undefined || typeof data === 'string' || ArrayBuffer.isView(data)) return data;
      if (typeof data[Symbol.iterator] === 'function') {
        const parts = [];
        for (const chunk of data) {
          if (typeof chunk === 'string') parts.push(Buffer.from(chunk, enc && enc !== 'buffer' ? enc : 'utf8'));
          else if (Buffer.isBuffer(chunk)) parts.push(chunk);
          else if (ArrayBuffer.isView(chunk)) parts.push(Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength));
          else throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        return Buffer.concat(parts);
      }
      return data;
    };
    const collectAsyncIterableWriteData = async (data, enc) => {
      if (data === null || data === undefined || typeof data === 'string' || ArrayBuffer.isView(data)) return data;
      if (typeof data[Symbol.asyncIterator] === 'function') {
        const parts = [];
        for await (const chunk of data) {
          if (typeof chunk === 'string') parts.push(Buffer.from(chunk, enc && enc !== 'buffer' ? enc : 'utf8'));
          else if (Buffer.isBuffer(chunk)) parts.push(chunk);
          else if (ArrayBuffer.isView(chunk)) parts.push(Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength));
          else throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        return Buffer.concat(parts);
      }
      return collectIterableWriteData(data, enc);
    };
    const validateFdInt = (fd) => {
      if (!Number.isInteger(fd) || fd < 0 || fd > 2147483647) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
      }
      return fd;
    };
    const extractReadEncoding = (opts) => {
      if (typeof opts === 'string') {
        const enc = validateEnc(opts);
        return { enc, signal: null, flag: undefined, rest: isUtf8Enc(enc) ? opts : undefined };
      }
      if (opts && typeof opts === 'object') {
        if (opts.flush !== undefined && opts.flush !== null && typeof opts.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type boolean.${fsRecv(opts.flush)}`, TypeError);
        }
        const signal = validateAbortSignal(opts);
        const enc = validateEnc(opts.encoding);
        const flag = (opts.flag !== undefined && opts.flag !== null) ? numericFlagToString(opts.flag) : undefined;
        const copy = Object.assign({}, opts);
        delete copy.flush;
        delete copy.signal;
        if (flag !== undefined) copy.flag = flag;
        else delete copy.flag;
        if (enc && !isUtf8Enc(enc)) delete copy.encoding;
        return { enc, signal, flag, rest: copy };
      }
      return { enc: null, signal: null, flag: undefined, rest: opts };
    };
    const cleanWriteArgs = (data, opts, allowIterable = false) => {
      let enc = null;
      let signal = null;
      let cleaned = opts;
      if (typeof opts === 'string') {
        enc = validateEnc(opts);
        cleaned = isUtf8Enc(enc) ? opts : undefined;
      } else if (opts && typeof opts === 'object') {
        if (opts.flush !== undefined && opts.flush !== null && typeof opts.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type boolean.${fsRecv(opts.flush)}`, TypeError);
        }
        signal = validateAbortSignal(opts);
        enc = validateEnc(opts.encoding);
        cleaned = Object.assign({}, opts);
        delete cleaned.flush;
        delete cleaned.signal;
        if (cleaned.flag === null || cleaned.flag === undefined) delete cleaned.flag;
        else cleaned.flag = numericFlagToString(cleaned.flag);
        if (cleaned.mode !== undefined && cleaned.mode !== null) {
          const parsedMode = parseFsMode(cleaned.mode);
          if (typeof parsedMode === 'number' && Number.isInteger(parsedMode) && parsedMode >= 0 && parsedMode <= 0xffffffff) {
            cleaned.mode = parsedMode & 0o777;
          }
        }
        if (enc && !isUtf8Enc(enc)) delete cleaned.encoding;
      }
      if (allowIterable) {
        data = collectIterableWriteData(data, enc);
      }
      if (typeof data !== 'string' && !ArrayBuffer.isView(data)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.${fsRecv(data)}`, TypeError);
      }
      if (typeof data === 'string' && enc && !isUtf8Enc(enc) && enc !== 'buffer') {
        data = Buffer.from(data, enc);
      }
      return { data, opts: cleaned, signal, enc };
    };
    const STAT_NANOS_SYM = Symbol.for('home.fs.statNanos');
    function BigIntStats() {}
    if (fs.Stats && fs.Stats.prototype) {
      Object.setPrototypeOf(BigIntStats.prototype, fs.Stats.prototype);
    }
    const toBigIntStats = (st) => {
      if (!st || typeof st !== 'object') return st;
      if (typeof st.atimeNs === 'bigint') return st;
      const bi = Object.create(BigIntStats.prototype);
      for (const k of Object.keys(st)) {
        const v = st[k];
        if (typeof v === 'number' && Number.isFinite(v)) bi[k] = BigInt(Math.trunc(v));
        else bi[k] = v;
      }
      const modeNum = Number(bi.mode || 0);
      const S_IFMT = 0o170000;
      const _arr26 = [
        ['isFile', () => (modeNum & S_IFMT) === 0o100000],
        ['isDirectory', () => (modeNum & S_IFMT) === 0o040000],
        ['isBlockDevice', () => (modeNum & S_IFMT) === 0o060000],
        ['isCharacterDevice', () => (modeNum & S_IFMT) === 0o020000],
        ['isSymbolicLink', () => (modeNum & S_IFMT) === 0o120000],
        ['isFIFO', () => (modeNum & S_IFMT) === 0o010000],
        ['isSocket', () => (modeNum & S_IFMT) === 0o140000],
      ];
      for (let _i26 = 0; _i26 < _arr26.length; _i26++) {
        const mName = _arr26[_i26][0];
        const mFn = _arr26[_i26][1];
        Object.defineProperty(bi, mName, { value: mFn, writable: true, configurable: true, enumerable: false });
      }
      const exact = st[STAT_NANOS_SYM];
      if (exact) {
        bi.atimeNs = exact.atimeNs;
        bi.mtimeNs = exact.mtimeNs;
        bi.ctimeNs = exact.ctimeNs;
        bi.birthtimeNs = exact.birthtimeNs;
        bi.atimeMs = exact.atimeNs / 1000000n;
        bi.mtimeMs = exact.mtimeNs / 1000000n;
        bi.ctimeMs = exact.ctimeNs / 1000000n;
        bi.birthtimeMs = exact.birthtimeNs / 1000000n;
        const _arr20 = [['atimeInstant', exact.atimeNs], ['mtimeInstant', exact.mtimeNs], ['ctimeInstant', exact.ctimeNs], ['birthtimeInstant', exact.birthtimeNs]];
        for (let _i20 = 0; _i20 < _arr20.length; _i20++) {
          const prop = _arr20[_i20][0];
          const ns = _arr20[_i20][1];
          Object.defineProperty(bi, prop, {
            configurable: true,
            enumerable: false,
            get() {
              if (globalThis.Temporal && globalThis.Temporal.Instant) {
                const val = globalThis.Temporal.Instant.fromEpochNanoseconds(ns);
                Object.defineProperty(this, prop, { value: val, writable: true, enumerable: true, configurable: true });
                return val;
              }
              return undefined;
            },
            set(val) {
              Object.defineProperty(this, prop, { value: val, writable: true, enumerable: true, configurable: true });
            },
          });
        }
      } else {
        if (typeof st.atimeMs === 'number') bi.atimeNs = BigInt(Math.trunc(st.atimeMs * 1e6));
        if (typeof st.mtimeMs === 'number') bi.mtimeNs = BigInt(Math.trunc(st.mtimeMs * 1e6));
        if (typeof st.ctimeMs === 'number') bi.ctimeNs = BigInt(Math.trunc(st.ctimeMs * 1e6));
        if (typeof st.birthtimeMs === 'number') bi.birthtimeNs = BigInt(Math.trunc(st.birthtimeMs * 1e6));
      }
      return bi;
    };
    // Ends an error's stack with the frames where `caller` was made. A missing
    // file is often expected, so nothing is worked out until the stack is read.
    const addCallers = (err, caller) => {
      if (!err || typeof err !== 'object') return err;
      const own = Object.getOwnPropertyDescriptor(err, 'stack');
      const keep = value => Object.defineProperty(err, 'stack', { value, writable: true, enumerable: false, configurable: true });
      if (own && !own.configurable) return err;
      Object.defineProperty(err, 'stack', {
        enumerable: false,
        configurable: true,
        get() {
          const read = own ? (own.get ? own.get.call(err) : own.value) : Reflect.get(Object.getPrototypeOf(err), 'stack', err);
          const current = typeof read === 'string' ? read : `${err.name || 'Error'}: ${err.message || ''}`;
          const frames = String(caller.stack || '').split('\n').slice(1);
          keep(frames.length === 0 || current.includes(frames[0]) ? current : `${current}\n${frames.join('\n')}`);
          return err.stack;
        },
        set: keep,
      });
      return err;
    };
    const preserveProps = (wrapped, orig) => {
      Object.assign(wrapped, orig);
      for (const sym of Object.getOwnPropertySymbols(orig)) wrapped[sym] = orig[sym];
      return wrapped;
    };

    // Expand fs.constants with POSIX open/mode constants if missing
    if (fs.constants && typeof fs.constants === 'object') {
      const defaults = {
        F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1,
        O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2, O_CREAT: 0x0200, O_EXCL: 0x0800,
        O_NOCTTY: 0x20000, O_TRUNC: 0x0400, O_APPEND: 0x0008, O_DIRECTORY: 0x100000,
        O_NOFOLLOW: 0x0100, O_SYNC: 0x0080, O_DIRECT: 0x4000, O_DSYNC: 0x400000, O_SYMLINK: 0x200000, O_NONBLOCK: 0x0004,
        ...(globalThis.process && globalThis.process.platform === 'linux' ? { O_NOATIME: 0x40000 } : {}),
        S_IFMT: 0o170000, S_IFREG: 0o100000, S_IFDIR: 0o040000, S_IFCHR: 0o020000,
        S_IFBLK: 0o060000, S_IFIFO: 0o010000, S_IFLNK: 0o120000, S_IFSOCK: 0o140000,
        S_IRWXU: 0o700, S_IRUSR: 0o400, S_IWUSR: 0o200, S_IXUSR: 0o100,
        S_IRWXG: 0o070, S_IRGRP: 0o040, S_IWGRP: 0o020, S_IXGRP: 0o010,
        S_IRWXO: 0o007, S_IROTH: 0o004, S_IWOTH: 0o002, S_IXOTH: 0o001,
        COPYFILE_EXCL: 1, COPYFILE_FICLONE: 2, COPYFILE_FICLONE_FORCE: 4,
        UV_FS_COPYFILE_EXCL: 1, UV_FS_COPYFILE_FICLONE: 2, UV_FS_COPYFILE_FICLONE_FORCE: 4,
      };
      for (const [k, v] of Object.entries(defaults)) {
        if (fs.constants[k] === undefined) {
          try { fs.constants[k] = v; } catch {}
        }
      }
    }

    const numericFlagToString = (flag) => {
      if (typeof flag !== 'number') return flag;
      const acc = flag & 3;
      const O_CREAT = (fs.constants && fs.constants.O_CREAT) || 0x0200;
      const O_EXCL = (fs.constants && fs.constants.O_EXCL) || 0x0800;
      const O_TRUNC = (fs.constants && fs.constants.O_TRUNC) || 0x0400;
      const O_APPEND = (fs.constants && fs.constants.O_APPEND) || 0x0008;
      if (flag & O_APPEND) {
        if (flag & O_EXCL) return acc === 2 ? 'ax+' : 'ax';
        return acc === 2 ? 'a+' : 'a';
      }
      if ((flag & O_CREAT) && (flag & O_EXCL)) return acc === 2 ? 'wx+' : 'wx';
      if (flag & O_TRUNC) return acc === 2 ? 'w+' : 'w';
      if (acc === 0) return 'r';
      if (acc === 1) return (flag & O_CREAT) ? 'w' : 'r+';
      return (flag & O_CREAT) ? 'w+' : 'r+';
    };

    // Wrap readFileSync / readFile / promises.readFile for URL/Buffer/fd path, AbortSignal, flags, and all Buffer encodings
    const formatReadResult = (raw, enc) => {
      if (enc && enc !== 'buffer') {
        if (typeof raw === 'string') return raw;
        return Buffer.from(raw).toString(enc);
      }
      return Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
    };
    const readWithCustomFlagSync = (pathStr, flag, enc) => {
      const fd = fs.openSync(pathStr, flag);
      try {
        const raw = readAllFromFdSync(fd);
        return formatReadResult(raw, enc);
      } finally {
        fs.closeSync(fd);
      }
    };
    if (typeof fs.readFileSync === 'function') {
      const origReadFileSync = fs.readFileSync;
      fs.readFileSync = preserveProps(function readFileSync(p, opts) {
        const { enc, flag, rest } = extractReadEncoding(opts);
        if (typeof p === 'number') {
          return formatReadResult(readAllFromFdSync(validateFdInt(p)), enc);
        }
        const pathStr = toPath(p);
        if (flag !== undefined && flag !== 'r') {
          return readWithCustomFlagSync(pathStr, flag, enc);
        }
        if (pathStr.startsWith('/proc/') || pathStr.startsWith('/sys/')) {
          const fd = fs.openSync(pathStr, 'r');
          try { return formatReadResult(readAllFromFdSync(fd), enc); }
          finally { try { fs.closeSync(fd); } catch {} }
        }
        let raw;
        try {
          raw = origReadFileSync.call(this, pathStr, rest);
        } catch (err) {
          addCallers(err, new Error());
          throw err;
        }
        if (enc && !isUtf8Enc(enc) && enc !== 'buffer') return Buffer.from(raw).toString(enc);
        return raw;
      }, origReadFileSync);
    }
    if (typeof fs.readFile === 'function') {
      const origReadFile = fs.readFile;
      fs.readFile = preserveProps(function readFile(p, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = undefined; }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const { enc, signal, flag, rest } = extractReadEncoding(opts);
        if (signal && signal.aborted) {
          queueMicrotask(() => cb(makeFsAbortError(signal)));
          return;
        }
        if (typeof p === 'number') {
          const validFd = validateFdInt(p);
          queueMicrotask(() => {
            if (signal && signal.aborted) return cb(makeFsAbortError(signal));
            try { cb(null, formatReadResult(readAllFromFdSync(validFd), enc)); }
            catch (err) { cb(err); }
          });
          return;
        }
        const pathStr = toPath(p);
        if (flag !== undefined && flag !== 'r') {
          queueMicrotask(() => {
            if (signal && signal.aborted) return cb(makeFsAbortError(signal));
            let res;
            try { res = readWithCustomFlagSync(pathStr, flag, enc); }
            catch (err) { cb(err); return; }
            cb(null, res);
          });
          return;
        }
        if (pathStr.startsWith('/proc/') || pathStr.startsWith('/sys/')) {
          queueMicrotask(() => {
            if (signal && signal.aborted) return cb(makeFsAbortError(signal));
            let res;
            try {
              const fd = fs.openSync(pathStr, 'r');
              try { res = formatReadResult(readAllFromFdSync(fd), enc); }
              finally { try { fs.closeSync(fd); } catch {} }
            } catch (err) { cb(err); return; }
            cb(null, res);
          });
          return;
        }
        const caller = new Error();
        return origReadFile.call(this, pathStr, rest, (err, data) => {
          if (signal && signal.aborted) return cb(makeFsAbortError(signal));
          if (err) return cb(addCallers(err, caller));
          if (enc && !isUtf8Enc(enc) && enc !== 'buffer') return cb(null, Buffer.from(data).toString(enc));
          cb(null, data);
        });
      }, origReadFile);
    }
    if (fs.promises && typeof fs.promises.readFile === 'function') {
      const origPReadFile = fs.promises.readFile;
      fs.promises.readFile = async function readFile(p, opts) {
        const { enc, signal, flag, rest } = extractReadEncoding(opts);
        if (signal && signal.aborted) throw makeFsAbortError(signal);
        if (typeof p === 'number') {
          return formatReadResult(readAllFromFdSync(validateFdInt(p)), enc);
        }
        if (p && typeof p === 'object' && typeof p.fd === 'number' && typeof p.readFile === 'function') {
          return p.readFile(opts);
        }
        const pathStr = toPath(p);
        if (flag !== undefined && flag !== 'r') {
          return readWithCustomFlagSync(pathStr, flag, enc);
        }
        let data;
        if (pathStr.startsWith('/proc/') || pathStr.startsWith('/sys/')) {
          const fd = fs.openSync(pathStr, 'r');
          try { data = formatReadResult(readAllFromFdSync(fd), enc); }
          finally { try { fs.closeSync(fd); } catch {} }
          await Promise.resolve();
          if (signal && signal.aborted) throw makeFsAbortError(signal);
          return data;
        }
        try {
          data = await origPReadFile.call(this, pathStr, rest);
        } catch (err) {
          if (err && typeof err === 'object' && err.code === 'ENOENT' && (err.syscall === 'stat' || (typeof err.message === 'string' && err.message.includes(', stat ')))) {
            err.syscall = 'open';
            if (typeof err.message === 'string') err.message = err.message.replace(', stat ', ', open ');
          }
          throw err;
        }
        if (signal && signal.aborted) throw makeFsAbortError(signal);
        if (enc && !isUtf8Enc(enc) && enc !== 'buffer') return Buffer.from(data).toString(enc);
        return data;
      };
    }

    // Wrap writeFileSync / writeFile / appendFileSync / appendFile / promises.* for URL/Buffer/fd, AbortSignal, iterables, and all encodings
    const _arr1 = ['writeFileSync', 'appendFileSync'];
    for (let _i1 = 0; _i1 < _arr1.length; _i1++) {
      const name = _arr1[_i1];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, data, opts) {
          const w = cleanWriteArgs(data, opts);
          try {
            if (typeof p === 'number') {
              writeAllToFdSync(validateFdInt(p), w.data);
              return;
            }
            return orig.call(this, toPath(p), w.data, w.opts);
          } catch (err) {
            if (err && typeof err === 'object' && /FileTooBig|EFBIG|file too large/i.test(String(err.message || ''))) {
              const e = new Error('EFBIG: file too large, write');
              e.code = 'EFBIG';
              e.errno = -27;
              e.syscall = 'write';
              throw e;
            }
            throw err;
          }
        }, orig);
      }
    }
    const _arr2 = ['writeFile', 'appendFile'];
    for (let _i2 = 0; _i2 < _arr2.length; _i2++) {
      const name = _arr2[_i2];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, data, opts, cb) {
          if (typeof opts === 'function') { cb = opts; opts = undefined; }
          if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
          const w = cleanWriteArgs(data, opts);
          if (w.signal && w.signal.aborted) {
            queueMicrotask(() => cb(makeFsAbortError(w.signal)));
            return;
          }
          if (typeof p === 'number') {
            const validFd = validateFdInt(p);
            queueMicrotask(() => {
              if (w.signal && w.signal.aborted) return cb(makeFsAbortError(w.signal));
              try { writeAllToFdSync(validFd, w.data); cb(null); }
              catch (err) { cb(err); }
            });
            return;
          }
          return orig.call(this, toPath(p), w.data, w.opts, (err) => {
            if (w.signal && w.signal.aborted) return cb(makeFsAbortError(w.signal));
            cb(err);
          });
        }, orig);
      }
    }
    if (fs.promises) {
      const _arr3 = ['writeFile', 'appendFile'];
      for (let _i3 = 0; _i3 < _arr3.length; _i3++) {
        const name = _arr3[_i3];
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, data, opts) {
            const signal = validateAbortSignal(opts);
            if (signal && signal.aborted) throw makeFsAbortError(signal);
            const enc = typeof opts === 'string' ? validateEnc(opts) : (opts && typeof opts === 'object' ? validateEnc(opts.encoding) : null);
            if (typeof p !== 'number' && !(p && typeof p === 'object' && typeof p.fd === 'number' && typeof p.writeFile === 'function')) {
              const checkPath = toPath(p);
              try {
                const st = fs.statSync(checkPath);
                if (st && typeof st.isDirectory === 'function' && st.isDirectory()) {
                  const e = new Error(`EISDIR: illegal operation on a directory, open '${checkPath}'`);
                  e.code = 'EISDIR';
                  e.syscall = 'open';
                  e.path = checkPath;
                  e.errno = -21;
                  throw e;
                }
              } catch (stErr) {
                if (stErr && stErr.code === 'EISDIR') throw stErr;
              }
            }
            const resolvedData = await collectAsyncIterableWriteData(data, enc);
            if (signal && signal.aborted) throw makeFsAbortError(signal);
            const w = cleanWriteArgs(resolvedData, opts, true);
            if (signal) {
              await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
              if (signal.aborted) throw makeFsAbortError(signal);
            }
            if (typeof p === 'number') {
              writeAllToFdSync(p, w.data);
              return;
            }
            if (p && typeof p === 'object' && typeof p.fd === 'number' && typeof p.writeFile === 'function') {
              return p.writeFile(w.data, opts);
            }
            return orig.call(this, toPath(p), w.data, w.opts);
          };
        }
      }
    }

    // Wrap statSync / lstatSync / stat / lstat / promises.stat / promises.lstat for URL/Buffer path + `{ bigint: true }`
    const directStats = [['statSync', fs.statSync], ['lstatSync', fs.lstatSync]];
    const _arr4 = ['statSync', 'lstatSync'];
    for (let _i4 = 0; _i4 < _arr4.length; _i4++) {
      const name = _arr4[_i4];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, opts) {
          const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
          const clean = wantBig ? Object.assign({}, opts, { bigint: false }) : opts;
          const res = orig.call(this, toPath(p), clean);
          return wantBig ? toBigIntStats(res) : res;
        }, orig);
      }
    }
    const STAT_PREDICATES = ['isFile', 'isDirectory', 'isSymbolicLink', 'isFIFO', 'isSocket', 'isBlockDevice', 'isCharacterDevice'];
    const normalizeStatsEnum = (st) => {
      if (!st || typeof st !== 'object') return st;
      for (let i = 0; i < STAT_PREDICATES.length; i++) {
        const k = STAT_PREDICATES[i];
        if (Object.prototype.hasOwnProperty.call(st, k)) {
          Object.defineProperty(st, k, { value: st[k], writable: true, enumerable: false, configurable: true });
        }
      }
      return st;
    };
    const _arr5 = ['statSync', 'lstatSync', 'fstatSync'];
    for (let _i5 = 0; _i5 < _arr5.length; _i5++) {
      const name = _arr5[_i5];
      if (typeof fs[name] === 'function') {
        const origS = fs[name];
        fs[name] = preserveProps(function(p, opts) {
          return normalizeStatsEnum(origS.call(this, p, opts));
        }, origS);
      }
    }
    const validateFsFd = (fd) => {
      if (typeof fd !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fsRecv(fd)}`, TypeError);
      }
      if (!Number.isInteger(fd)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
      }
      if (fd < 0 || fd > 2147483647) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
      }
    };
    if (typeof fs.fstat === 'function') {
      const origFstat = fs.fstat;
      fs.fstat = preserveProps(function fstat(fd, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = undefined; }
        validateFsFd(fd);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fsRecv(cb)}`, TypeError);
        }
        const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
        const clean = wantBig ? Object.assign({}, opts, { bigint: false }) : opts;
        return origFstat.call(this, fd, clean, (err, st) => {
          if (err) { cb(err); return; }
          cb(null, normalizeStatsEnum(wantBig ? toBigIntStats(st) : st));
        });
      }, origFstat);
    }
    const _arr6 = ['stat', 'lstat'];
    for (let _i6 = 0; _i6 < _arr6.length; _i6++) {
      const name = _arr6[_i6];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, opts, cb) {
          if (typeof opts === 'function') { cb = opts; opts = undefined; }
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const signal = opts && typeof opts === 'object' ? opts.signal : undefined;
          if (signal !== undefined) {
            if (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
            }
            if (signal.aborted) {
              queueMicrotask(() => cb(makeFsAbortError(signal)));
              return;
            }
          }
          const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
          let clean = opts;
          if (opts && typeof opts === 'object' && (wantBig || 'signal' in opts)) {
            clean = Object.assign({}, opts);
            if (wantBig) clean.bigint = false;
            delete clean.signal;
          }
          return orig.call(this, toPath(p), clean, (err, st) => {
            if (signal && signal.aborted) return cb(makeFsAbortError(signal));
            if (err) return cb(err);
            cb(null, normalizeStatsEnum(wantBig ? toBigIntStats(st) : st));
          });
        }, orig);
      }
    }
    if (fs.promises) {
      const _arr7 = ['stat', 'lstat'];
      for (let _i7 = 0; _i7 < _arr7.length; _i7++) {
        const name = _arr7[_i7];
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, opts) {
            const signal = opts && typeof opts === 'object' ? opts.signal : undefined;
            if (signal !== undefined) {
              if (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean') {
                throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
              }
              if (signal.aborted) throw makeFsAbortError(signal);
            }
            const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
            const clean = opts && typeof opts === 'object' ? Object.assign({}, opts, { bigint: false }) : undefined;
            if (clean) {
              delete clean.throwIfNoEntry;
              delete clean.signal;
            }
            const res = await orig.call(this, toPath(p), name === 'stat' ? undefined : clean);
            if (signal && signal.aborted) throw makeFsAbortError(signal);
            return normalizeStatsEnum(wantBig ? toBigIntStats(res) : res);
          };
        }
      }
    }

    // Wrap openSync for URL/Buffer path + numeric flags
    if (typeof fs.openSync === 'function') {
      const origOpenSync = fs.openSync;
      fs.openSync = preserveProps(function openSync(p, flags, mode) {
        const effFlags = (typeof flags === 'number' && Number.isFinite(flags) && flags >= 0)
          ? Math.trunc(flags)
          : numericFlagToString(flags);
        return origOpenSync.call(this, toPath(p), effFlags, mode);
      }, origOpenSync);
    }

    // Wrap readdirSync / readdir / promises.readdir using native POSIX raw-byte
    // walker (__home_tool_fs_readdir_raw) for recursive, encoding: 'buffer',
    // non-utf8 encodings, and withFileTypes with zero leaked descriptors.
    const nativeReaddirRaw = globalThis.__home_tool_fs_readdir_raw;
    const KIND_MAP = {
      f: 'file', d: 'directory', l: 'sym_link', b: 'block_device',
      c: 'character_device', p: 'named_pipe', s: 'unix_domain_socket', u: 'unknown',
    };
    class NativeDirent {
      constructor(name, kind, parentPath) {
        this.name = name;
        this.parentPath = parentPath;
        this.path = parentPath;
        this._kind = kind;
      }
      isFile() { return this._kind === 'file'; }
      isDirectory() { return this._kind === 'directory'; }
      isSymbolicLink() { return this._kind === 'sym_link'; }
      isBlockDevice() { return this._kind === 'block_device'; }
      isCharacterDevice() { return this._kind === 'character_device'; }
      isFIFO() { return this._kind === 'named_pipe'; }
      isSocket() { return this._kind === 'unix_domain_socket'; }
    }
    fs._NativeDirentProto = NativeDirent.prototype;
    const formatBytesForEnc = (buf, enc) => {
      if (enc === 'buffer') return buf;
      if (!enc || isUtf8Enc(enc)) return buf.toString('utf8');
      return buf.toString(enc);
    };
    const runNativeReaddirRaw = (origPath, opts) => {
      const pathStr = toPath(origPath);
      if (typeof pathStr !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
      }
      let enc = null;
      let withFileTypes = false;
      let recursive = false;
      if (typeof opts === 'string') {
        enc = validateEnc(opts);
      } else if (opts && typeof opts === 'object') {
        enc = validateEnc(opts.encoding);
        if (opts.withFileTypes !== undefined && typeof opts.withFileTypes !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.withFileTypes" property must be of type boolean.', TypeError);
        }
        if (opts.recursive !== undefined && typeof opts.recursive !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.recursive" property must be of type boolean.', TypeError);
        }
        withFileTypes = opts.withFileTypes === true;
        recursive = opts.recursive === true;
      }
      const res = nativeReaddirRaw(pathStr, withFileTypes, recursive);
      if (!res || res.error) {
        const code = (res && res.error) || 'EIO';
        const syscall = (res && res.syscall) || 'scandir';
        const errDescMap = {
          ENOTDIR: 'not a directory',
          ENOENT: 'no such file or directory',
          EACCES: 'permission denied',
          EPERM: 'operation not permitted',
          EISDIR: 'illegal operation on a directory',
        };
        const desc = errDescMap[code];
        const err = new Error(desc ? `${code}: ${desc}, ${syscall} '${pathStr}'` : `${code}: ${syscall} '${pathStr}'`);
        err.code = code;
        err.syscall = syscall;
        err.path = pathStr;
        throw err;
      }
      const packed = res.packed || '';
      if (!packed) return [];
      const basePathBuf = Buffer.isBuffer(origPath) ? Buffer.from(origPath) : Buffer.from(pathStr, 'utf8');
      const sepBuf = Buffer.from('/');
      const hasTrailingSep = basePathBuf.length > 0 && basePathBuf[basePathBuf.length - 1] === 0x2f;
      const out = [];
      let pos = 0;
      const len = packed.length;
      while (pos < len) {
        const nl = packed.indexOf('\n', pos);
        const lineEnd = nl === -1 ? len : nl;
        if (lineEnd > pos) {
          const kindCh = packed[pos];
          const tab = packed.indexOf('\t', pos + 1);
          if (tab !== -1 && tab < lineEnd) {
            const relHex = packed.slice(pos + 1, tab);
            const nameHex = packed.slice(tab + 1, lineEnd);
            const nameBuf = Buffer.from(nameHex, 'hex');
            if (withFileTypes) {
              let parentBuf;
              if (relHex.length === 0) {
                parentBuf = basePathBuf;
              } else {
                const relBuf = Buffer.from(relHex, 'hex');
                parentBuf = hasTrailingSep
                  ? Buffer.concat([basePathBuf, relBuf])
                  : Buffer.concat([basePathBuf, sepBuf, relBuf]);
              }
              const formattedName = formatBytesForEnc(nameBuf, enc);
              const formattedParent = enc === 'buffer'
                ? parentBuf
                : (relHex.length === 0 ? pathStr : parentBuf.toString('utf8'));
              out.push(new NativeDirent(formattedName, KIND_MAP[kindCh] || 'unknown', formattedParent));
            } else {
              let entryBuf;
              if (relHex.length === 0) {
                entryBuf = nameBuf;
              } else {
                const relBuf = Buffer.from(relHex, 'hex');
                entryBuf = Buffer.concat([relBuf, sepBuf, nameBuf]);
              }
              out.push(formatBytesForEnc(entryBuf, enc));
            }
          }
        }
        if (nl === -1) break;
        pos = nl + 1;
      }
      return out;
    };
    const shouldUseRawReaddir = (opts) => {
      if (typeof nativeReaddirRaw !== 'function') return false;
      if (typeof opts === 'string') return !isUtf8Enc(opts);
      if (opts && typeof opts === 'object') {
        return opts.recursive === true || opts.withFileTypes === true || (opts.encoding != null && !isUtf8Enc(opts.encoding));
      }
      return false;
    };
    const validateReaddirOpts = (opts) => {
      if (typeof opts === 'string') validateEnc(opts);
      else if (opts && typeof opts === 'object') validateEnc(opts.encoding);
    };
    if (typeof fs.readdirSync === 'function') {
      const origReaddirSync = fs.readdirSync;
      fs.readdirSync = preserveProps(function readdirSync(p, opts) {
        const pathStr = toPath(p);
        validateReaddirOpts(opts);
        if (shouldUseRawReaddir(opts)) return runNativeReaddirRaw(p, opts);
        return origReaddirSync.call(this, pathStr, opts);
      }, origReaddirSync);
    }
    if (typeof fs.readdir === 'function') {
      const origReaddir = fs.readdir;
      fs.readdir = preserveProps(function readdir(p, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = undefined; }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const pathStr = toPath(p);
        const optsSnap = (opts && typeof opts === 'object') ? Object.assign({}, opts) : opts;
        validateReaddirOpts(optsSnap);
        if (shouldUseRawReaddir(optsSnap)) {
          queueMicrotask(() => {
            let entries;
            try { entries = runNativeReaddirRaw(p, optsSnap); }
            catch (err) { cb(err); return; }
            cb(null, entries);
          });
          return;
        }
        return origReaddir.call(this, pathStr, optsSnap, cb);
      }, origReaddir);
    }
    if (fs.promises && typeof fs.promises.readdir === 'function') {
      const origPReaddir = fs.promises.readdir;
      fs.promises.readdir = function readdir(p, opts) {
        const optsSnap = (opts && typeof opts === 'object') ? Object.assign({}, opts) : opts;
        return (async () => {
          const pathStr = toPath(p);
          validateReaddirOpts(optsSnap);
          if (shouldUseRawReaddir(optsSnap)) return runNativeReaddirRaw(p, optsSnap);
          return origPReaddir.call(this, pathStr, optsSnap);
        })();
      };
    }

    // Wrap chmodSync / promises.chmod to mask POSIX mode bits when > 0o7777
    if (typeof fs.chmodSync === 'function') {
      const origChmodSync = fs.chmodSync;
      fs.chmodSync = preserveProps(function chmodSync(p, mode) {
        const m = typeof mode === 'number' && Number.isInteger(mode) && mode >= 0 && mode <= 0xffffffff ? (mode & 0o7777) : mode;
        return origChmodSync.call(this, toPath(p), m);
      }, origChmodSync);
    }
    if (fs.promises && typeof fs.promises.chmod === 'function') {
      const origPChmod = fs.promises.chmod;
      fs.promises.chmod = async function chmod(p, mode) {
        const m = typeof mode === 'number' && Number.isInteger(mode) && mode >= 0 && mode <= 0xffffffff ? (mode & 0o7777) : mode;
        return origPChmod.call(this, toPath(p), m);
      };
    }

    // Wrap remaining single-path and two-path fs methods (sync, callback, promises) for URL/Buffer paths + encodings + copyFile flags
    const encodePathResult = (res, opts) => {
      const enc = typeof opts === 'string' ? validateEnc(opts) : (opts && typeof opts === 'object' ? validateEnc(opts.encoding) : null);
      if (!enc || isUtf8Enc(enc)) return res;
      const buf = Buffer.isBuffer(res) ? res : Buffer.from(String(res), 'utf8');
      return enc === 'buffer' ? buf : buf.toString(enc);
    };
    const stripNonUtf8Opt = (opts) => {
      if (typeof opts === 'string') {
        const enc = validateEnc(opts);
        return isUtf8Enc(enc) ? opts : 'utf8';
      }
      if (opts && typeof opts === 'object') {
        const enc = validateEnc(opts.encoding);
        if (enc && !isUtf8Enc(enc)) return Object.assign({}, opts, { encoding: 'utf8' });
      }
      return opts;
    };
    const _arr8 = ['realpathSync', 'mkdtempSync', 'readlinkSync'];
    for (let _i8 = 0; _i8 < _arr8.length; _i8++) {
      const name = _arr8[_i8];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, opts) {
          const raw = orig.call(this, toPath(p), stripNonUtf8Opt(opts));
          return encodePathResult(raw, opts);
        }, orig);
        if (name === 'realpathSync') {
          fs.realpathSync.native = preserveProps(function realpathSyncNative(p, opts) {
            const raw = (orig.native || orig).call(this, toPath(p), stripNonUtf8Opt(opts));
            return encodePathResult(raw, opts);
          }, orig.native || orig);
        }
      }
    }
    const _arr9 = ['realpath', 'mkdtemp', 'readlink'];
    for (let _i9 = 0; _i9 < _arr9.length; _i9++) {
      const name = _arr9[_i9];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const cleanOpts = stripNonUtf8Opt(opts);
          const wrapCb = (err, res) => {
            if (err) return cb(err);
            try { cb(null, encodePathResult(res, opts)); } catch (e) { cb(e); }
          };
          return cleanOpts === undefined ? orig.call(this, toPath(p), wrapCb) : orig.call(this, toPath(p), cleanOpts, wrapCb);
        }, orig);
      }
    }
    if (fs.promises) {
      const _arr10 = ['realpath', 'mkdtemp', 'readlink'];
      for (let _i10 = 0; _i10 < _arr10.length; _i10++) {
        const name = _arr10[_i10];
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, opts) {
            const raw = await orig.call(this, toPath(p), stripNonUtf8Opt(opts));
            return encodePathResult(raw, opts);
          };
        }
      }
    }
    const validateCopyMode = (src, dest, mode) => {
      if (mode === undefined) return 0;
      if (typeof mode !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number.', TypeError);
      if (!Number.isInteger(mode) || mode < 0 || mode > 7) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 && <= 7. Received ${mode}`, RangeError);
      }
      if (mode & 4) {
        const err = new Error(`ENOTSUP: operation not supported on socket, copyfile '${src}' -> '${dest}'`);
        err.code = 'ENOTSUP';
        err.syscall = 'copyfile';
        err.path = src;
        err.dest = dest;
        throw err;
      }
      return mode & 1; // COPYFILE_FICLONE (2) falls back to regular copy per Node.js spec
    };
    const validateCopyPaths = (src, dest) => {
      const s = toPath(src, false, 'src');
      const d = toPath(dest, false, 'dest');
      return [s, d];
    };
    const formatCopyFileErr = (err, s, d) => {
      if (!err || typeof err !== 'object') return err;
      const code = err.code;
      if (code === 'EEXIST' || code === 'ENOENT') {
        const desc = code === 'EEXIST' ? 'file already exists' : 'no such file or directory';
        err.syscall = 'copyfile';
        err.path = s;
        err.dest = d;
        err.message = `${code}: ${desc}, copyfile '${s}' -> '${d}'`;
        if (globalThis.process && typeof globalThis.process.binding === 'function') {
          try {
            const uv = globalThis.process.binding('uv');
            if (uv && typeof uv[`UV_${code}`] === 'number') err.errno = uv[`UV_${code}`];
          } catch {}
        }
      }
      return err;
    };
    const preserveCopyMode = (s, d) => {
      try {
        if (typeof fs.statSync === 'function' && typeof fs.chmodSync === 'function') {
          const st = fs.statSync(s);
          if (st && typeof st.mode === 'number') fs.chmodSync(d, st.mode & 0o777);
        }
      } catch {}
    };
    if (typeof fs.copyFileSync === 'function') {
      const origCopySync = fs.copyFileSync;
      fs.copyFileSync = preserveProps(function copyFileSync(src, dest, mode) {
        const [s, d] = validateCopyPaths(src, dest);
        const effMode = validateCopyMode(s, d, mode);
        try {
          const r = origCopySync.call(this, s, d, effMode);
          preserveCopyMode(s, d);
          return r;
        } catch (err) {
          throw formatCopyFileErr(err, s, d);
        }
      }, origCopySync);
    }
    if (typeof fs.copyFile === 'function') {
      const origCopy = fs.copyFile;
      fs.copyFile = preserveProps(function copyFile(src, dest, modeOrCb, maybeCb) {
        const cb = typeof modeOrCb === 'function' ? modeOrCb : maybeCb;
        const mode = typeof modeOrCb === 'function' ? undefined : modeOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const [s, d] = validateCopyPaths(src, dest);
        let effMode;
        try { effMode = validateCopyMode(s, d, mode); }
        catch (err) {
          if (err && err.code === 'ENOTSUP') { queueMicrotask(() => cb(err)); return; }
          throw err;
        }
        return origCopy.call(this, s, d, effMode, (err) => {
          if (err) { cb(formatCopyFileErr(err, s, d)); return; }
          preserveCopyMode(s, d);
          cb(null);
        });
      }, origCopy);
    }
    if (fs.promises && typeof fs.promises.copyFile === 'function') {
      const origPCopy = fs.promises.copyFile;
      fs.promises.copyFile = async function copyFile(src, dest, mode) {
        const [s, d] = validateCopyPaths(src, dest);
        const effMode = validateCopyMode(s, d, mode);
        try {
          const r = await origPCopy.call(this, s, d, effMode);
          preserveCopyMode(s, d);
          return r;
        } catch (err) {
          throw formatCopyFileErr(err, s, d);
        }
      };
    }
    if (typeof fs.mkdtempSync === 'function') {
      const origMkdtempDisp = fs.mkdtempDisposableSync;
      fs.mkdtempDisposableSync = preserveProps(function mkdtempDisposableSync(prefix, options) {
        const dir = fs.mkdtempSync(prefix, options);
        const pathApi = builtins.path;
        const absDir = pathApi ? pathApi.resolve(Buffer.isBuffer(dir) ? dir.toString('utf8') : String(dir)) : String(dir);
        let removed = false;
        const remove = function remove() {
          if (removed) return;
          try {
            fs.rmSync(absDir, { recursive: true, force: false });
            removed = true;
          } catch (err) {
            if (err && err.code === 'ENOENT') { removed = true; return; }
            throw err;
          }
        };
        const disposable = { path: dir, remove };
        if (typeof Symbol.dispose === 'symbol') disposable[Symbol.dispose] = remove;
        return disposable;
      }, origMkdtempDisp || {});
      if (fs.promises && typeof fs.promises.mkdtempDisposable !== 'function') {
        const mkdtempDisposable = async function mkdtempDisposable(prefix, options) {
          const dir = await fs.promises.mkdtemp(prefix, options);
          const pathApi = builtins.path;
          const absDir = pathApi ? pathApi.resolve(Buffer.isBuffer(dir) ? dir.toString('utf8') : String(dir)) : String(dir);
          let removed = false;
          const remove = async function remove() {
            if (removed) return;
            try {
              await fs.promises.rm(absDir, { recursive: true, force: false });
              removed = true;
            } catch (err) {
              if (err && err.code === 'ENOENT') { removed = true; return; }
              throw err;
            }
          };
          const disposable = { path: dir, remove };
          if (typeof Symbol.asyncDispose === 'symbol') disposable[Symbol.asyncDispose] = remove;
          return disposable;
        };
        fs.promises.mkdtempDisposable = mkdtempDisposable;
        if (builtins['node:fs'] && builtins['node:fs'].promises) builtins['node:fs'].promises.mkdtempDisposable = mkdtempDisposable;
        if (builtins['node:fs/promises']) builtins['node:fs/promises'].mkdtempDisposable = mkdtempDisposable;
        if (builtins['fs/promises']) builtins['fs/promises'].mkdtempDisposable = mkdtempDisposable;
      }
    }
    if (typeof fs.watchFile === 'function') {
      const origWatchFile = fs.watchFile;
      const origUnwatchFile = fs.unwatchFile;
      if (typeof fs.StatWatcher !== 'function') {
        class StatWatcher extends EventEmitter {}
        Object.defineProperty(fs, 'StatWatcher', { value: StatWatcher, writable: true, configurable: true, enumerable: false });
        if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
          Object.defineProperty(builtins['node:fs'], 'StatWatcher', { value: StatWatcher, writable: true, configurable: true, enumerable: false });
        }
      }
      fs.watchFile = preserveProps(function watchFile(filename, options, listener) {
        if (typeof options === 'function') { listener = options; options = undefined; }
        const p = toPath(filename);
        if (options !== undefined && (options === null || typeof options !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options && options.bigint !== undefined && typeof options.bigint !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.bigint" property must be of type boolean.', TypeError);
        }
        if (options && options.persistent !== undefined && typeof options.persistent !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.persistent" property must be of type boolean.', TypeError);
        }
        if (options && options.interval !== undefined && typeof options.interval !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.interval" property must be of type number.', TypeError);
        }
        if (typeof listener !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "listener" argument must be of type function.', TypeError);
        }
        const watcher = origWatchFile.call(this, p, options || {}, listener);
        if (watcher && !(watcher instanceof fs.StatWatcher)) {
          try { Object.setPrototypeOf(watcher, fs.StatWatcher.prototype); } catch {}
        }
        return watcher;
      }, origWatchFile);
      if (typeof origUnwatchFile === 'function') {
        fs.unwatchFile = preserveProps(function unwatchFile(filename, listener) {
          const p = toPath(filename);
          if (listener !== undefined && typeof listener !== 'function') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "listener" argument must be of type function.', TypeError);
          }
          return origUnwatchFile.call(this, p, listener);
        }, origUnwatchFile);
      }
    }
    if (typeof fs.existsSync === 'function') {
      const origExistsSync = fs.existsSync;
      fs.existsSync = preserveProps(function existsSync(p) {
        try {
          if (p === undefined || p === null) return false;
          const resolved = toPath(p);
          return Boolean(origExistsSync.call(this, resolved));
        } catch {
          return false;
        }
      }, origExistsSync);
    }
    fs.exists = function exists(p, cb) {
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "cb" argument must be of type function.${fsRecv(cb)}`, TypeError);
      }
      queueMicrotask(() => {
        try { cb(Boolean(fs.existsSync(p))); }
        catch { cb(false); }
      });
    };
    const _arr11 = ['mkdirSync', 'rmSync', 'rmdirSync', 'unlinkSync', 'accessSync', 'truncateSync', 'chmodSync', 'statSync', 'lstatSync', 'utimesSync', 'unlink', 'mkdir', 'rm', 'rmdir', 'access', 'chmod', 'truncate', 'stat', 'lstat', 'utimes', 'watch', 'watchFile', 'unwatchFile'];
    for (let _i11 = 0; _i11 < _arr11.length; _i11++) {
      const name = _arr11[_i11];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(p, ...rest) {
          const resolved = toPath(p);
          if (name === 'watch' && rest.length > 0 && typeof rest[0] !== 'function') {
            if (typeof rest[0] === 'string') validateEnc(rest[0]);
            else if (rest[0] && typeof rest[0] === 'object') validateEnc(rest[0].encoding);
          } else if ((name === 'mkdirSync' || name === 'mkdir') && rest.length > 0) {
            if (typeof rest[0] === 'string' || typeof rest[0] === 'number') {
              rest[0] = { mode: parseFsMode(rest[0]) & 0o777 };
            } else if (rest[0] && typeof rest[0] === 'object') {
              if (rest[0].recursive !== undefined && typeof rest[0].recursive !== 'boolean') {
                const msg = typeof globalThis.Bun !== 'undefined'
                  ? `The "recursive" property must be of type boolean, got ${typeof rest[0].recursive}`
                  : `The "options.recursive" property must be of type boolean.${fsRecv(rest[0].recursive)}`;
                throw nodeErr('ERR_INVALID_ARG_TYPE', msg, TypeError);
              }
              if (rest[0].mode !== undefined) {
                rest[0] = Object.assign({}, rest[0], { mode: parseFsMode(rest[0].mode) & 0o777 });
              }
            }
          } else if ((name === 'chmodSync' || name === 'chmod') && typeof rest[0] === 'string') {
            rest[0] = parseFsMode(rest[0]);
          }
          return orig.call(this, resolved, ...rest);
        }, orig);
      }
    }
    // A plain path that asks for no BigInts needs nothing the wrappers above do.
    for (const [name, direct] of directStats) {
      if (typeof direct !== 'function') continue;
      const careful = fs[name];
      fs[name] = preserveProps(function(p, opts = undefined) {
        const isPlain = typeof p === 'string' && (opts === undefined || (opts !== null && typeof opts === 'object' && !opts.bigint)) && !p.includes('\0');
        return (isPlain ? direct : careful).call(this, p, opts);
      }, careful);
    }
    const validateSymlinkType = (type) => {
      if (type === undefined || type === null) return undefined;
      if (type === 'file' || type === 'dir' || type === 'junction') return type;
      throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'type' must be one of 'dir', 'file', 'junction'.${fsRecv(type)}`, TypeError);
    };
    const validateTruncateLen = (len) => {
      if (len === undefined) return 0;
      if (typeof len !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "len" argument must be of type number.${fsRecv(len)}`, TypeError);
      }
      if (!Number.isInteger(len)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "len" is out of range. It must be an integer. Received ${len}`, RangeError);
      }
      return len < 0 ? 0 : len;
    };
    if (typeof fs.fstatSync === 'function') {
      const origFstatSync = fs.fstatSync;
      fs.fstatSync = preserveProps(function fstatSync(fd, opts) {
        validateFsFd(fd);
        if (opts !== undefined && opts !== null && typeof opts !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${fsRecv(opts)}`, TypeError);
        }
        const wantBig = Boolean(opts && typeof opts === 'object' && opts.bigint);
        const res = origFstatSync.call(this, fd, undefined);
        return wantBig ? toBigIntStats(res) : res;
      }, origFstatSync);
    }
    if (typeof fs.ftruncateSync === 'function') {
      const origFtruncSync = fs.ftruncateSync;
      fs.ftruncateSync = preserveProps(function ftruncateSync(fd, len) {
        if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fsRecv(fd)}`, TypeError);
        if (!Number.isInteger(fd)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
        if (fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
        return origFtruncSync.call(this, fd, validateTruncateLen(len));
      }, origFtruncSync);
    }
    if (typeof fs.truncateSync === 'function') {
      const origTruncSync0 = fs.truncateSync;
      fs.truncateSync = preserveProps(function truncateSync(p, len) {
        if (typeof p === 'number') return fs.ftruncateSync(p, len);
        const resolved = toPath(p);
        try {
          return origTruncSync0.call(this, resolved, validateTruncateLen(len));
        } catch (err) {
          if (err && typeof err === 'object' && err.syscall === 'open') {
            err.syscall = 'truncate';
            if (typeof err.message === 'string') err.message = err.message.replace(', open ', ', truncate ');
            if (!err.path) err.path = resolved;
          }
          throw err;
        }
      }, origTruncSync0);
    }
    if (typeof fs.truncate === 'function') {
      const origTrunc0 = fs.truncate;
      fs.truncate = preserveProps(function truncate(p, lenOrCb, maybeCb) {
        const cb = typeof lenOrCb === 'function' ? lenOrCb : maybeCb;
        const len = typeof lenOrCb === 'function' ? undefined : lenOrCb;
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fsRecv(cb)}`, TypeError);
        }
        const resolved = typeof p === 'number' ? p : toPath(p);
        const validLen = validateTruncateLen(len);
        queueMicrotask(() => {
          try { fs.truncateSync(resolved, validLen); cb(null); }
          catch (e) { cb(e); }
        });
      }, origTrunc0);
    }
    if (typeof fs.futimesSync === 'function') {
      const origFutimesSync = fs.futimesSync;
      fs.futimesSync = preserveProps(function futimesSync(fd, atime, mtime) {
        validateFsFd(fd);
        return origFutimesSync.call(this, fd, atime, mtime);
      }, origFutimesSync);
    }
    if (typeof fs.futimes === 'function') {
      const origFutimes = fs.futimes;
      fs.futimes = preserveProps(function futimes(fd, atime, mtime, cb) {
        validateFsFd(fd);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fsRecv(cb)}`, TypeError);
        }
        return origFutimes.call(this, fd, atime, mtime, cb);
      }, origFutimes);
    }
    if (typeof fs.lutimesSync === 'function') {
      const origLutimesSync = fs.lutimesSync;
      fs.lutimesSync = preserveProps(function lutimesSync(p, atime, mtime) {
        return origLutimesSync.call(this, toPath(p), atime, mtime);
      }, origLutimesSync);
    }
    if (typeof fs.lutimes === 'function') {
      const origLutimes = fs.lutimes;
      fs.lutimes = preserveProps(function lutimes(p, atime, mtime, cb) {
        const resolved = toPath(p);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fsRecv(cb)}`, TypeError);
        }
        return origLutimes.call(this, resolved, atime, mtime, cb);
      }, origLutimes);
    }
    const _arr12 = ['renameSync', 'symlinkSync', 'linkSync', 'cpSync', 'rename', 'symlink', 'link'];
    for (let _i12 = 0; _i12 < _arr12.length; _i12++) {
      const name = _arr12[_i12];
      if (typeof fs[name] === 'function') {
        const orig = fs[name];
        fs[name] = preserveProps(function(a, b, ...rest) {
          if (name === 'symlinkSync') {
            if (rest.length > 0) validateSymlinkType(rest[0]);
            return orig.call(this, toPath(a, false, 'target'), toPath(b, false, 'path'), ...rest);
          }
          if (name === 'symlink') {
            let typeArg;
            if (rest.length >= 2) typeArg = rest[0];
            if (typeArg !== undefined) validateSymlinkType(typeArg);
            return orig.call(this, toPath(a, false, 'target'), toPath(b, false, 'path'), ...rest);
          }
          return orig.call(this, toPath(a), toPath(b), ...rest);
        }, orig);
      }
    }
    if (fs.promises) {
      const _arr13 = ['mkdir', 'rm', 'rmdir', 'unlink', 'access', 'chmod', 'truncate'];
      for (let _i13 = 0; _i13 < _arr13.length; _i13++) {
        const name = _arr13[_i13];
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(p, ...rest) {
            if (name === 'truncate') return orig.call(this, toPath(p), validateTruncateLen(rest[0]));
            return orig.call(this, toPath(p), ...rest);
          };
        }
      }
      const _arr14 = ['rename', 'symlink', 'cp'];
      for (let _i14 = 0; _i14 < _arr14.length; _i14++) {
        const name = _arr14[_i14];
        if (typeof fs.promises[name] === 'function') {
          const orig = fs.promises[name];
          fs.promises[name] = async function(a, b, ...rest) {
            if (name === 'symlink') {
              if (rest.length > 0) validateSymlinkType(rest[0]);
              return orig.call(this, toPath(a, false, 'target'), toPath(b, false, 'path'), ...rest);
            }
            return orig.call(this, toPath(a), toPath(b), ...rest);
          };
        }
      }
    }

    // Ensure fs.realpath.native, fs.cp, fs.appendFile, fs.chmod, fs.mkdir, fs.rmdir, fs.rm, fs.readdir, fs.rename, fs.access, fs.truncate, fs.symlink, fs.readlink, fs.mkdtemp, fs.chown/fchown/lchown exist
    if (typeof fs.cp !== 'function' && typeof fs.cpSync === 'function') {
      fs.cp = function cp(src, dest, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "cb" argument must be of type function.', TypeError);
        const s = toPath(src);
        const d = toPath(dest);
        if (fs.promises && typeof fs.promises.cp === 'function') {
          fs.promises.cp(s, d, opts).then(() => cb(null), (err) => cb(err));
        } else {
          queueMicrotask(() => { try { fs.cpSync(s, d, opts); cb(null); } catch (e) { cb(e); } });
        }
      };
    }
    if (typeof fs.appendFile !== 'function' && typeof fs.appendFileSync === 'function') {
      fs.appendFile = function appendFile(p, data, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const target = typeof p === 'number' ? p : toPath(p);
        cleanWriteArgs(data, opts);
        queueMicrotask(() => { try { fs.appendFileSync(target, data, opts); cb(null); } catch (e) { cb(e); } });
      };
    }
    if (typeof fs.realpath !== 'function' && typeof fs.realpathSync === 'function') {
      fs.realpath = function realpath(p, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const resolved = toPath(p);
        stripNonUtf8Opt(opts);
        queueMicrotask(() => {
          let r;
          try { r = fs.realpathSync(resolved, opts); } catch (e) { cb(e); return; }
          cb(null, r);
        });
      };
      fs.realpath.native = function realpathNative(p, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const resolved = toPath(p);
        stripNonUtf8Opt(opts);
        queueMicrotask(() => {
          let r;
          try { r = (fs.realpathSync.native || fs.realpathSync)(resolved, opts); } catch (e) { cb(e); return; }
          cb(null, r);
        });
      };
    } else if (typeof fs.realpath === 'function' && typeof fs.realpath.native !== 'function') {
      fs.realpath.native = fs.realpath;
    }
    if (typeof fs.mkdtempSync === 'function') {
      const origMkdtempSync2 = fs.mkdtempSync;
      const mkdtempErrnoMap = { ENOENT: -2, EACCES: -13, EEXIST: -17, ENOTDIR: -20, EISDIR: -21, EINVAL: -22, EROFS: -30, ENAMETOOLONG: -36, ELOOP: -40 };
      fs.mkdtempSync = preserveProps(function mkdtempSync(prefix, opts) {
        const p = toPath(prefix);
        stripNonUtf8Opt(opts);
        try {
          return opts === undefined ? origMkdtempSync2.call(this, p) : origMkdtempSync2.call(this, p, opts);
        } catch (err) {
          if (err && typeof err === 'object') {
            if (!err.syscall) err.syscall = 'mkdtemp';
            if (err.errno === undefined && typeof err.code === 'string' && mkdtempErrnoMap[err.code] !== undefined) {
              err.errno = mkdtempErrnoMap[err.code];
            }
          }
          throw err;
        }
      }, origMkdtempSync2);
    }
    const _arr27 = [
      ['mkdir', 'mkdirSync', true], ['rmdir', 'rmdirSync', false], ['rm', 'rmSync', false],
      ['readdir', 'readdirSync', true], ['access', 'accessSync', false], ['chmod', 'chmodSync', false],
      ['truncate', 'truncateSync', false], ['readlink', 'readlinkSync', true], ['mkdtemp', 'mkdtempSync', true],
    ];
    for (let _i27 = 0; _i27 < _arr27.length; _i27++) {
      const asyncName = _arr27[_i27][0];
      const syncName = _arr27[_i27][1];
      const returnsVal = _arr27[_i27][2];
      if (typeof fs[asyncName] !== 'function' && typeof fs[syncName] === 'function') {
        fs[asyncName] = function(p, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          let opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const resolved = (asyncName === 'truncate' && typeof p === 'number') ? p : toPath(p);
          if (asyncName === 'mkdir' && opts !== undefined) {
            if (typeof opts === 'string' || typeof opts === 'number') {
              opts = { mode: parseFsMode(opts) & 0o777 };
            } else if (opts && typeof opts === 'object') {
              if (opts.recursive !== undefined && typeof opts.recursive !== 'boolean') {
                const msg = typeof globalThis.Bun !== 'undefined'
                  ? `The "recursive" property must be of type boolean, got ${typeof opts.recursive}`
                  : `The "options.recursive" property must be of type boolean.${fsRecv(opts.recursive)}`;
                throw nodeErr('ERR_INVALID_ARG_TYPE', msg, TypeError);
              }
              if (opts.mode !== undefined) {
                opts = Object.assign({}, opts, { mode: parseFsMode(opts.mode) & 0o777 });
              }
            }
          }
          if (asyncName === 'truncate') {
            validateTruncateLen(opts);
          }
          if (asyncName === 'readdir' || asyncName === 'readlink' || asyncName === 'mkdtemp') stripNonUtf8Opt(opts);
          queueMicrotask(() => {
            try {
              const v = opts === undefined ? fs[syncName](resolved) : fs[syncName](resolved, opts);
              if (returnsVal) cb(null, v); else cb(null);
            } catch (e) { cb(e); }
          });
        };
      }
    }
    const _arr21 = [['rename', 'renameSync'], ['symlink', 'symlinkSync'], ['link', 'linkSync']];
    for (let _i21 = 0; _i21 < _arr21.length; _i21++) {
      const asyncName = _arr21[_i21][0];
      const syncName = _arr21[_i21][1];
      if (typeof fs[asyncName] !== 'function' && typeof fs[syncName] === 'function') {
        fs[asyncName] = function(a, b, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const third = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const pa = toPath(a, false, asyncName === 'symlink' ? 'target' : 'path');
          const pb = toPath(b, false, 'path');
          if (asyncName === 'symlink' && third !== undefined) validateSymlinkType(third);
          queueMicrotask(() => { try { fs[syncName](pa, pb, third); cb(null); } catch (e) { cb(e); } });
        };
      }
    }
    {
      const validateId = (val, name) => {
        if (typeof val !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number.${fsRecv(val)}`, TypeError);
        if (!Number.isInteger(val) || val < -1 || val > 0xffffffff) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range.`, RangeError);
      };
      const origChownSync = typeof fs.chownSync === 'function' ? fs.chownSync : null;
      const origChown = typeof fs.chown === 'function' ? fs.chown : null;
      const origLchownSync = typeof fs.lchownSync === 'function' ? fs.lchownSync : null;
      const origLchown = typeof fs.lchown === 'function' ? fs.lchown : null;
      const origFchownSync = typeof fs.fchownSync === 'function' ? fs.fchownSync : null;
      const origFchown = typeof fs.fchown === 'function' ? fs.fchown : null;
      fs.chownSync = function chownSync(p, uid, gid) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (origChownSync) return origChownSync.call(this, resolved, uid, gid);
        fs.statSync(resolved);
      };
      fs.chown = function chown(p, uid, gid, cb) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (origChown) return origChown.call(this, resolved, uid, gid, cb);
        queueMicrotask(() => { try { fs.chownSync(resolved, uid, gid); cb(null); } catch (e) { cb(e); } });
      };
      fs.lchownSync = function lchownSync(p, uid, gid) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (origLchownSync) return origLchownSync.call(this, resolved, uid, gid);
        fs.lstatSync(resolved);
      };
      fs.lchown = function lchown(p, uid, gid, cb) {
        const resolved = toPath(p);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (origLchown) return origLchown.call(this, resolved, uid, gid, cb);
        queueMicrotask(() => { try { fs.lchownSync(resolved, uid, gid); cb(null); } catch (e) { cb(e); } });
      };
      fs.fchownSync = function fchownSync(fd, uid, gid) {
        if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be an integer.', TypeError);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (origFchownSync) return origFchownSync.call(this, fd, uid, gid);
      };
      fs.fchown = function fchown(fd, uid, gid, cb) {
        if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be an integer.', TypeError);
        validateId(uid, 'uid'); validateId(gid, 'gid');
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (origFchown) return origFchown.call(this, fd, uid, gid, cb);
        queueMicrotask(() => cb(null));
      };
      if (fs.promises) {
        const origPChown = typeof fs.promises.chown === 'function' ? fs.promises.chown : null;
        const origPLchown = typeof fs.promises.lchown === 'function' ? fs.promises.lchown : null;
        fs.promises.chown = async (p, uid, gid) => {
          const resolved = toPath(p);
          validateId(uid, 'uid'); validateId(gid, 'gid');
          return origPChown ? origPChown.call(fs.promises, resolved, uid, gid) : fs.chownSync(resolved, uid, gid);
        };
        fs.promises.lchown = async (p, uid, gid) => {
          const resolved = toPath(p);
          validateId(uid, 'uid'); validateId(gid, 'gid');
          return origPLchown ? origPLchown.call(fs.promises, resolved, uid, gid) : fs.lchownSync(resolved, uid, gid);
        };
      }
    }
    if (typeof fs.readvSync !== 'function' && typeof fs.readSync === 'function') {
      const checkVecFd = (fd) => {
        if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        if (!Number.isInteger(fd) || fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
      };
      const checkVecPos = (pos) => {
        if (pos === null || pos === undefined) return null;
        if (typeof pos !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "position" argument must be of type number.', TypeError);
        if (!Number.isInteger(pos)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "position" is out of range. It must be an integer. Received ${pos}`, RangeError);
        return pos;
      };
      fs.readvSync = function readvSync(fd, buffers, position = null) {
        checkVecFd(fd);
        if (!Array.isArray(buffers)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
        let pos = checkVecPos(position);
        let total = 0;
        for (const buf of buffers) {
          if (!ArrayBuffer.isView(buf)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" elements must be ArrayBufferView.', TypeError);
          if (buf.byteLength === 0) continue;
          const n = fs.readSync(fd, buf, 0, buf.byteLength, pos);
          total += n;
          if (pos !== null) pos += n;
          if (n < buf.byteLength) break;
        }
        return total;
      };
      fs.readv = function readv(fd, buffers, posOrCb, maybeCb) {
        const cb = typeof posOrCb === 'function' ? posOrCb : maybeCb;
        const pos = typeof posOrCb === 'function' ? null : posOrCb;
        checkVecFd(fd);
        if (!Array.isArray(buffers)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
        for (const buf of buffers) {
          if (!ArrayBuffer.isView(buf)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" elements must be ArrayBufferView.', TypeError);
        }
        const checkedPos = checkVecPos(pos);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => {
          let n;
          try { n = fs.readvSync(fd, buffers, checkedPos); } catch (e) { cb(e); return; }
          cb(null, n, buffers);
        });
      };
    }
    if (typeof fs.writevSync !== 'function' && typeof fs.writeSync === 'function') {
      const checkVecFd = (fd) => {
        if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        if (!Number.isInteger(fd) || fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
      };
      const checkVecPos = (pos) => {
        if (pos === null || pos === undefined) return null;
        if (typeof pos !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "position" argument must be of type number.', TypeError);
        if (!Number.isInteger(pos)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "position" is out of range. It must be an integer. Received ${pos}`, RangeError);
        return pos;
      };
      fs.writevSync = function writevSync(fd, buffers, position = null) {
        checkVecFd(fd);
        if (!Array.isArray(buffers)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
        let pos = checkVecPos(position);
        const len = buffers.length;
        const items = new Array(len);
        for (let i = 0; i < len; i++) {
          const buf = buffers[i];
          if (!ArrayBuffer.isView(buf)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" elements must be ArrayBufferView.', TypeError);
          items[i] = buf;
        }
        let total = 0;
        for (let i = 0; i < len; i++) {
          const buf = items[i];
          if (buf.buffer && buf.buffer.detached) continue;
          let bl;
          try { bl = buf.byteLength; } catch { continue; }
          if (bl === 0) continue;
          const n = fs.writeSync(fd, buf, 0, bl, pos);
          total += n;
          if (pos !== null) pos += n;
        }
        return total;
      };
      fs.writev = function writev(fd, buffers, posOrCb, maybeCb) {
        const cb = typeof posOrCb === 'function' ? posOrCb : maybeCb;
        const pos = typeof posOrCb === 'function' ? null : posOrCb;
        checkVecFd(fd);
        if (!Array.isArray(buffers)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
        for (const buf of buffers) {
          if (!ArrayBuffer.isView(buf)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" elements must be ArrayBufferView.', TypeError);
        }
        const checkedPos = checkVecPos(pos);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => {
          let n;
          try { n = fs.writevSync(fd, buffers, checkedPos); } catch (e) { cb(e); return; }
          cb(null, n, buffers);
        });
      };
    }
  }

  if (builtins.fs) {
    const fs = builtins.fs;
    if (fs.promises && typeof fs.openSync === 'function') {
      class FileHandle extends EventEmitter {
        constructor(fd, path) {
          super();
          this[kFileHandleBrand] = true;
          this._nativeFd = fd;
          this.fd = fd;
          this._path = path;
          this._closed = false;
          this._activeOps = 0;
          this._pendingIoOps = 0;
          this._closeWaiters = null;
        }
        _decPendingIoOps() {
          this._activeOps--;
          this._pendingIoOps--;
          if (this._pendingIoOps === 0 && this._closeWaiters) {
            const ws = this._closeWaiters;
            this._closeWaiters = null;
            for (let i = 0; i < ws.length; i++) ws[i]();
          }
        }
        _checkOpen(syscall) {
          if (this._closed || this._nativeFd < 0) {
            const err = new Error(`EBADF: bad file descriptor, ${syscall}`);
            err.code = 'EBADF';
            err.syscall = syscall;
            err.errno = -9;
            throw err;
          }
        }
        _ioFd() {
          return typeof this.fd === 'number' ? this.fd : this._nativeFd;
        }
        _detachForTransfer() {
          const fd = this._nativeFd;
          const path = this._path;
          this._closed = true;
          this._nativeFd = -1;
          this.fd = -1;
          return { fd, path };
        }
        async stat(opts) {
          this._checkOpen('fstat');
          this._activeOps++;
          try { return fs.fstatSync ? fs.fstatSync(this._ioFd(), opts) : fs.statSync(this._path, opts); }
          finally { this._activeOps--; }
        }
        async read(buffer, offset, length, position) {
          this._checkOpen('read');
          this._activeOps++;
          this._pendingIoOps++;
          try {
            if (buffer && typeof buffer === 'object' && !(buffer instanceof Uint8Array) && !ArrayBuffer.isView(buffer)) {
              const o = buffer;
              buffer = o.buffer !== undefined ? o.buffer : Buffer.alloc(16384);
              if (!ArrayBuffer.isView(buffer)) {
                throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
              }
              offset = o.offset ?? 0;
              length = o.length ?? (buffer.byteLength - offset);
              position = o.position ?? null;
            } else if (offset === null || (typeof offset === 'object' && offset !== null)) {
              const o = offset || {};
              offset = o.offset ?? 0;
              length = o.length ?? (buffer ? buffer.byteLength - offset : 0);
              position = o.position ?? null;
            } else {
              offset = offset ?? 0;
              position = position ?? null;
            }
            if (!buffer) buffer = Buffer.alloc(16384);
            if (length === undefined || length === null) length = buffer.byteLength - offset;
            await Promise.resolve();
            const bytesRead = fs.readSync(this._ioFd(), buffer, offset, length, position);
            return { bytesRead, buffer };
          } finally {
            this._decPendingIoOps();
          }
        }
        async write(buffer, offset, length, position) {
          this._checkOpen('write');
          if (typeof buffer !== 'string' && !ArrayBuffer.isView(buffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
          }
          this._activeOps++;
          try {
            if (typeof buffer === 'string') {
              const posArg = (typeof offset === 'number' && offset !== -1) ? offset : null;
              const encArg = typeof length === 'string' ? length : 'utf8';
              const buf = Buffer.from(buffer, encArg);
              const bytesWritten = fs.writeSync(this._ioFd(), buf, 0, buf.byteLength, posArg);
              return { bytesWritten, buffer };
            }
            const norm = normalizeFsWriteBufferArgs(buffer, offset, length, position);
            const bytesWritten = fs.writeSync(this._ioFd(), buffer, norm.offset, norm.length, norm.position);
            return { bytesWritten, buffer };
          } finally {
            this._activeOps--;
          }
        }
        async readFile(opts) {
          this._checkOpen('read');
          const signal = opts && typeof opts === 'object' ? opts.signal : null;
          const checkAbort = () => {
            if (signal && signal.aborted) {
              const err = new Error('The operation was aborted');
              err.name = 'AbortError';
              err.code = 'ABORT_ERR';
              if (signal.reason !== undefined) err.cause = signal.reason;
              throw err;
            }
          };
          checkAbort();
          this._activeOps++;
          try {
            if (signal) {
              await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
              checkAbort();
            }
            const chunks = [];
            const buf = Buffer.alloc(16384);
            while (true) {
              checkAbort();
              const n = fs.readSync(this._ioFd(), buf, 0, buf.length, null);
              if (n <= 0) break;
              chunks.push(Buffer.from(buf.subarray(0, n)));
            }
            const all = Buffer.concat(chunks);
            const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
            if (enc !== undefined && enc !== null && enc !== 'buffer') {
              if (typeof enc !== 'string' || !Buffer.isEncoding(enc)) {
                throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${enc}'`, TypeError);
              }
              return all.toString(enc);
            }
            return all;
          } finally {
            this._activeOps--;
          }
        }
        async writeFile(data, opts) {
          this._checkOpen('write');
          const signal = opts && typeof opts === 'object' ? opts.signal : null;
          const checkAbort = () => {
            if (signal && signal.aborted) {
              const err = new Error('The operation was aborted');
              err.name = 'AbortError';
              err.code = 'ABORT_ERR';
              if (signal.reason !== undefined) err.cause = signal.reason;
              throw err;
            }
          };
          checkAbort();
          this._activeOps++;
          try {
            const enc = typeof opts === 'string' ? opts : (opts && opts.encoding) || 'utf8';
            const writeBuf = async (chunk) => {
              checkAbort();
              const b = typeof chunk === 'string'
                ? Buffer.from(chunk, enc)
                : (Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : null));
              if (!b) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
              let written = 0;
              while (written < b.byteLength) {
                checkAbort();
                const chunkLen = signal ? Math.min(65536, b.byteLength - written) : (b.byteLength - written);
                const n = fs.writeSync(this._ioFd(), b, written, chunkLen, null);
                if (!n || n <= 0) break;
                written += n;
                if (signal && written < b.byteLength) {
                  await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
                }
              }
            };
            if (signal) {
              await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
              checkAbort();
            }
            if (typeof data === 'string' || ArrayBuffer.isView(data)) {
              await writeBuf(data);
            } else if (data && typeof data[Symbol.asyncIterator] === 'function') {
              for await (const part of data) await writeBuf(part);
            } else if (data && typeof data[Symbol.iterator] === 'function') {
              for (const part of data) await writeBuf(part);
            } else {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
            }
          } finally {
            this._activeOps--;
          }
        }
        async truncate(len = 0) { this._checkOpen('ftruncate'); if (typeof fs.ftruncateSync === 'function') fs.ftruncateSync(this._ioFd(), len); else fs.truncateSync(this._path, len); }
        async sync() { this._checkOpen('fsync'); if (typeof fs.fsyncSync === 'function') fs.fsyncSync(this._ioFd()); }
        async datasync() { this._checkOpen('fdatasync'); if (typeof fs.fdatasyncSync === 'function') fs.fdatasyncSync(this._ioFd()); }
        async chmod(mode) { this._checkOpen('fchmod'); if (typeof fs.fchmodSync === 'function') fs.fchmodSync(this._ioFd(), mode); else if (typeof fs.chmodSync === 'function') fs.chmodSync(this._path, mode); }
        async chown(uid, gid) { this._checkOpen('fchown'); if (typeof fs.fchownSync === 'function') fs.fchownSync(this._ioFd(), uid, gid); else if (typeof fs.chownSync === 'function') fs.chownSync(this._path, uid, gid); }
        async utimes(a, m) { this._checkOpen('futime'); if (typeof fs.futimesSync === 'function') fs.futimesSync(this._ioFd(), a, m); else if (typeof fs.utimesSync === 'function') fs.utimesSync(this._path, a, m); }
        async appendFile(data, opts) { return this.writeFile(data, opts); }
        async readv(buffers, position = null) {
          this._checkOpen('read');
          this._activeOps++;
          try {
            const bytesRead = fs.readvSync(this._ioFd(), buffers, position);
            return { bytesRead, buffers };
          } finally { this._activeOps--; }
        }
        async writev(buffers, position = null) {
          this._checkOpen('write');
          this._activeOps++;
          try {
            const bytesWritten = fs.writevSync(this._ioFd(), buffers, position);
            return { bytesWritten, buffers };
          } finally { this._activeOps--; }
        }
        createReadStream(opts) { return fs.createReadStream(null, Object.assign({}, opts || {}, { fd: this })); }
        createWriteStream(opts) { return fs.createWriteStream(null, Object.assign({}, opts || {}, { fd: this })); }
        readLines(opts) {
          const rs = this.createReadStream(opts);
          if (builtins.readline && typeof builtins.readline.createInterface === 'function') {
            return builtins.readline.createInterface({ input: rs, crlfDelay: Infinity });
          }
          return rs;
        }
        readableWebStream(opts = {}) {
          const self = this;
          const autoClose = !(opts && opts.autoClose === false);
          return new globalThis.ReadableStream({
            type: (opts && opts.type === 'bytes') ? 'bytes' : undefined,
            async pull(controller) {
              if (self._closed) { controller.close(); return; }
              const buf = Buffer.alloc(16384);
              const { bytesRead } = await self.read(buf, 0, buf.length, null);
              if (bytesRead <= 0) {
                controller.close();
                if (autoClose) await self.close();
              } else {
                controller.enqueue(new Uint8Array(buf.buffer, buf.byteOffset, bytesRead));
              }
            },
            async cancel() {
              if (autoClose && !self._closed) await self.close();
            },
          });
        }
        pull(...args) {
          if (this._closed || this.fd < 0) {
            throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
          }
          const self = this;
          let opts = {};
          let transforms = args;
          if (args.length > 0) {
            const last = args[args.length - 1];
            if (last && typeof last === 'object' && typeof last.transform !== 'function') {
              opts = last;
              transforms = args.slice(0, -1);
            }
          }
          if (opts.autoClose !== undefined && typeof opts.autoClose !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.autoClose" property must be of type boolean.', TypeError);
          }
          if (opts.signal !== undefined && (opts.signal === null || typeof opts.signal !== 'object' || typeof opts.signal.aborted !== 'boolean' || typeof opts.signal.addEventListener !== 'function')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
          }
          const _arr15 = ['start', 'limit', 'chunkSize', 'position', 'length'];
          for (let _i15 = 0; _i15 < _arr15.length; _i15++) {
            const numKey = _arr15[_i15];
            const v = opts[numKey];
            if (v !== undefined) {
              if (typeof v !== 'number') {
                throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${numKey}" property must be of type number.`, TypeError);
              }
              const minVal = numKey === 'chunkSize' ? 1 : 0;
              if (!Number.isInteger(v) || v < minVal) {
                throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.${numKey}" is out of range. Received ${v}`, RangeError);
              }
            }
          }
          if (this._pullLocked || this._writerLocked) {
            throw nodeErr('ERR_INVALID_STATE', 'FileHandle is currently locked by an active stream');
          }
          this._pullLocked = true;
          const chunkSize = typeof opts.chunkSize === 'number' ? opts.chunkSize : 16384;
          const autoClose = Boolean(opts.autoClose);
          const signal = opts.signal;
          let pos = typeof opts.position === 'number' ? opts.position : (typeof opts.start === 'number' ? opts.start : null);
          let remaining = typeof opts.limit === 'number' ? opts.limit : (typeof opts.length === 'number' ? opts.length : Infinity);
          const source = (async function* () {
            try {
              while (remaining > 0) {
                if (signal && signal.aborted) {
                  const err = new Error('The operation was aborted');
                  err.name = 'AbortError';
                  err.code = 'ABORT_ERR';
                  if (signal.reason !== undefined) err.cause = signal.reason;
                  throw err;
                }
                if (self._closed || self.fd < 0) {
                  throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
                }
                const toRead = Math.min(chunkSize, remaining);
                const buf = Buffer.allocUnsafe(toRead);
                const { bytesRead } = await self.read(buf, 0, toRead, pos);
                if (bytesRead <= 0) break;
                if (pos !== null) pos += bytesRead;
                if (Number.isFinite(remaining)) remaining -= bytesRead;
                yield [new Uint8Array(buf.buffer, buf.byteOffset, bytesRead)];
              }
            } finally {
              self._pullLocked = false;
              if (autoClose && !self._closed) {
                try { await self.close(); } catch {}
              }
            }
          })();
          const siMod = builtins['node:stream/iter'] || globalThis.__home_stream_iter_internal;
          if (transforms.length > 0 && siMod && typeof siMod.pull === 'function') {
            return siMod.pull(source, ...transforms);
          }
          return source;
        }
        pullSync(...args) {
          if (this._closed || this.fd < 0) {
            throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
          }
          const self = this;
          let opts = {};
          let transforms = args;
          if (args.length > 0) {
            const last = args[args.length - 1];
            if (last && typeof last === 'object' && typeof last.transform !== 'function') {
              opts = last;
              transforms = args.slice(0, -1);
            }
          }
          if (opts.autoClose !== undefined && typeof opts.autoClose !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.autoClose" property must be of type boolean.', TypeError);
          }
          const _arr16 = ['start', 'limit', 'chunkSize', 'position', 'length'];
          for (let _i16 = 0; _i16 < _arr16.length; _i16++) {
            const numKey = _arr16[_i16];
            const v = opts[numKey];
            if (v !== undefined) {
              if (typeof v !== 'number') {
                throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${numKey}" property must be of type number.`, TypeError);
              }
              const minVal = numKey === 'chunkSize' ? 1 : 0;
              if (!Number.isInteger(v) || v < minVal) {
                throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.${numKey}" is out of range. Received ${v}`, RangeError);
              }
            }
          }
          if (this._pullLocked || this._writerLocked) {
            throw nodeErr('ERR_INVALID_STATE', 'FileHandle is currently locked by an active stream');
          }
          this._pullLocked = true;
          const chunkSize = typeof opts.chunkSize === 'number' ? opts.chunkSize : 16384;
          const autoClose = Boolean(opts.autoClose);
          let pos = typeof opts.position === 'number' ? opts.position : (typeof opts.start === 'number' ? opts.start : null);
          let remaining = typeof opts.limit === 'number' ? opts.limit : (typeof opts.length === 'number' ? opts.length : Infinity);
          const source = (function* () {
            try {
              while (remaining > 0) {
                if (self._closed || self.fd < 0) {
                  throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
                }
                const toRead = Math.min(chunkSize, remaining);
                const buf = Buffer.allocUnsafe(toRead);
                const bytesRead = fs.readSync(self._ioFd(), buf, 0, toRead, pos);
                if (bytesRead <= 0) break;
                if (pos !== null) pos += bytesRead;
                if (Number.isFinite(remaining)) remaining -= bytesRead;
                yield [new Uint8Array(buf.buffer, buf.byteOffset, bytesRead)];
              }
            } finally {
              self._pullLocked = false;
              if (autoClose && !self._closed) {
                try { self._closed = true; const fd = self._nativeFd; self._nativeFd = -1; self.fd = -1; if (fd >= 0) fs.closeSync(fd); self.emit('close'); } catch {}
              }
            }
          })();
          const siMod = builtins['node:stream/iter'] || globalThis.__home_stream_iter_internal;
          if (transforms.length > 0 && siMod && typeof siMod.pullSync === 'function') {
            return siMod.pullSync(source, ...transforms);
          }
          return source;
        }
        writer(opts = {}) {
          if (this._closed || this.fd < 0) {
            throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
          }
          if (opts !== undefined && (opts === null || typeof opts !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
          }
          if (opts.autoClose !== undefined && typeof opts.autoClose !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.autoClose" property must be of type boolean.', TypeError);
          }
          if (opts.signal !== undefined && (opts.signal === null || typeof opts.signal !== 'object' || typeof opts.signal.aborted !== 'boolean' || typeof opts.signal.addEventListener !== 'function')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
          }
          const _arr17 = ['start', 'position', 'highWaterMark', 'limit', 'chunkSize'];
          for (let _i17 = 0; _i17 < _arr17.length; _i17++) {
            const numKey = _arr17[_i17];
            const v = opts[numKey];
            if (v !== undefined) {
              if (typeof v !== 'number') {
                throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${numKey}" property must be of type number.`, TypeError);
              }
              const minVal = (numKey === 'highWaterMark' || numKey === 'chunkSize') ? 1 : 0;
              if (!Number.isInteger(v) || v < minVal) {
                throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.${numKey}" is out of range. Received ${v}`, RangeError);
              }
            }
          }
          if (this._writerLocked || this._pullLocked) {
            throw nodeErr('ERR_INVALID_STATE', 'FileHandle is currently locked by an active writer');
          }
          this._writerLocked = true;
          const self = this;
          const autoClose = Boolean(opts && opts.autoClose);
          const syncChunkLimit = (opts && typeof opts.chunkSize === 'number') ? opts.chunkSize : 131072;
          const maxLimit = (opts && typeof opts.limit === 'number') ? opts.limit : Infinity;
          let pos = (opts && typeof opts.position === 'number') ? opts.position : (opts && typeof opts.start === 'number' ? opts.start : null);
          let totalBytes = 0;
          let pendingBytes = 0;
          let closed = false;
          let failed = false;
          let failErr = null;
          let inFlight = 0;
          let deferredClose = false;
          let endPromise = null;
          const deferredWaiters = [];
          const makeAbortErr = (sig) => {
            const err = new Error('The operation was aborted');
            err.name = 'AbortError';
            err.code = 'ABORT_ERR';
            if (sig && sig.reason !== undefined) err.cause = sig.reason;
            return err;
          };
          const checkSignal = (opOpts) => {
            const sig = opOpts && typeof opOpts === 'object' ? opOpts.signal : undefined;
            if (sig && sig.aborted) throw makeAbortErr(sig);
            if (opts && opts.signal && opts.signal.aborted) throw makeAbortErr(opts.signal);
          };
          const toBuf = (c) => {
            if (Buffer.isBuffer(c)) return c;
            if (typeof c === 'string') return Buffer.from(c, 'utf8');
            if (ArrayBuffer.isView(c)) return Buffer.from(c.buffer, c.byteOffset, c.byteLength);
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Uint8Array.', TypeError);
          };
          const ensureWritable = () => {
            if (failed) throw failErr || nodeErr('ERR_INVALID_STATE', 'Writer has failed');
            if (closed) throw nodeErr('ERR_INVALID_STATE', 'Writer is already closed', TypeError);
            if (self._closed || self.fd < 0) throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
          };
          const closeHandleSync = () => {
            self._writerLocked = false;
            if (autoClose && !self._closed) {
              self._closed = true;
              const fd = self._nativeFd;
              self._nativeFd = -1;
              self.fd = -1;
              if (fd >= 0) { try { fs.closeSync(fd); } catch {} }
              self.emit('close');
            }
          };
          const finishInFlight = () => {
            inFlight--;
            if (inFlight === 0 && deferredClose) {
              deferredClose = false;
              closeHandleSync();
              while (deferredWaiters.length > 0) deferredWaiters.shift()();
            }
          };
          const writerObj = {
            get desiredSize() { return (closed || failed) ? null : 1; },
            async write(chunk, writeOpts) {
              checkSignal(writeOpts);
              ensureWritable();
              const buf = toBuf(chunk);
              if (buf.byteLength === 0) return;
              if (totalBytes + pendingBytes + buf.byteLength > maxLimit) {
                throw nodeErr('ERR_OUT_OF_RANGE', `Write exceeds configured limit of ${maxLimit} bytes`, RangeError);
              }
              const writePos = pos;
              if (pos !== null) pos += buf.byteLength;
              inFlight++;
              pendingBytes += buf.byteLength;
              try {
                const { bytesWritten } = await self.write(buf, 0, buf.byteLength, writePos);
                totalBytes += bytesWritten;
              } finally {
                pendingBytes -= buf.byteLength;
                finishInFlight();
              }
            },
            async writev(chunks, writeOpts) {
              checkSignal(writeOpts);
              ensureWritable();
              if (!Array.isArray(chunks)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
              const bufs = chunks.map(toBuf).filter((b) => b.byteLength > 0);
              if (bufs.length === 0) return;
              let sum = 0;
              for (let i = 0; i < bufs.length; i++) sum += bufs[i].byteLength;
              if (totalBytes + pendingBytes + sum > maxLimit) {
                throw nodeErr('ERR_OUT_OF_RANGE', `Write exceeds configured limit of ${maxLimit} bytes`, RangeError);
              }
              const writePos = pos;
              if (pos !== null) pos += sum;
              inFlight++;
              pendingBytes += sum;
              try {
                const { bytesWritten } = await self.writev(bufs, writePos);
                totalBytes += bytesWritten;
              } finally {
                pendingBytes -= sum;
                finishInFlight();
              }
            },
            writeSync(chunk) {
              if (inFlight > 0 || closed || failed) return false;
              if (self._closed || self.fd < 0) throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
              const buf = toBuf(chunk);
              if (buf.byteLength === 0) return true;
              if (buf.byteLength > syncChunkLimit) return false;
              if (totalBytes + buf.byteLength > maxLimit) return false;
              const bytesWritten = fs.writeSync(self._ioFd(), buf, 0, buf.byteLength, pos);
              if (pos !== null) pos += bytesWritten;
              totalBytes += bytesWritten;
              return true;
            },
            writevSync(chunks) {
              if (inFlight > 0 || closed || failed) return false;
              if (self._closed || self.fd < 0) throw nodeErr('ERR_INVALID_STATE', 'FileHandle is closed');
              if (!Array.isArray(chunks)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
              const bufs = chunks.map(toBuf).filter((b) => b.byteLength > 0);
              if (bufs.length === 0) return true;
              let sum = 0;
              for (let i = 0; i < bufs.length; i++) sum += bufs[i].byteLength;
              if (sum > syncChunkLimit) return false;
              if (totalBytes + sum > maxLimit) return false;
              const bytesWritten = fs.writevSync(self._ioFd(), bufs, pos);
              if (pos !== null) pos += bytesWritten;
              totalBytes += bytesWritten;
              return true;
            },
            end(endOpts) {
              try { checkSignal(endOpts); } catch (e) { return Promise.reject(e); }
              if (failed) return Promise.reject(failErr || nodeErr('ERR_INVALID_STATE', 'Writer has failed'));
              if (endPromise) return endPromise;
              if (closed) return Promise.resolve(totalBytes);
              closed = true;
              endPromise = (async () => {
                if (inFlight > 0) {
                  deferredClose = true;
                  await new Promise((r) => deferredWaiters.push(r));
                  return totalBytes;
                }
                self._writerLocked = false;
                if (autoClose && !self._closed) await self.close();
                return totalBytes;
              })();
              return endPromise;
            },
            endSync() {
              if (failed || inFlight > 0) return -1;
              if (closed) return totalBytes;
              closed = true;
              closeHandleSync();
              return totalBytes;
            },
            fail(reason) {
              if (closed || failed) return;
              failed = true;
              failErr = reason instanceof Error ? reason : new Error(reason !== undefined ? String(reason) : 'Writer failed');
              if (inFlight > 0) { deferredClose = true; return; }
              closeHandleSync();
            },
            async [Symbol.asyncDispose]() {
              if (endPromise) {
                await endPromise;
                return;
              }
              if (!closed && !failed) writerObj.fail();
            },
            [Symbol.dispose]() {
              if (!closed && !failed) writerObj.fail();
            },
          };
          return writerObj;
        }
        async close() {
          if (this._closed) return;
          if (this._pendingIoOps > 0) {
            await new Promise((r) => {
              if (!this._closeWaiters) this._closeWaiters = [];
              this._closeWaiters.push(r);
            });
            if (this._closed) return;
          }
          const fd = this._nativeFd;
          this._closed = true;
          this._nativeFd = -1;
          this.fd = -1;
          if (fd >= 0) {
            try {
              fs.closeSync(fd);
            } catch (err) {
              if (err && typeof err === 'object') {
                if (!err.syscall) err.syscall = 'close';
                if (!err.code) err.code = 'EBADF';
              }
              throw err;
            }
          }
          this.emit('close');
        }
        get [Symbol.toStringTag]() { return 'FileHandle'; }
        async [Symbol.asyncDispose]() { await this.close(); }
      }
      FileHandleCtor = FileHandle;
      fs.promises._wrapFd = (fd, p) => new FileHandle(fd, p);
      fs.promises.open = async function open(path, flags = 'r', mode = 0o666) {
        const fd = fs.openSync(path, flags, mode);
        const p = (path && typeof path === 'object' && path.protocol === 'file:' && builtins.url && builtins.url.fileURLToPath)
          ? builtins.url.fileURLToPath(path.href)
          : (Buffer.isBuffer(path) || path instanceof Uint8Array ? Buffer.from(path).toString('utf8') : String(path));
        return new FileHandle(fd, p);
      };
    }

    // Full Node.js fs.cpSync / fs.cp / fs.promises.cp (symlinks, dereference, verbatimSymlinks, preserveTimestamps, async filter)
    {
      const pathMod = builtins.path;
      const toCpPath = (p, argName) => {
        if (typeof p === 'string') return p;
        if (Buffer.isBuffer(p) || p instanceof Uint8Array) return Buffer.from(p).toString('utf8');
        if (p && typeof p === 'object' && p.protocol === 'file:' && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          return builtins.url.fileURLToPath(p);
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${argName}" argument must be of type string or an instance of Buffer or URL.`, TypeError);
      };
      const makeCpErr = (code, src, dest, msg) => {
        const e = nodeErr(code, msg);
        e.path = code === 'ERR_FS_CP_EEXIST' ? dest : src;
        e.dest = dest;
        return e;
      };
      const parseCpOpts = (opts) => {
        if (opts === undefined || opts === null) opts = {};
        if (typeof opts !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const boolOpt = (k, def) => {
          if (opts[k] === undefined) return def;
          if (typeof opts[k] !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${k}" property must be of type boolean.`, TypeError);
          return opts[k];
        };
        if (opts.filter !== undefined && typeof opts.filter !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.filter" property must be of type function.', TypeError);
        }
        if (opts.mode !== undefined) {
          if (typeof opts.mode !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.mode" property must be of type number.', TypeError);
          }
          if (!Number.isInteger(opts.mode) || opts.mode < 0 || opts.mode > 7) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.mode" is out of range. It must be >= 0 and <= 7. Received ${opts.mode}`, RangeError);
          }
        }
        const dereference = boolOpt('dereference', false);
        if (Object.prototype.hasOwnProperty.call(opts, 'verbatimSymlinks') && typeof opts.verbatimSymlinks !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.verbatimSymlinks" property must be of type boolean.', TypeError);
        }
        const verbatimSymlinks = boolOpt('verbatimSymlinks', false);
        if (dereference && verbatimSymlinks) {
          throw nodeErr('ERR_INCOMPATIBLE_OPTION_PAIR', 'Option "dereference" cannot be used in combination with option "verbatimSymlinks"', TypeError);
        }
        return {
          dereference,
          errorOnExist: boolOpt('errorOnExist', false),
          filter: opts.filter,
          force: boolOpt('force', true),
          mode: opts.mode || 0,
          preserveTimestamps: boolOpt('preserveTimestamps', false),
          recursive: boolOpt('recursive', false),
          verbatimSymlinks,
        };
      };
      const statMaybe = (p, deref) => {
        try { return deref ? fs.statSync(p) : fs.lstatSync(p); }
        catch (e) { if (e && e.code === 'ENOENT') return null; throw e; }
      };
      const isSameNode = (a, b) => Boolean(a && b && a.dev !== undefined && b.dev !== undefined && a.ino !== undefined && b.ino !== undefined && a.dev === b.dev && a.ino === b.ino && a.ino !== 0);
      const resolvePhysicalDest = (destPath) => {
        let cur = pathMod.resolve(destPath);
        const tail = [];
        for (;;) {
          try { return pathMod.resolve(fs.realpathSync(cur), ...tail.reverse()); }
          catch (e) {
            if (!e || e.code !== 'ENOENT') return pathMod.resolve(destPath);
            const parent = pathMod.dirname(cur);
            if (parent === cur) return pathMod.resolve(destPath);
            tail.push(pathMod.basename(cur));
            cur = parent;
          }
        }
      };
      const isSrcSubdir = (src, dest) => {
        const normSrc = src.endsWith(pathMod.sep) ? src : src + pathMod.sep;
        return dest === src || dest.startsWith(normSrc);
      };
      const checkSpecialKinds = (st, src, dest) => {
        if (typeof st.isFIFO === 'function' && st.isFIFO()) throw makeCpErr('ERR_FS_CP_FIFO_PIPE', src, dest, `Cannot copy a FIFO pipe: ${src}`);
        if (typeof st.isSocket === 'function' && st.isSocket()) throw makeCpErr('ERR_FS_CP_SOCKET', src, dest, `Cannot copy a socket file: ${src}`);
      };
      const copyFileLeaf = (src, dest, srcStat, destStat, o) => {
        if (destStat) {
          if (destStat.isDirectory()) throw makeCpErr('ERR_FS_CP_NON_DIR_TO_DIR', src, dest, `Cannot overwrite directory ${dest} with non-directory ${src}`);
          if (!o.force) {
            if (o.errorOnExist) throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
            return;
          }
          try { fs.unlinkSync(dest); } catch {}
        }
        fs.mkdirSync(pathMod.dirname(dest), { recursive: true });
        fs.copyFileSync(src, dest, o.mode);
        if (o.preserveTimestamps && typeof fs.utimesSync === 'function') {
          try {
            if (typeof srcStat.mode === 'number' && (srcStat.mode & 0o200) === 0) {
              try { fs.chmodSync(dest, (srcStat.mode & 0o7777) | 0o200); } catch {}
            }
            const atime = typeof srcStat.atimeMs === 'number' ? srcStat.atimeMs / 1000 : (srcStat.atime || new Date());
            const mtime = typeof srcStat.mtimeMs === 'number' ? srcStat.mtimeMs / 1000 : (srcStat.mtime || new Date());
            fs.utimesSync(dest, atime, mtime);
          } catch {}
        }
        try { if (typeof srcStat.mode === 'number') fs.chmodSync(dest, srcStat.mode & 0o7777); } catch {}
      };
      const copySymlinkLeaf = (src, dest, destStat, o) => {
        let linkTarget = fs.readlinkSync(src);
        const resolvedSrcTarget = pathMod.resolve(pathMod.dirname(src), linkTarget);
        if (!o.verbatimSymlinks && !pathMod.isAbsolute(linkTarget)) {
          linkTarget = resolvedSrcTarget;
        }
        if (destStat) {
          if (destStat.isDirectory()) throw makeCpErr('ERR_FS_CP_NON_DIR_TO_DIR', src, dest, `Cannot overwrite directory ${dest} with symlink ${src}`);
          if (typeof destStat.isSymbolicLink === 'function' && destStat.isSymbolicLink()) {
            const destRawTarget = fs.readlinkSync(dest);
            const resolvedDestTarget = pathMod.resolve(pathMod.dirname(dest), destRawTarget);
            if (isSrcSubdir(resolvedDestTarget, pathMod.resolve(src))) {
              throw makeCpErr('ERR_FS_CP_SYMLINK_TO_SUBDIRECTORY', src, dest, `Cannot overwrite ${resolvedDestTarget} with ${src}`);
            }
            if (resolvedSrcTarget === pathMod.resolve(dest) || isSrcSubdir(resolvedSrcTarget, pathMod.resolve(dest))) {
              throw makeCpErr('ERR_FS_CP_EINVAL', src, dest, `src and dest cannot be the same: ${src}`);
            }
            if (!o.force) {
              if (o.errorOnExist) throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
              return;
            }
            fs.unlinkSync(dest);
          } else {
            if (!o.force) {
              if (o.errorOnExist) throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
              return;
            }
            // Copying a symlink over an existing non-symlink file throws EEXIST in Node.js
            fs.symlinkSync(linkTarget, dest);
            return;
          }
        }
        fs.mkdirSync(pathMod.dirname(dest), { recursive: true });
        fs.symlinkSync(linkTarget, dest);
      };
      const validatePair = (src, dest, o) => {
        const srcStat = o.dereference ? fs.statSync(src) : fs.lstatSync(src);
        checkSpecialKinds(srcStat, src, dest);
        const destStat = statMaybe(dest, o.dereference);
        if (isSameNode(srcStat, destStat)) {
          throw makeCpErr('ERR_FS_CP_EINVAL', src, dest, `src and dest cannot be the same: ${src}`);
        }
        if (srcStat.isDirectory()) {
          if (destStat && !destStat.isDirectory()) {
            throw makeCpErr('ERR_FS_CP_DIR_TO_NON_DIR', src, dest, `Cannot overwrite non-directory ${dest} with directory ${src}`);
          }
          if (destStat && !o.force && o.errorOnExist) {
            throw makeCpErr('ERR_FS_CP_EEXIST', src, dest, `${dest} already exists`);
          }
          let canonSrc;
          try { canonSrc = fs.realpathSync(src); } catch { canonSrc = pathMod.resolve(src); }
          const canonDest = resolvePhysicalDest(dest);
          if (isSrcSubdir(canonSrc, canonDest)) {
            throw makeCpErr('ERR_FS_CP_EINVAL', src, dest, `Cannot copy ${src} to a subdirectory of self ${dest}`);
          }
          if (!o.recursive) {
            throw makeCpErr('ERR_FS_EISDIR', src, dest, `Path is a directory: ${src}`);
          }
        }
        return { srcStat, destStat };
      };

      fs.cpSync = function cpSync(src, dest, opts) {
        const s0 = toCpPath(src, 'src');
        const d0 = toCpPath(dest, 'dest');
        const o = parseCpOpts(opts);
        const visit = (s, d) => {
          if (o.filter) {
            const keep = o.filter(s, d);
            if (keep && typeof keep.then === 'function') {
              throw nodeErr('ERR_INVALID_RETURN_VALUE', 'The "filter" callback cannot return a Promise in cpSync.', TypeError);
            }
            if (!keep) return;
          }
          const { srcStat, destStat } = validatePair(s, d, o);
          if (srcStat.isSymbolicLink && srcStat.isSymbolicLink()) {
            copySymlinkLeaf(s, d, destStat, o);
            return;
          }
          if (srcStat.isDirectory()) {
            const created = !destStat;
            if (created) fs.mkdirSync(d, { recursive: true });
            const entries = fs.readdirSync(s);
            for (let i = 0; i < entries.length; i++) {
              visit(pathMod.join(s, entries[i]), pathMod.join(d, entries[i]));
            }
            if (created && typeof srcStat.mode === 'number') {
              try { fs.chmodSync(d, srcStat.mode & 0o7777); } catch {}
            }
            return;
          }
          copyFileLeaf(s, d, srcStat, destStat, o);
        };
        visit(s0, d0);
      };

      async function cpAsyncInner(s0, d0, o) {
        const visit = async (s, d) => {
          if (o.filter) {
            const keep = await o.filter(s, d);
            if (!keep) return;
          }
          const { srcStat, destStat } = validatePair(s, d, o);
          if (srcStat.isSymbolicLink && srcStat.isSymbolicLink()) {
            copySymlinkLeaf(s, d, destStat, o);
            return;
          }
          if (srcStat.isDirectory()) {
            const created = !destStat;
            if (created) fs.mkdirSync(d, { recursive: true });
            const entries = fs.readdirSync(s);
            for (let i = 0; i < entries.length; i++) {
              await visit(pathMod.join(s, entries[i]), pathMod.join(d, entries[i]));
            }
            if (created && typeof srcStat.mode === 'number') {
              try { fs.chmodSync(d, srcStat.mode & 0o7777); } catch {}
            }
            return;
          }
          copyFileLeaf(s, d, srcStat, destStat, o);
        };
        await visit(s0, d0);
      }

      async function cpAsync(src, dest, opts) {
        const s0 = toCpPath(src, 'src');
        const d0 = toCpPath(dest, 'dest');
        const o = parseCpOpts(opts);
        await cpAsyncInner(s0, d0, o);
      }

      fs.cp = function cp(src, dest, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') {
          const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "cb" argument must be of type function. Received ${rec}`, TypeError);
        }
        const s0 = toCpPath(src, 'src');
        const d0 = toCpPath(dest, 'dest');
        const o = parseCpOpts(opts);
        cpAsyncInner(s0, d0, o).then(() => cb(null), (err) => cb(err));
      };
      if (fs.promises) {
        fs.promises.cp = cpAsync;
      }
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
        builtins['node:fs'].cpSync = fs.cpSync;
        builtins['node:fs'].cp = fs.cp;
        if (builtins['node:fs'].promises) builtins['node:fs'].promises.cp = cpAsync;
      }
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].cp = cpAsync;
      if (builtins['fs/promises']) builtins['fs/promises'].cp = cpAsync;
    }

    if (typeof globalThis.Blob === 'function') {
      const resolveBlobPath = (filePath) => {
        if (typeof filePath === 'string') {
          if (filePath.includes('\0')) throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'path' must be a string, Uint8Array, or URL without null bytes.", TypeError);
          return filePath;
        }
        if (Buffer.isBuffer(filePath) || ArrayBuffer.isView(filePath)) {
          const s = Buffer.from(filePath.buffer, filePath.byteOffset, filePath.byteLength).toString('utf8');
          if (s.includes('\0')) throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'path' must be a string, Uint8Array, or URL without null bytes.", TypeError);
          return s;
        }
        if (filePath && typeof filePath === 'object' && filePath.protocol === 'file:' && builtins.url && builtins.url.fileURLToPath) {
          return builtins.url.fileURLToPath(filePath);
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
      };
      if (typeof fs.openAsBlobSync !== 'function') {
        const openAsBlobSyncFn = function openAsBlobSync(filePath, options) {
          const p = resolveBlobPath(filePath);
          const data = fs.readFileSync(p);
          const type = options && typeof options === 'object' && options.type ? String(options.type) : '';
          return new globalThis.Blob([data], type ? { type } : undefined);
        };
        Object.defineProperty(fs, 'openAsBlobSync', { value: openAsBlobSyncFn, writable: true, configurable: true, enumerable: false });
        if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
          Object.defineProperty(builtins['node:fs'], 'openAsBlobSync', { value: openAsBlobSyncFn, writable: true, configurable: true, enumerable: false });
        }
      }
      if (typeof fs.openAsBlob !== 'function') {
        fs.openAsBlob = async function openAsBlob(filePath, options) {
          if (options !== undefined && (options === null || typeof options !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
          }
          const p = resolveBlobPath(filePath);
          const data = fs.readFileSync(p);
          const type = options && options.type !== undefined ? String(options.type) : '';
          return new globalThis.Blob([data], type ? { type } : undefined);
        };
        if (builtins['node:fs'] && builtins['node:fs'] !== fs) builtins['node:fs'].openAsBlob = fs.openAsBlob;
      }
    }

    if (typeof fs.lchmodSync !== 'function' && globalThis.process && globalThis.process.platform === 'darwin') {
      const resolveLchmodPath = (filePath) => {
        if (typeof filePath === 'string') {
          if (filePath.includes('\0')) throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'path' must be a string, Uint8Array, or URL without null bytes.", TypeError);
          return filePath;
        }
        if (Buffer.isBuffer(filePath) || ArrayBuffer.isView(filePath)) {
          const s = Buffer.from(filePath.buffer, filePath.byteOffset, filePath.byteLength).toString('utf8');
          if (s.includes('\0')) throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'path' must be a string, Uint8Array, or URL without null bytes.", TypeError);
          return s;
        }
        if (filePath && typeof filePath === 'object' && filePath.protocol === 'file:' && builtins.url && builtins.url.fileURLToPath) {
          return builtins.url.fileURLToPath(filePath);
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
      };
      const validateLchmodMode = (mode) => {
        if (typeof mode === 'string') {
          if (!/^[0-7]+$/.test(mode)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
          }
          const parsed = parseInt(mode, 8);
          if (parsed < 0 || parsed > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${mode}`, RangeError);
          }
          return parsed;
        }
        if (typeof mode === 'number') {
          if (!Number.isInteger(mode)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be an integer. Received ${mode}`, RangeError);
          }
          if (mode < 0 || mode > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${mode}`, RangeError);
          }
          return mode;
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number or string.', TypeError);
      };
      const applyLchmodSync = (p, m) => {
        const st = fs.lstatSync(p);
        if (!st.isSymbolicLink || !st.isSymbolicLink()) {
          fs.chmodSync(p, m);
        } else {
          const cp = builtins.child_process || (typeof require === 'function' ? require('child_process') : null);
          if (cp && typeof cp.execFileSync === 'function') {
            cp.execFileSync('/bin/chmod', ['-h', (m & 0o7777).toString(8), p]);
          }
        }
      };
      fs.lchmodSync = function lchmodSync(filePath, mode) {
        const p = resolveLchmodPath(filePath);
        const m = validateLchmodMode(mode);
        applyLchmodSync(p, m);
      };
      fs.lchmod = function lchmod(filePath, mode, cb) {
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const p = resolveLchmodPath(filePath);
        const m = validateLchmodMode(mode);
        queueMicrotask(() => {
          try { applyLchmodSync(p, m); }
          catch (e) { cb(e); return; }
          cb(null);
        });
      };
      if (fs.promises) {
        fs.promises.lchmod = async function lchmodPromise(filePath, mode) {
          const p = resolveLchmodPath(filePath);
          const m = validateLchmodMode(mode);
          applyLchmodSync(p, m);
        };
      }
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
        builtins['node:fs'].lchmodSync = fs.lchmodSync;
        builtins['node:fs'].lchmod = fs.lchmod;
        if (builtins['node:fs'].promises) builtins['node:fs'].promises.lchmod = fs.promises && fs.promises.lchmod;
      }
      if (builtins['node:fs/promises'] && fs.promises) builtins['node:fs/promises'].lchmod = fs.promises.lchmod;
      if (builtins['fs/promises'] && fs.promises) builtins['fs/promises'].lchmod = fs.promises.lchmod;
    }

    if (typeof fs.Utf8Stream !== 'function') {
      class Utf8Stream extends EventEmitter {
        constructor(opts = {}) {
          super();
          const o = typeof opts === 'string' || typeof opts === 'number' ? { dest: opts } : (opts || {});
          this.file = typeof o.dest === 'string' ? o.dest : undefined;
          this.fd = typeof o.fd === 'number' ? o.fd : (typeof o.dest === 'number' ? o.dest : -1);
          this.minLength = typeof o.minLength === 'number' ? o.minLength : 0;
          this.maxLength = typeof o.maxLength === 'number' ? o.maxLength : 0;
          this.sync = Boolean(o.sync);
          this.fsync = Boolean(o.fsync);
          this.append = o.append !== false;
          this.mkdir = Boolean(o.mkdir);
          this.mode = typeof o.mode === 'number' ? o.mode : 0o666;
          this.periodicFlush = typeof o.periodicFlush === 'number' ? o.periodicFlush : 0;
          this.contentMode = o.contentMode || 'utf8';
          this.writing = false;
          this._buf = '';
          this._destroyed = false;
          this._ended = false;
          this._timer = null;
          if (this.fd === -1 && this.file) {
            if (this.mkdir && builtins.path) {
              fs.mkdirSync(builtins.path.dirname(this.file), { recursive: true });
            }
            this.fd = fs.openSync(this.file, this.append ? 'a' : 'w', this.mode);
          }
          if (this.periodicFlush > 0) {
            this._timer = setInterval(() => this.flush(), this.periodicFlush);
            if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
          }
          queueMicrotask(() => { if (!this._destroyed) this.emit('ready'); });
        }
        write(data) {
          if (this._destroyed || this._ended) throw new Error('Utf8Stream is closed');
          const str = typeof data === 'string' ? data : Buffer.from(data).toString('utf8');
          this._buf += str;
          if (this._buf.length >= this.minLength) {
            this.flushSync();
          }
          return true;
        }
        flushSync() {
          if (this._destroyed || this._buf.length === 0) return;
          const chunk = this._buf;
          this._buf = '';
          if (this.fd >= 0) {
            fs.writeSync(this.fd, chunk);
            if (this.fsync && typeof fs.fsyncSync === 'function') {
              try { fs.fsyncSync(this.fd); } catch {}
            }
          }
          this.emit('drain');
        }
        flush(cb) {
          try {
            this.flushSync();
            if (typeof cb === 'function') queueMicrotask(() => cb(null));
          } catch (err) {
            if (typeof cb === 'function') queueMicrotask(() => cb(err));
            else this.emit('error', err);
          }
        }
        reopen(file) {
          this.flushSync();
          if (this.fd > 2) { try { fs.closeSync(this.fd); } catch {} }
          if (file !== undefined) this.file = String(file);
          if (this.file) {
            this.fd = fs.openSync(this.file, this.append ? 'a' : 'w', this.mode);
          }
          this.emit('ready');
        }
        end() {
          if (this._ended) return;
          this._ended = true;
          this.flushSync();
          this.destroy();
        }
        destroy() {
          if (this._destroyed) return;
          this._destroyed = true;
          if (this._timer) { clearInterval(this._timer); this._timer = null; }
          if (this.fd > 2) { try { fs.closeSync(this.fd); } catch {} this.fd = -1; }
          this.emit('close');
        }
      }
      Object.defineProperty(fs, 'Utf8Stream', {
        value: Utf8Stream,
        writable: true,
        configurable: true,
        enumerable: false,
      });
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
        Object.defineProperty(builtins['node:fs'], 'Utf8Stream', {
          value: Utf8Stream,
          writable: true,
          configurable: true,
          enumerable: false,
        });
      }
    }

    {
      const pathMod = builtins.path;
      const expandBraces = (pat) => {
        // Expand top-level {a,b,c} brace groups recursively (ignoring commas inside [] or () or escaped)
        let depth = 0;
        let inClass = false;
        let inParen = 0;
        let openIdx = -1;
        let closeIdx = -1;
        const commas = [];
        for (let i = 0; i < pat.length; i++) {
          const ch = pat[i];
          if (ch === '\\') { i++; continue; }
          if (inClass) {
            if (ch === ']') inClass = false;
            continue;
          }
          if (ch === '[') { inClass = true; continue; }
          if (ch === '(' && i > 0 && '+*?@!'.includes(pat[i - 1])) { inParen++; continue; }
          if (ch === ')' && inParen > 0) { inParen--; continue; }
          if (inParen > 0) continue;
          if (ch === '{') {
            if (depth === 0) { openIdx = i; commas.length = 0; }
            depth++;
          } else if (ch === '}' && depth > 0) {
            depth--;
            if (depth === 0) {
              if (commas.length > 0) { closeIdx = i; break; }
              openIdx = -1;
            }
          } else if (ch === ',' && depth === 1) {
            commas.push(i);
          }
        }
        if (openIdx === -1 || closeIdx === -1) return [pat];
        const prefix = pat.slice(0, openIdx);
        const suffix = pat.slice(closeIdx + 1);
        const parts = [];
        let start = openIdx + 1;
        for (let ci = 0; ci < commas.length; ci++) {
          parts.push(pat.slice(start, commas[ci]));
          start = commas[ci] + 1;
        }
        parts.push(pat.slice(start, closeIdx));
        const res = [];
        for (let pi = 0; pi < parts.length; pi++) {
          const expanded = expandBraces(prefix + parts[pi] + suffix);
          for (let ei = 0; ei < expanded.length; ei++) res.push(expanded[ei]);
        }
        return res;
      };

      const segMatcherCache = new Map();
      const compileSegmentPattern = (seg) => {
        if (segMatcherCache.has(seg)) return segMatcherCache.get(seg);
        const parseSub = (s, start, stopAtParen) => {
          let re = '';
          let i = start;
          while (i < s.length) {
            const ch = s[i];
            if (stopAtParen && ch === ')') return { re, next: i + 1 };
            if (stopAtParen && ch === '|') { re += '|'; i++; continue; }
            if (ch === '\\' && i + 1 < s.length) {
              re += '\\' + s[i + 1];
              i += 2;
              continue;
            }
            if ((ch === '+' || ch === '*' || ch === '?' || ch === '@' || ch === '!') && s[i + 1] === '(') {
              const inner = parseSub(s, i + 2, true);
              if (ch === '!') {
                re += `(?:(?!(?:${inner.re})$)[^/]*)`;
              } else if (ch === '+') {
                re += `(?:${inner.re})+`;
              } else if (ch === '*') {
                re += `(?:${inner.re})*`;
              } else if (ch === '?') {
                re += `(?:${inner.re})?`;
              } else {
                re += `(?:${inner.re})`;
              }
              i = inner.next;
              continue;
            }
            if (ch === '*') {
              re += '[^/]*';
              i++;
            } else if (ch === '?') {
              re += '[^/]';
              i++;
            } else if (ch === '[') {
              let j = i + 1;
              let cls = '[';
              if (j < s.length && (s[j] === '!' || s[j] === '^')) { cls += '^'; j++; }
              if (j < s.length && s[j] === ']') { cls += '\\]'; j++; }
              while (j < s.length && s[j] !== ']') {
                if (s[j] === '\\' && j + 1 < s.length) { cls += '\\' + s[j + 1]; j += 2; }
                else { cls += s[j]; j++; }
              }
              if (j < s.length && s[j] === ']') {
                cls += ']';
                re += cls;
                i = j + 1;
              } else {
                re += '\\[';
                i++;
              }
            } else if ('\\^$.|+()[]{}'.includes(ch)) {
              re += '\\' + ch;
              i++;
            } else {
              re += ch;
              i++;
            }
          }
          return { re, next: i };
        };
        const { re } = parseSub(seg, 0, false);
        const allowDot = seg.startsWith('.');
        const rx = new RegExp(`^${re}$`);
        const matcher = (name) => {
          if (!allowDot && name.startsWith('.')) return false;
          return rx.test(name);
        };
        if (segMatcherCache.size >= 512) segMatcherCache.clear();
        segMatcherCache.set(seg, matcher);
        return matcher;
      };

      const isWildcardSeg = (seg) => /[*?[\]]|[+*?@!]\(/.test(seg);

      const scanExpandedPattern = (rawPat, cwd, followSymlinks, outSet, checkExcludedDir, fsCache) => {
        const isAbs = rawPat.startsWith('/');
        const dirsOnly = rawPat.length > 0 && rawPat.endsWith('/');
        const trimmed = rawPat.replace(/\/+$/, '');
        const rawParts = trimmed.split('/').filter((s, i) => s.length > 0 || (isAbs && i === 0));
        // Strip leading empty root marker if absolute
        let startIdx = 0;
        if (isAbs && rawParts.length > 0 && rawParts[0] === '') startIdx = 1;
        const rawSegs = rawParts.slice(startIdx);
        // Track whether pattern started with explicit ./ (affects symlink edge step)
        let hadDotSlash = false;
        while (rawSegs.length > 0 && rawSegs[0] === '.') {
          hadDotSlash = true;
          rawSegs.shift();
        }
        // Collapse consecutive ** segments
        const segs = [];
        for (let i = 0; i < rawSegs.length; i++) {
          if (rawSegs[i] === '**' && segs.length > 0 && segs[segs.length - 1] === '**') continue;
          segs.push(rawSegs[i]);
        }
        if (segs.length === 0) {
          if (isAbs) outSet.add('/');
          return;
        }
        const matchers = segs.map((s) => (s === '**' || s === '.' || s === '..' || !isWildcardSeg(s) ? null : compileSegmentPattern(s)));
        const rootFs = isAbs ? '/' : cwd;
        const lstatCache = fsCache ? fsCache.lstat : null;
        const statCache = fsCache ? fsCache.stat : null;
        const readdirCache = fsCache ? fsCache.readdir : null;
        const realpathCache = fsCache ? fsCache.realpath : null;
        const realpathSafe = (p) => {
          if (realpathCache && realpathCache.has(p)) return realpathCache.get(p);
          let v = null;
          try { v = fs.realpathSync(p); } catch { v = null; }
          if (realpathCache) realpathCache.set(p, v);
          return v;
        };
        const rootReal = realpathSafe(rootFs) || rootFs;
        const initAncestors = new Set([rootReal]);

        const lstatSafe = (p) => {
          if (lstatCache && lstatCache.has(p)) return lstatCache.get(p);
          let v = null;
          try { v = fs.lstatSync(p); } catch { v = null; }
          if (lstatCache) lstatCache.set(p, v);
          return v;
        };
        const statSafe = (p) => {
          if (statCache && statCache.has(p)) return statCache.get(p);
          let v = null;
          try { v = fs.statSync(p); } catch { v = null; }
          if (statCache) statCache.set(p, v);
          return v;
        };
        const readdirSafe = (p) => {
          if (readdirCache && readdirCache.has(p)) return readdirCache.get(p);
          let v = null;
          try { v = fs.readdirSync(p); } catch { v = null; }
          if (readdirCache) readdirCache.set(p, v);
          return v;
        };

        const joinRel = (rel, name) => {
          if (isAbs) return rel === '/' ? `/${name}` : `${rel}/${name}`;
          return rel ? `${rel}/${name}` : name;
        };
        const fsPathFor = (rel) => {
          if (isAbs) return rel || '/';
          return rel ? pathMod.join(cwd, rel) : cwd;
        };

        const emitCandidate = (rel, st, lstatObj) => {
          if (rel === '' && !isAbs) return;
          if (dirsOnly) {
            const effSt = st || statSafe(fsPathFor(rel));
            if (!effSt || !effSt.isDirectory()) return;
          }
          outSet.add(rel);
        };

        const visitedStates = new Set();

        const step = (rel, segIdx, ancestors, symlinkBudget) => {
          const stateKey = `${rel}\0${segIdx}\0${symlinkBudget}`;
          if (visitedStates.has(stateKey)) return;
          visitedStates.add(stateKey);

          const curFs = fsPathFor(rel);
          if (rel !== '' && rel !== '/' && checkExcludedDir && checkExcludedDir(rel)) return;

          if (segIdx >= segs.length) {
            const lst = lstatSafe(curFs);
            if (!lst) return;
            const st = lst.isSymbolicLink() ? statSafe(curFs) : lst;
            emitCandidate(rel, st, lst);
            return;
          }

          const seg = segs[segIdx];
          if (seg === '.') {
            const st = statSafe(curFs);
            if (!st || !st.isDirectory()) return;
            step(rel, segIdx + 1, ancestors, symlinkBudget);
            return;
          }
          if (seg === '..') {
            const st = statSafe(curFs);
            if (!st || !st.isDirectory()) return;
            let parentRel;
            if (isAbs) {
              const lastSlash = rel.lastIndexOf('/');
              parentRel = lastSlash <= 0 ? '/' : rel.slice(0, lastSlash);
            } else {
              const lastSlash = rel.lastIndexOf('/');
              parentRel = lastSlash === -1 ? '' : rel.slice(0, lastSlash);
            }
            step(parentRel, segIdx + 1, ancestors, symlinkBudget);
            return;
          }

          if (seg === '**') {
            // Option 1: match zero directories (advance segIdx)
            if (segIdx + 1 < segs.length) {
              step(rel, segIdx + 1, ancestors, symlinkBudget);
            } else if (rel !== '' && rel !== '/') {
              const lst = lstatSafe(curFs);
              if (lst) {
                const st = lst.isSymbolicLink() ? statSafe(curFs) : lst;
                emitCandidate(rel, st, lst);
              }
            }
            // Option 2: descend into child entries of curFs
            const entries = readdirSafe(curFs);
            if (!entries) return;
            for (let i = 0; i < entries.length; i++) {
              const ent = entries[i];
              const name = typeof ent === 'string' ? ent : ent.name;
              if (name.startsWith('.')) continue;
              const childRel = joinRel(rel, name);
              if (checkExcludedDir && checkExcludedDir(childRel)) continue;
              const childFs = fsPathFor(childRel);
              const lst = lstatSafe(childFs);
              if (!lst) continue;
              const isLink = lst.isSymbolicLink();
              const isDir = !isLink && lst.isDirectory();
              if (segIdx + 1 === segs.length) {
                const st = isLink ? statSafe(childFs) : lst;
                emitCandidate(childRel, st, lst);
              }
              if (isDir) {
                let nextAnc = ancestors;
                if (followSymlinks) {
                  const r = realpathSafe(childFs);
                  if (r) {
                    if (ancestors.has(r)) continue;
                    nextAnc = new Set(ancestors);
                    nextAnc.add(r);
                  }
                }
                step(childRel, segIdx, nextAnc, symlinkBudget);
              } else if (isLink) {
                const targetSt = statSafe(childFs);
                if (targetSt && targetSt.isDirectory()) {
                  if (followSymlinks) {
                    const r = realpathSafe(childFs);
                    if (r && !ancestors.has(r)) {
                      const nextAnc = new Set(ancestors);
                      nextAnc.add(r);
                      step(childRel, segIdx, nextAnc, symlinkBudget);
                    }
                  } else if (symlinkBudget > 0) {
                    step(childRel, segIdx, ancestors, symlinkBudget - 1);
                  } else if (segIdx > 0 && segIdx + 1 < segs.length && matchers[segIdx + 1]) {
                    // Explicit wildcard following non-leading ** (e.g. a/symlink/a/**/*) matches children of symlink dir
                    step(childRel, segIdx + 1, ancestors, 0);
                  }
                }
              }
            }
            return;
          }

          if (!matchers[segIdx]) {
            // Literal segment
            const childRel = joinRel(rel, seg);
            const childFs = fsPathFor(childRel);
            const lst = lstatSafe(childFs);
            if (!lst) return;
            if (segIdx + 1 === segs.length) {
              const st = lst.isSymbolicLink() ? statSafe(childFs) : lst;
              emitCandidate(childRel, st, lst);
              return;
            }
            const nextIsDir = lst.isDirectory() || (lst.isSymbolicLink() && (() => { const s = statSafe(childFs); return Boolean(s && s.isDirectory()); })());
            if (!nextIsDir) return;
            let nextAnc = ancestors;
            if (followSymlinks) {
              const r = realpathSafe(childFs);
              if (r) {
                if (ancestors.has(r)) return;
                nextAnc = new Set(ancestors);
                nextAnc.add(r);
              }
            }
            step(childRel, segIdx + 1, nextAnc, symlinkBudget);
            return;
          }

          // Wildcard segment
          const entries = readdirSafe(curFs);
          if (!entries) return;
          const matchFn = matchers[segIdx];
          for (let i = 0; i < entries.length; i++) {
            const ent = entries[i];
            const name = typeof ent === 'string' ? ent : ent.name;
            if (!matchFn(name)) continue;
            const childRel = joinRel(rel, name);
            const childFs = fsPathFor(childRel);
            const lst = lstatSafe(childFs);
            if (!lst) continue;
            if (segIdx + 1 === segs.length) {
              const st = lst.isSymbolicLink() ? statSafe(childFs) : lst;
              emitCandidate(childRel, st, lst);
            } else {
              const nextIsDir = lst.isDirectory() || (lst.isSymbolicLink() && (() => { const s = statSafe(childFs); return Boolean(s && s.isDirectory()); })());
              if (nextIsDir) {
                let nextAnc = ancestors;
                if (followSymlinks) {
                  const r = realpathSafe(childFs);
                  if (r) {
                    if (ancestors.has(r)) continue;
                    nextAnc = new Set(ancestors);
                    nextAnc.add(r);
                  }
                }
                step(childRel, segIdx + 1, nextAnc, symlinkBudget);
              }
            }
          }
        };

        // Leading ./ with ** allows one extra symlink hop per ** group matching Node.js glob.js semantics
        let dotStarBudget = 0;
        if (hadDotSlash && !followSymlinks) {
          for (let i = 0; i < segs.length; i++) {
            if (segs[i] === '**') dotStarBudget++;
          }
          if (dotStarBudget > 0 && segs[segs.length - 1] === '**') dotStarBudget = Math.max(1, dotStarBudget - 1);
        }
        step(isAbs ? '/' : '', 0, initAncestors, dotStarBudget);
      };

      function globSync(pattern, opts) {
        if (typeof pattern !== 'string' && !Array.isArray(pattern)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pattern" argument must be of type string or an instance of Array.', TypeError);
        }
        const patterns = Array.isArray(pattern) ? pattern : [pattern];
        for (let i = 0; i < patterns.length; i++) {
          if (typeof patterns[i] !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "pattern[${i}]" argument must be of type string.`, TypeError);
          }
        }
        if (opts !== undefined && (opts === null || typeof opts !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const o = opts || {};
        if (o.followSymlinks !== undefined && typeof o.followSymlinks !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.followSymlinks" property must be of type boolean.', TypeError);
        }
        const followSymlinks = Boolean(o.followSymlinks);
        let cwd = process.cwd();
        if (o.cwd !== undefined) {
          if (typeof o.cwd === 'string') cwd = o.cwd;
          else if (o.cwd && typeof o.cwd === 'object' && o.cwd.protocol === 'file:' && builtins.url && builtins.url.fileURLToPath) {
            cwd = builtins.url.fileURLToPath(o.cwd);
          } else {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.cwd" property must be of type string or an instance of URL.', TypeError);
          }
        }
        const withFileTypes = Boolean(o.withFileTypes);
        const fsCache = {
          lstat: new Map(),
          stat: new Map(),
          readdir: new Map(),
          realpath: new Map(),
        };
        const direntCache = new Map();
        const makeDirent = (rel) => {
          if (direntCache.has(rel)) return direntCache.get(rel);
          const full = pathMod ? (pathMod.isAbsolute(rel) ? rel : pathMod.join(cwd, rel)) : `${cwd}/${rel}`;
          let st;
          if (fsCache.lstat.has(full)) {
            st = fsCache.lstat.get(full);
          } else {
            st = null;
            try { st = fs.lstatSync(full); } catch {}
            fsCache.lstat.set(full, st);
          }
          const name = pathMod ? pathMod.basename(rel) : rel;
          const parentPath = pathMod ? pathMod.dirname(full) : cwd;
          const d = fs.Dirent && fs.Dirent.prototype ? Object.create(fs.Dirent.prototype) : {};
          Object.assign(d, {
            name,
            parentPath,
            path: parentPath,
            isFile: () => Boolean(st && st.isFile && st.isFile()),
            isDirectory: () => Boolean(st && st.isDirectory && st.isDirectory()),
            isSymbolicLink: () => Boolean(st && st.isSymbolicLink && st.isSymbolicLink()),
            isBlockDevice: () => Boolean(st && st.isBlockDevice && st.isBlockDevice()),
            isCharacterDevice: () => Boolean(st && st.isCharacterDevice && st.isCharacterDevice()),
            isFIFO: () => Boolean(st && st.isFIFO && st.isFIFO()),
            isSocket: () => Boolean(st && st.isSocket && st.isSocket()),
          });
          direntCache.set(rel, d);
          return d;
        };
        let excludeFn = null;
        let excludedPathSet = null;
        if (o.exclude !== undefined) {
          if (typeof o.exclude === 'function') {
            const fn = o.exclude;
            excludeFn = (rel) => Boolean(fn(withFileTypes ? makeDirent(rel) : rel));
          } else if (Array.isArray(o.exclude)) {
            excludedPathSet = new Set();
            for (let ei = 0; ei < o.exclude.length; ei++) {
              const exPat = String(o.exclude[ei]);
              if (
                exPat.length > 0 &&
                !isWildcardSeg(exPat) &&
                !exPat.includes('**') &&
                !exPat.includes('{') &&
                !exPat.includes('//') &&
                !exPat.startsWith('./') &&
                !exPat.includes('/./') &&
                !exPat.includes('/../') &&
                !exPat.endsWith('/.') &&
                !exPat.endsWith('/..') &&
                exPat !== '.' &&
                exPat !== '..'
              ) {
                const cleanLit = exPat.length > 1 ? exPat.replace(/\/+$/, '') : exPat;
                excludedPathSet.add(cleanLit);
                continue;
              }
              const expandedEx = expandBraces(exPat);
              for (let j = 0; j < expandedEx.length; j++) {
                scanExpandedPattern(expandedEx[j], cwd, followSymlinks, excludedPathSet, null, fsCache);
              }
            }
          } else {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.exclude" property must be of type function or an instance of Array.', TypeError);
          }
        }
        const excludeCache = new Map();
        const isExcluded = (rel) => {
          if (!excludeFn && !excludedPathSet) return false;
          if (excludeCache.has(rel)) return excludeCache.get(rel);
          const isAbs = rel.startsWith('/');
          const parts = (isAbs ? rel.slice(1) : rel).split('/');
          let prefix = '';
          for (let i = 0; i < parts.length; i++) {
            prefix = i === 0 ? (isAbs ? '/' + parts[0] : parts[0]) : `${prefix}/${parts[i]}`;
            let ex = excludeCache.get(prefix);
            if (ex === undefined) {
              if (excludedPathSet && excludedPathSet.has(prefix)) ex = true;
              else if (excludeFn) ex = excludeFn(prefix);
              else ex = false;
              excludeCache.set(prefix, ex);
            }
            if (ex) {
              excludeCache.set(rel, true);
              return true;
            }
          }
          excludeCache.set(rel, false);
          return false;
        };
        const rawMatches = new Set();
        for (let i = 0; i < patterns.length; i++) {
          const expanded = expandBraces(patterns[i]);
          for (let j = 0; j < expanded.length; j++) {
            scanExpandedPattern(expanded[j], cwd, followSymlinks, rawMatches, null, fsCache);
          }
        }
        const out = [];
        for (const rel of rawMatches) {
          if (isExcluded(rel)) continue;
          if (withFileTypes) out.push(makeDirent(rel));
          else out.push(rel);
        }
        return out;
      }
      if (typeof fs.globSync !== 'function') fs.globSync = globSync;
      if (typeof fs.glob !== 'function') {
        fs.glob = function glob(pattern, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const opts = typeof optsOrCb === 'function' ? {} : optsOrCb;
          if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
          const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function')
            ? globalThis.process.nextTick
            : queueMicrotask;
          sched(() => {
            let res;
            try {
              res = fs.globSync(pattern, opts);
            } catch (e) {
              cb(e);
              return;
            }
            cb(null, res);
          });
        };
      }
      if (fs.promises && typeof fs.promises.glob !== 'function') {
        fs.promises.glob = async function* glob(pattern, opts) {
          for (const item of fs.globSync(pattern, opts)) yield item;
        };
      }
    }
    if (typeof fs.openSync === 'function') {
      const origOpenSync = fs.openSync;
      const checkOpenPath = (p) => {
        let resolved;
        if (typeof p === 'string') resolved = p;
        else if (p && typeof p === 'object' && p.protocol === 'file:' && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          if (/%00|\0/.test(p.pathname || p.href || '')) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
          }
          resolved = builtins.url.fileURLToPath(p.href);
        }
        else if (Buffer && Buffer.isBuffer(p)) resolved = p.toString('utf8');
        else if (p instanceof Uint8Array) resolved = Buffer.from(p).toString('utf8');
        else throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
        if (resolved.includes('\0')) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
        return resolved;
      };
      const validateOpenFlagsAndMode = (flags, mode) => {
        if (typeof flags === 'number') {
          if (!Number.isInteger(flags)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "flags" is out of range. It must be an integer. Received ${flags}`, RangeError);
          }
          if (flags < -2147483648 || flags > 2147483647) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "flags" is out of range. It must be >= -2147483648 and <= 2147483647. Received ${flags}`, RangeError);
          }
        }
        if (mode === undefined || mode === null) return undefined;
        let m = mode;
        if (typeof m === 'string') {
          if (!/^[0-7]+$/.test(m)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${m}'`, TypeError);
          }
          m = parseInt(m, 8);
          if (m < 0 || m > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${m}`, RangeError);
          }
          return m;
        }
        if (typeof m === 'number') {
          if (!Number.isInteger(m)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be an integer. Received ${m}`, RangeError);
          }
          if (m < 0 || m > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${m}`, RangeError);
          }
          return m;
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number or string.', TypeError);
      };
      fs.openSync = function openSync(p, flags, mode) {
        const resolved = checkOpenPath(p);
        const m = validateOpenFlagsAndMode(flags, mode);
        return arguments.length <= 1 ? origOpenSync.call(this, resolved)
          : (arguments.length === 2 || m === undefined ? origOpenSync.call(this, resolved, flags) : origOpenSync.call(this, resolved, flags, m));
      };
      const fifoCoords = new Map();
      const fifoWriteFds = new Map();
      const getFifoCoord = (p) => {
        const key = String(p);
        let st = fifoCoords.get(key);
        if (!st) {
          st = {
            path: key,
            readerFd: null,
            readerReady: false,
            readerClosed: false,
            writerFds: new Set(),
            bytesWritten: 0,
            bytesRead: 0,
            writerClosed: false,
            pendingWriters: [],
            onDataWaiters: [],
          };
          fifoCoords.set(key, st);
        }
        return st;
      };
      const wakeFifoData = (st) => {
        const ws = st.onDataWaiters.splice(0);
        for (let i = 0; i < ws.length; i++) ws[i]();
      };
      const makeFifoEpipe = (p) => {
        const ep = new Error(`EPIPE: broken pipe, open '${p}'`);
        ep.code = 'EPIPE';
        ep.errno = -32;
        ep.syscall = 'open';
        return ep;
      };
      const fifoCoordObj = {
        get: getFifoCoord,
        wakeData: wakeFifoData,
        notifyReaderReady(st) {
          st.readerReady = true;
          const pw = st.pendingWriters.splice(0);
          for (let i = 0; i < pw.length; i++) pw[i](null);
        },
        notifyReaderClosed(st) {
          st.readerClosed = true;
          st.readerFd = null;
          const pw = st.pendingWriters.splice(0);
          const ep = makeFifoEpipe(st.path);
          for (let i = 0; i < pw.length; i++) pw[i](ep);
        },
      };
      Object.defineProperty(fs, '_homeFifoCoord', {
        value: fifoCoordObj,
        writable: true,
        configurable: true,
        enumerable: false,
      });
      if (builtins['node:fs'] && builtins['node:fs'] !== fs) {
        Object.defineProperty(builtins['node:fs'], '_homeFifoCoord', {
          value: fifoCoordObj,
          writable: true,
          configurable: true,
          enumerable: false,
        });
      }
      if (typeof fs.writeSync === 'function') {
        const origFifoWriteSync = fs.writeSync;
        fs.writeSync = function writeSync(fd) {
          const n = origFifoWriteSync.apply(this, arguments);
          const fSt = fifoWriteFds.get(fd);
          if (fSt && typeof n === 'number' && n > 0) {
            fSt.bytesWritten += n;
            wakeFifoData(fSt);
          }
          return n;
        };
      }
      if (typeof fs.closeSync === 'function') {
        const origFifoCloseSync = fs.closeSync;
        fs.closeSync = function closeSync(fd) {
          const fSt = fifoWriteFds.get(fd);
          if (fSt) {
            fifoWriteFds.delete(fd);
            fSt.writerFds.delete(fd);
            if (fSt.writerFds.size === 0) {
              fSt.writerClosed = true;
              wakeFifoData(fSt);
            }
          }
          return origFifoCloseSync.apply(this, arguments);
        };
      }
      fs.open = function open(p, flags, mode, cb) {
        if (typeof flags === 'function') { cb = flags; flags = 'r'; mode = 0o666; }
        else if (typeof mode === 'function') { cb = mode; mode = 0o666; }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const resolved = checkOpenPath(p);
        const m = validateOpenFlagsAndMode(flags, mode);
        let isFifoWrite = false;
        const oWronly = (fs.constants && typeof fs.constants.O_WRONLY === 'number') ? fs.constants.O_WRONLY : 1;
        if (flags === 'w' || flags === 'a' || flags === oWronly) {
          try {
            const st = fs.statSync(resolved);
            if (st && typeof st.isFIFO === 'function' && st.isFIFO()) isFifoWrite = true;
          } catch {}
        }
        if (isFifoWrite) {
          const fSt = getFifoCoord(resolved);
          let settled = false;
          const finishWriter = (err) => {
            if (settled) return;
            settled = true;
            if (err) { cb(err); return; }
            try {
              const fd = m === undefined ? fs.openSync(resolved, 'r+') : fs.openSync(resolved, 'r+', m);
              fSt.writerFds.add(fd);
              fifoWriteFds.set(fd, fSt);
              cb(null, fd);
            } catch (e) {
              cb(e);
            }
          };
          if (fSt.readerReady) {
            queueMicrotask(() => finishWriter(null));
          } else if (fSt.readerClosed) {
            queueMicrotask(() => finishWriter(makeFifoEpipe(resolved)));
          } else {
            fSt.pendingWriters.push(finishWriter);
            const fallbackTimer = setTimeout(() => {
              const idx = fSt.pendingWriters.indexOf(finishWriter);
              if (idx >= 0) fSt.pendingWriters.splice(idx, 1);
              finishWriter(makeFifoEpipe(resolved));
            }, 3000);
            if (fallbackTimer && typeof fallbackTimer.unref === 'function') fallbackTimer.unref();
          }
          return;
        }
        queueMicrotask(() => {
          let fd;
          try {
            fd = m === undefined ? fs.openSync(resolved, flags) : fs.openSync(resolved, flags, m);
          } catch (e) {
            cb(e);
            return;
          }
          cb(null, fd);
        });
      };
      if (typeof fs.writeFile === 'function') {
        const origAsyncWriteFile = fs.writeFile;
        fs.writeFile = function writeFile(file, data, options, callback) {
          if (typeof options === 'function') { callback = options; options = undefined; }
          if (typeof file === 'string' && typeof callback === 'function') {
            let isFifo = false;
            try {
              const st = fs.statSync(file);
              if (st && typeof st.isFIFO === 'function' && st.isFIFO()) isFifo = true;
            } catch {}
            if (isFifo) {
              const enc = typeof options === 'string' ? options : (options && options.encoding) || 'utf8';
              const buf = Buffer.isBuffer(data) ? data : (ArrayBuffer.isView(data) ? Buffer.from(data.buffer, data.byteOffset, data.byteLength) : Buffer.from(String(data), enc));
              fs.open(file, 'w', (openErr, fd) => {
                if (openErr) { callback(openErr); return; }
                try {
                  fs.writeSync(fd, buf, 0, buf.length);
                  fs.closeSync(fd);
                  callback(null);
                } catch (wErr) {
                  try { fs.closeSync(fd); } catch {}
                  callback(wErr);
                }
              });
              return;
            }
          }
          return origAsyncWriteFile.apply(this, arguments);
        };
      }
    }
    if (typeof fs.closeSync === 'function') {
      const origCloseSync = fs.closeSync;
      const fmtFdRecv = (val) => {
        if (val === null) return ' Received null';
        if (val === undefined) return ' Received undefined';
        if (typeof val === 'string') return ` Received type string ('${val}')`;
        if (typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${typeof val === 'bigint' ? `${val}n` : val})`;
        if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
        if (Array.isArray(val)) return ' Received an instance of Array';
        return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
      };
      fs.closeSync = function closeSync(fd) {
        if (typeof fd !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fmtFdRecv(fd)}`, TypeError);
        }
        try {
          return origCloseSync.call(this, fd);
        } catch (err) {
          if (err && err.code === 'EBADF' && typeof err.message === 'string' && !err.message.includes('bad file descriptor')) {
            err.message = 'EBADF: bad file descriptor, close';
          }
          throw err;
        }
      };
      fs.close = function close(fd, cb) {
        if (typeof fd !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fmtFdRecv(fd)}`, TypeError);
        }
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFdRecv(cb)}`, TypeError);
        }
        const sched = typeof setImmediate === 'function' ? setImmediate : queueMicrotask;
        sched(() => { try { fs.closeSync(fd); if (typeof cb === 'function') cb(null); } catch (e) { if (typeof cb === 'function') cb(e); } });
      };
    }
    const MAX_I64 = (1n << 63n) - 1n;
    function validateFsReadPosition(position, length) {
      if (position === undefined || position === null) return null;
      if (typeof position === 'number') {
        if (!Number.isInteger(position) || position < -1 || position > Number.MAX_SAFE_INTEGER) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "position" is out of range. Received ${position}`, RangeError);
        }
        return position;
      }
      if (typeof position === 'bigint') {
        const maxPos = MAX_I64 - BigInt(typeof length === 'number' && length > 0 ? length : 0);
        if (position < -1n || position > maxPos) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "position" is out of range. Received ${position}n`, RangeError);
        }
        return position;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "position" argument must be of type number or bigint.', TypeError);
    }
    if (typeof fs.readSync === 'function') {
      const origReadSync0 = fs.readSync;
      fs.readSync = function readSync(fd, buffer, offset, length, position) {
        if (typeof fd !== 'number' || !Number.isInteger(fd)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        }
        if (!ArrayBuffer.isView(buffer)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        let effBuf = buffer;
        let effOffset = offset;
        let effLen = length;
        let effPos = position;
        if (arguments.length <= 3) {
          if (offset === undefined || offset === null) {
            effOffset = 0;
            effLen = buffer.byteLength;
            effPos = null;
          } else if (typeof offset === 'object' && !Array.isArray(offset)) {
            effOffset = offset.offset ?? 0;
            effLen = offset.length ?? (buffer.byteLength - effOffset);
            effPos = offset.position ?? null;
          } else {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
          }
        } else if (offset && typeof offset === 'object') {
          effOffset = offset.offset ?? 0;
          effLen = offset.length ?? (buffer.byteLength - effOffset);
          effPos = offset.position ?? null;
        }
        if (effOffset === undefined) effOffset = 0;
        if (typeof effOffset !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(effOffset)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be an integer. Received ${effOffset}`, RangeError);
        }
        if (effOffset < 0 || effOffset > buffer.byteLength) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${buffer.byteLength}. Received ${effOffset}`, RangeError);
        }
        if (arguments.length <= 3) {
          if (effLen === undefined) effLen = buffer.byteLength - effOffset;
          else effLen = effLen | 0;
        } else {
          effLen = effLen | 0;
        }
        if (buffer.byteLength === 0) {
          if (effLen > 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'buffer' is empty and cannot be written.", TypeError);
          }
          return 0;
        }
        if (effOffset > buffer.byteLength) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${buffer.byteLength}. Received ${effOffset}`, RangeError);
        }
        if (effLen < 0 || effLen > buffer.byteLength - effOffset) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. Received ${effLen}`, RangeError);
        }
        const validatedPos = validateFsReadPosition(effPos, effLen);
        if (typeof validatedPos === 'bigint' && validatedPos > BigInt(Number.MAX_SAFE_INTEGER)) {
          return 0;
        }
        const rawNumPos = typeof validatedPos === 'bigint' ? Number(validatedPos) : validatedPos;
        const numPos = rawNumPos === -1 ? null : rawNumPos;
        try {
          return origReadSync0.call(this, fd, effBuf, effOffset, effLen, numPos);
        } catch (err) {
          if (err && err.code === 'EIO' && typeof numPos === 'number' && numPos > 0x7fffffff) {
            err.code = 'EOVERFLOW';
          }
          throw err;
        }
      };
    }
    if (typeof fs.read !== 'function' && typeof fs.readSync === 'function') {
      fs.read = function read(fd, buffer, offset, length, position, cb) {
        if (typeof fd !== 'number' || !Number.isInteger(fd)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        }
        if (typeof buffer === 'function') {
          cb = buffer; buffer = Buffer.alloc(16384); offset = 0; length = 16384; position = null;
        } else if (buffer === null || buffer === undefined || (typeof buffer === 'object' && !ArrayBuffer.isView(buffer) && !Array.isArray(buffer))) {
          const o = buffer || {};
          cb = offset;
          buffer = o.buffer !== undefined ? o.buffer : Buffer.alloc(16384);
          offset = o.offset ?? 0;
          length = o.length ?? (buffer && typeof buffer.byteLength === 'number' ? buffer.byteLength - offset : 0);
          position = o.position ?? null;
        } else if (!ArrayBuffer.isView(buffer)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
        } else if (typeof offset === 'function') {
          cb = offset; offset = 0; length = buffer.byteLength; position = null;
        } else if (offset === null || (typeof offset === 'object' && offset !== null && !Array.isArray(offset))) {
          const o = offset || {};
          cb = length;
          offset = o.offset ?? 0;
          length = o.length ?? (buffer.byteLength - offset);
          position = o.position ?? null;
        }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (!ArrayBuffer.isView(buffer)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        if (offset === undefined) offset = 0;
        if (typeof offset !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(offset)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be an integer. Received ${offset}`, RangeError);
        }
        if (offset < 0 || offset > buffer.byteLength) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${buffer.byteLength}. Received ${offset}`, RangeError);
        }
        if (length === undefined) length = buffer.byteLength - offset;
        if (typeof length !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "length" argument must be of type number.', TypeError);
        }
        if (buffer.byteLength === 0 && length > 0) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'buffer' is empty and cannot be written.", TypeError);
        }
        if (!Number.isInteger(length) || length < 0 || length > buffer.byteLength - offset) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. Received ${length}`, RangeError);
        }
        validateFsReadPosition(position, length);
        const sched = typeof setImmediate === 'function' ? setImmediate : (fn) => setTimeout(fn, 0);
        sched(() => {
          let n;
          try { n = fs.readSync(fd, buffer, offset, length, position); }
          catch (e) { cb(e); return; }
          cb(null, n, buffer);
        });
      };
    }
    if (typeof fs.write !== 'function' && typeof fs.writeSync === 'function') {
      const fsWriteQueue = [];
      let fsWriteHead = 0;
      let fsWriteScheduled = false;
      const schedWrite = typeof setImmediate === 'function' ? setImmediate : (fn) => setTimeout(fn, 0);
      const drainFsWriteQueue = () => {
        fsWriteScheduled = false;
        let processed = 0;
        try {
          while (fsWriteHead < fsWriteQueue.length && processed < 128) {
            const job = fsWriteQueue[fsWriteHead];
            fsWriteQueue[fsWriteHead++] = undefined;
            processed++;
            let n;
            let err = null;
            try {
              n = fs.writeSync(...job.callArgs);
            } catch (e) {
              err = e;
            }
            if (err !== null) job.cb(err);
            else job.cb(null, n, job.data);
          }
        } finally {
          if (fsWriteHead >= fsWriteQueue.length) {
            fsWriteQueue.length = 0;
            fsWriteHead = 0;
          } else {
            if (fsWriteHead >= 256 && (fsWriteHead << 1) >= fsWriteQueue.length) {
              fsWriteQueue.splice(0, fsWriteHead);
              fsWriteHead = 0;
            }
            if (!fsWriteScheduled) {
              fsWriteScheduled = true;
              schedWrite(drainFsWriteQueue);
            }
          }
        }
      };
      fs.write = function write(fd, data, ...rest) {
        const cb = typeof rest[rest.length - 1] === 'function' ? rest.pop() : null;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        if (typeof data !== 'string' && !ArrayBuffer.isView(data)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, DataView, or string.', TypeError);
        }
        let callArgs;
        if (typeof data === 'string') {
          const pos = rest[0] === -1 ? null : rest[0];
          callArgs = [fd, data, pos, rest[1]];
        } else {
          const norm = normalizeFsWriteBufferArgs(data, rest[0], rest[1], rest[2]);
          callArgs = [fd, data, norm.offset, norm.length, norm.position];
        }
        fsWriteQueue.push({ callArgs, data, cb });
        if (!fsWriteScheduled) {
          fsWriteScheduled = true;
          schedWrite(drainFsWriteQueue);
        }
      };
    }
    if (typeof fs.fstat !== 'function' && typeof fs.fstatSync === 'function') {
      fs.fstat = function fstat(fd, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof fd !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(fd) || fd < 0 || fd > 2147483647) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
        }
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        queueMicrotask(() => {
          let st;
          try { st = fs.fstatSync(fd, opts); }
          catch (e) { cb(e); return; }
          cb(null, st);
        });
      };
    }
    if (typeof fs.ftruncate !== 'function' && typeof fs.ftruncateSync === 'function') {
      fs.ftruncate = function ftruncate(fd, lenOrCb, maybeCb) {
        const cb = typeof lenOrCb === 'function' ? lenOrCb : maybeCb;
        const len = typeof lenOrCb === 'function' ? 0 : lenOrCb;
        if (typeof fd !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fd === null ? ' Received null' : (fd === undefined ? ' Received undefined' : (typeof fd === 'string' ? ` Received type string ('${fd}')` : (typeof fd === 'boolean' ? ` Received type boolean (${fd})` : (Array.isArray(fd) ? ' Received an instance of Array' : ` Received an instance of ${(fd.constructor && fd.constructor.name) || 'Object'}`))))}`, TypeError);
        }
        if (!Number.isInteger(fd)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
        if (fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
        if (len !== undefined) {
          if (typeof len !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "len" argument must be of type number.${len === null ? ' Received null' : (typeof len === 'string' ? ` Received type string ('${len}')` : (typeof len === 'boolean' ? ` Received type boolean (${len})` : (Array.isArray(len) ? ' Received an instance of Array' : ` Received an instance of ${(len.constructor && len.constructor.name) || 'Object'}`)))}`, TypeError);
          }
          if (!Number.isInteger(len)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "len" is out of range. It must be an integer. Received ${len}`, RangeError);
        }
        queueMicrotask(() => { try { fs.ftruncateSync(fd, len); if (typeof cb === 'function') cb(null); } catch (e) { if (typeof cb === 'function') cb(e); } });
      };
    }
    if (typeof fs.fsync !== 'function' && typeof fs.fsyncSync === 'function') {
      fs.fsync = function fsync(fd, cb) {
        queueMicrotask(() => { try { fs.fsyncSync(fd); if (typeof cb === 'function') cb(null); } catch (e) { if (typeof cb === 'function') cb(e); } });
      };
    }
  }

  if (builtins.fs && Readable && Writable) {
    const fsMod = builtins.fs;
    function normalizeFsPath(p) {
      let resolved;
      if (typeof p === 'string') resolved = p;
      else if (Buffer.isBuffer(p)) resolved = p.toString('utf8');
      else if (p && typeof p === 'object' && p.href && p.protocol === 'file:') {
        if (/%00|\0/.test(p.pathname || p.href)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
        }
        resolved = builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(p) : decodeURIComponent(p.pathname);
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of Buffer or URL.', TypeError);
      }
      if (resolved.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'path\' must be a string, Uint8Array, or URL without null bytes.', TypeError);
      }
      return resolved;
    }

    function copyFsStreamOpts(options) {
      let out;
      if (options === undefined || options === null || typeof options === 'function') out = {};
      else if (typeof options === 'string') out = { encoding: options };
      else if (typeof options !== 'object' || Array.isArray(options)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type string or an instance of Object.', TypeError);
      } else {
        out = {};
        for (const k in options) out[k] = options[k];
      }
      if (out.encoding !== undefined && out.encoding !== null) {
        if (typeof out.encoding !== 'string' || (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(out.encoding))) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${out.encoding}'`, TypeError);
        }
      }
      return out;
    }

    function validateFsStartEnd(start, end) {
      if (start !== undefined) {
        if (typeof start !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "start" argument must be of type number.', TypeError);
        if (!Number.isInteger(start) || start < 0 || start > Number.MAX_SAFE_INTEGER) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "start" is out of range. It must be >= 0 and <= 9007199254740991. Received ${start}`, RangeError);
        }
      }
      if (end !== undefined && end !== Infinity) {
        if (typeof end !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "end" argument must be of type number.', TypeError);
        if (!Number.isInteger(end) || end < 0 || end > Number.MAX_SAFE_INTEGER) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "end" is out of range. It must be >= 0 and <= 9007199254740991. Received ${end}`, RangeError);
        }
        if (start !== undefined && start > end) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "start" is out of range. It must be <= "end" (here: ${end}). Received ${start}`, RangeError);
        }
      }
    }

    function fmtFsRecv(val) {
      if (val === undefined) return ' Received undefined';
      if (val === null) return ' Received null';
      if (typeof val === 'string') return ` Received type string ('${val}')`;
      if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${typeof val === 'bigint' ? `${val}n` : val})`;
      if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
      if (typeof val === 'function') return ` Received function ${val.name}`;
      if (Array.isArray(val)) return ' Received an instance of Array';
      return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
    }

    function ReadStream(filePath, options) {
      if (!(this instanceof ReadStream)) return new ReadStream(filePath, options);
      const _rsAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
      const _rsAlsSnap = (_rsAls && typeof _rsAls._hasActiveContext === 'function' && _rsAls._hasActiveContext()) ? _rsAls.snapshot() : null;
      if (_rsAlsSnap) {
        const _origRsEmit = this.emit;
        this.emit = function emit(...args) { return _rsAlsSnap.call(this, _origRsEmit, ...args); };
      }
      const opts = copyFsStreamOpts(options);
      if (opts.highWaterMark === undefined) opts.highWaterMark = 64 * 1024;
      validateFsStartEnd(opts.start, opts.end);
      if (opts.autoClose === undefined) opts.autoClose = true;
      if (opts.emitClose === undefined) opts.emitClose = true;
      const customFs = opts.fs || null;
      const rawFd = opts.fd;
      let handleObj = null;
      let fdNum = null;
      if (rawFd !== undefined && rawFd !== null) {
        if (typeof rawFd === 'number') {
          fdNum = rawFd;
        } else if (typeof rawFd === 'object' && typeof rawFd.fd === 'number') {
          handleObj = rawFd;
          fdNum = rawFd.fd;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number or FileHandle.', TypeError);
        }
      }
      if (opts.encoding !== undefined && opts.encoding !== null) {
        if (typeof opts.encoding !== 'string' || !Buffer.isEncoding(opts.encoding)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${opts.encoding}'`, TypeError);
        }
      }
      if (customFs) {
        if (handleObj) {
          throw nodeErr('ERR_METHOD_NOT_IMPLEMENTED', 'The FileHandle with fs method is not implemented', Error);
        }
        if (typeof customFs !== 'object') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs" property must be of type object.${fmtFsRecv(customFs)}`, TypeError);
        if (fdNum === null && typeof customFs.open !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs.open" property must be of type function.${fmtFsRecv(customFs.open)}`, TypeError);
        if (customFs.close !== undefined && typeof customFs.close !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs.close" property must be of type function.${fmtFsRecv(customFs.close)}`, TypeError);
        if (typeof customFs.read !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs.read" property must be of type function.${fmtFsRecv(customFs.read)}`, TypeError);
      }
      this.path = fdNum !== null && (filePath === null || filePath === undefined) ? undefined : normalizeFsPath(filePath);
      this.fd = fdNum;
      this._handle = handleObj;
      this.flags = opts.flags === undefined ? 'r' : opts.flags;
      this.mode = opts.mode === undefined ? 0o666 : opts.mode;
      this.start = opts.start;
      this.end = opts.end === undefined ? Infinity : opts.end;
      this.autoClose = Boolean(opts.autoClose);
      this.pos = this.start;
      this.bytesRead = 0;
      this._fs = customFs;
      this._closing = false;
      this._constructCb = null;
      Readable.call(this, {
        highWaterMark: opts.highWaterMark,
        encoding: opts.encoding,
        autoDestroy: this.autoClose,
        emitClose: opts.emitClose,
        signal: opts.signal,
      });
      if (handleObj && typeof handleObj.on === 'function') {
        let handleReleased = false;
        const releaseHandle = () => {
          if (handleReleased) return;
          handleReleased = true;
          if (typeof handleObj._activeOps === 'number' && handleObj._activeOps > 0) {
            handleObj._activeOps--;
          }
        };
        if (typeof handleObj._activeOps === 'number') {
          handleObj._activeOps++;
        } else {
          handleObj._activeOps = 1;
        }
        this.once('close', releaseHandle);
        handleObj.once('close', () => {
          releaseHandle();
          this.fd = null;
          if (!this.destroyed) this.destroy();
        });
      }
    }
    Object.setPrototypeOf(ReadStream.prototype, Readable.prototype);
    Object.setPrototypeOf(ReadStream, Readable);
    Object.defineProperty(ReadStream.prototype, 'pending', {
      configurable: true,
      get() { return this.fd === null; },
    });
    ReadStream.prototype.open = function open() {
      const openFn = (this._fs && this._fs.open) || fsMod.open;
      openFn(this.path, this.flags, this.mode, (err, fd) => {
        if (!err && typeof fd === 'number') {
          this.fd = fd;
          this.emit('open', fd);
          if (this.destroyed) {
            if (!this._closing && this.fd === fd) {
              this._closing = true;
              const closeFn = (this._fs && this._fs.close) || fsMod.close;
              try { closeFn(fd, () => { this.fd = null; }); } catch { this.fd = null; }
            }
            if (this._constructCb) { const cb = this._constructCb; this._constructCb = null; cb(); }
            return;
          }
        } else if (this.destroyed) {
          if (this._constructCb) { const cb = this._constructCb; this._constructCb = null; cb(); }
          return;
        }
        if (err) {
          if (this._constructCb) {
            const cb = this._constructCb;
            this._constructCb = null;
            cb(err);
          } else {
            this.destroy(err);
          }
          return;
        }
        this.emit('ready');
        if (this._constructCb) {
          const cb = this._constructCb;
          this._constructCb = null;
          cb();
        }
      });
    };
    ReadStream.prototype._construct = function _construct(cb) {
      if (typeof this.fd === 'number') {
        process.nextTick(() => {
          if (!this.destroyed) this.emit('ready');
          cb();
        });
        return;
      }
      if (this._handle) {
        cb();
        return;
      }
      if (this.open !== ReadStream.prototype.open) {
        let settled = false;
        const onOpen = () => {
          if (settled) return;
          settled = true;
          this.removeListener('error', onErr);
          cb();
        };
        const onErr = () => {
          if (settled) return;
          settled = true;
          this.removeListener('open', onOpen);
          cb();
        };
        this.once('open', onOpen);
        this.once('error', onErr);
        this.open();
        return;
      }
      this._constructCb = cb;
      this.open();
    };
    const origFsReadForStream = fsMod.read;
    const origFsCloseForStream = fsMod.close;
    const fsReadScratchPool = [];
    ReadStream.prototype._read = function _read(n) {
      if (typeof this.fd !== 'number') {
        this.once('open', () => this._read(n));
        return;
      }
      if (this.destroyed) return;
      let toRead = Math.min(this.readableHighWaterMark || 65536, n || 65536);
      if (this.end !== Infinity) {
        const curPos = this.pos === undefined ? this.bytesRead : this.pos;
        toRead = Math.min(this.end - curPos + 1, toRead);
      }
      if (toRead <= 0) {
        this.push(null);
        return;
      }
      const readFn = (this._fs && this._fs.read) || fsMod.read;
      const useScratch = !this._handle && !this._fs && readFn === fsMod.read && toRead <= 65536;
      const buf = useScratch
        ? (fsReadScratchPool.length > 0 ? fsReadScratchPool.pop() : Buffer.allocUnsafe(65536))
        : Buffer.from(new ArrayBuffer(toRead), 0, toRead);
      const posArg = this.pos === undefined ? null : this.pos;
      this._reading = true;
      const onReadDone = (err, bytesRead, outBuf) => {
        this._reading = false;
        const releaseScratch = () => {
          if (useScratch && fsReadScratchPool.length < 16) fsReadScratchPool.push(buf);
        };
        if (this._pendingDestroy) {
          releaseScratch();
          const pd = this._pendingDestroy;
          this._pendingDestroy = null;
          pd();
          return;
        }
        if (err) {
          releaseScratch();
          if (this.autoClose) this.destroy(err);
          else this.emit('error', err);
          return;
        }
        if (bytesRead > 0) {
          this.bytesRead += bytesRead;
          if (this.pos !== undefined) this.pos += bytesRead;
          const b = outBuf || buf;
          let slice;
          if (useScratch) {
            if (bytesRead === b.length) {
              slice = b;
            } else {
              slice = Buffer.allocUnsafe(bytesRead);
              b.copy(slice, 0, 0, bytesRead);
              releaseScratch();
            }
          } else {
            slice = bytesRead === b.length ? b : Buffer.from(b.subarray(0, bytesRead));
          }
          this.push(slice);
        } else {
          releaseScratch();
          this.push(null);
        }
      };
      if (this._handle && typeof this._handle.read === 'function') {
        this._handle.read(buf, 0, toRead, posArg).then(
          (res) => onReadDone(null, res ? res.bytesRead : 0, res ? res.buffer : buf),
          (err) => onReadDone(err)
        );
        return;
      }
      if (useScratch && readFn === origFsReadForStream && typeof fsMod.readSync === 'function') {
        const fd = this.fd;
        setImmediate(() => {
          let bytesRead;
          try { bytesRead = fsMod.readSync(fd, buf, 0, toRead, posArg); }
          catch (e) { onReadDone(e, 0, buf); return; }
          onReadDone(null, bytesRead, buf);
        });
        return;
      }
      readFn(this.fd, buf, 0, toRead, posArg, onReadDone);
    };
    ReadStream.prototype._destroy = function _destroy(err, cb) {
      const doClose = () => {
        if (this.autoClose && typeof this.fd === 'number' && !this._closing) {
          this._closing = true;
          const fd = this.fd;
          if (this._handle && typeof this._handle.close === 'function') {
            this._handle.close().then(
              () => { this.fd = null; cb(err); },
              (closeErr) => { this.fd = null; cb(err || closeErr); }
            );
            return;
          }
          const closeFn = (this._fs && this._fs.close) || fsMod.close;
          if (!this._fs && closeFn === origFsCloseForStream && typeof fsMod.closeSync === 'function') {
            setImmediate(() => {
              let closeErr = null;
              try { fsMod.closeSync(fd); } catch (e) { closeErr = e; }
              this.fd = null;
              cb(err || closeErr);
            });
            return;
          }
          closeFn(fd, (closeErr) => {
            this.fd = null;
            cb(err || closeErr);
          });
        } else {
          this.fd = null;
          cb(err);
        }
      };
      if (this._reading) {
        this._pendingDestroy = doClose;
        return;
      }
      doClose();
    };
    ReadStream.prototype.close = function close(cb) {
      const premature = !this.readableEnded && !this.closed;
      if (typeof cb === 'function') {
        if (this.closed) {
          process.nextTick(cb);
        } else {
          this.once('close', () => {
            if (this.errored) cb(this.errored);
            else if (premature && !this.readableEnded) cb(nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close'));
            else cb();
          });
        }
      }
      this.destroy();
    };

    function WriteStream(filePath, options) {
      if (!(this instanceof WriteStream)) return new WriteStream(filePath, options);
      const _wsAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
      const _wsAlsSnap = (_wsAls && typeof _wsAls._hasActiveContext === 'function' && _wsAls._hasActiveContext()) ? _wsAls.snapshot() : null;
      if (_wsAlsSnap) {
        const _origWsEmit = this.emit;
        this.emit = function emit(...args) { return _wsAlsSnap.call(this, _origWsEmit, ...args); };
      }
      const opts = copyFsStreamOpts(options);
      if (opts.highWaterMark === undefined) opts.highWaterMark = 16 * 1024;
      validateFsStartEnd(opts.start, undefined);
      if (opts.autoClose === undefined) opts.autoClose = true;
      if (opts.emitClose === undefined) opts.emitClose = true;
      const customFs = opts.fs || null;
      const rawFd = opts.fd;
      let handleObj = null;
      let fdNum = null;
      if (rawFd !== undefined && rawFd !== null) {
        if (typeof rawFd === 'number') {
          fdNum = rawFd;
        } else if (typeof rawFd === 'object' && typeof rawFd.fd === 'number') {
          handleObj = rawFd;
          fdNum = rawFd.fd;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number or FileHandle.', TypeError);
        }
      }
      if (opts.encoding !== undefined && opts.encoding !== null) {
        if (typeof opts.encoding !== 'string' || !Buffer.isEncoding(opts.encoding)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${opts.encoding}'`, TypeError);
        }
      }
      if (customFs) {
        if (typeof customFs !== 'object') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs" property must be of type object.${fmtFsRecv(customFs)}`, TypeError);
        if (fdNum === null && typeof customFs.open !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs.open" property must be of type function.${fmtFsRecv(customFs.open)}`, TypeError);
        if (customFs.close !== undefined && typeof customFs.close !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs.close" property must be of type function.${fmtFsRecv(customFs.close)}`, TypeError);
        if (typeof customFs.write !== 'function' && typeof customFs.writev !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs.write" property must be of type function.${fmtFsRecv(customFs.write)}`, TypeError);
        if (customFs.writev !== undefined && typeof customFs.writev !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.fs.writev" property must be of type function.${fmtFsRecv(customFs.writev)}`, TypeError);
      }
      this.path = fdNum !== null && (filePath === null || filePath === undefined) ? undefined : normalizeFsPath(filePath);
      this.fd = fdNum;
      this._handle = handleObj;
      this.flags = opts.flags === undefined ? 'w' : opts.flags;
      this.mode = opts.mode === undefined ? 0o666 : opts.mode;
      this.start = opts.start;
      this.autoClose = Boolean(opts.autoClose);
      this.pos = this.start;
      this.bytesWritten = 0;
      if (opts.flush !== undefined && opts.flush !== null && typeof opts.flush !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.flush" property must be of type boolean.', TypeError);
      }
      this._flush = Boolean(opts.flush);
      this._fs = customFs;
      this._closing = false;
      this._constructCb = null;
      Writable.call(this, {
        highWaterMark: opts.highWaterMark,
        defaultEncoding: opts.encoding || 'utf8',
        autoDestroy: this.autoClose,
        emitClose: opts.emitClose,
        signal: opts.signal,
      });
    }
    Object.setPrototypeOf(WriteStream.prototype, Writable.prototype);
    Object.setPrototypeOf(WriteStream, Writable);
    Object.defineProperty(WriteStream.prototype, 'pending', {
      configurable: true,
      get() { return this.fd === null; },
    });
    WriteStream.prototype.open = function open() {
      const openFn = (this._fs && this._fs.open) || fsMod.open;
      openFn(this.path, this.flags, this.mode, (err, fd) => {
        if (!err && typeof fd === 'number') {
          this.fd = fd;
          this.emit('open', fd);
          if (this.destroyed) {
            if (!this._closing && this.fd === fd) {
              this._closing = true;
              const closeFn = (this._fs && this._fs.close) || fsMod.close;
              try { closeFn(fd, () => { this.fd = null; }); } catch { this.fd = null; }
            }
            if (this._constructCb) { const cb = this._constructCb; this._constructCb = null; cb(); }
            return;
          }
        } else if (this.destroyed) {
          if (this._constructCb) { const cb = this._constructCb; this._constructCb = null; cb(); }
          return;
        }
        if (err) {
          if (this._constructCb) {
            const cb = this._constructCb;
            this._constructCb = null;
            cb(err);
          } else {
            this.destroy(err);
          }
          return;
        }
        this.emit('ready');
        if (this._constructCb) {
          const cb = this._constructCb;
          this._constructCb = null;
          cb();
        }
      });
    };
    WriteStream.prototype._construct = function _construct(cb) {
      if (typeof this.fd === 'number') {
        process.nextTick(() => {
          if (!this.destroyed) this.emit('ready');
          cb();
        });
        return;
      }
      if (this.open !== WriteStream.prototype.open) {
        let settled = false;
        const onOpen = () => {
          if (settled) return;
          settled = true;
          this.removeListener('error', onErr);
          cb();
        };
        const onErr = () => {
          if (settled) return;
          settled = true;
          this.removeListener('open', onOpen);
          cb();
        };
        this.once('open', onOpen);
        this.once('error', onErr);
        this.open();
        return;
      }
      this._constructCb = cb;
      this.open();
    };
    WriteStream.prototype._write = function _write(data, _encoding, cb) {
      if (this.destroyed) {
        cb(nodeErr('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed'));
        return;
      }
      if (typeof this.fd !== 'number') {
        this.once('open', () => this._write(data, _encoding, cb));
        return;
      }
      const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
      if (this._handle && typeof this._handle.write === 'function') {
        const posArg = this.pos === undefined ? null : this.pos;
        this._handle.write(buf, 0, buf.length, posArg).then(
          (res) => {
            const bw = res && typeof res.bytesWritten === 'number' ? res.bytesWritten : buf.length;
            this.bytesWritten += bw;
            if (this.pos !== undefined) this.pos += bw;
            cb();
          },
          (err) => cb(err)
        );
        return;
      }
      const writeFn = (this._fs && this._fs.write) || fsMod.write;
      const attemptWrite = (offset) => {
        if (this.destroyed) {
          cb(nodeErr('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed'));
          return;
        }
        const posArg = this.pos === undefined ? null : this.pos;
        writeFn(this.fd, buf, offset, buf.length - offset, posArg, (err, bytesWritten) => {
          if (err) {
            if (err.code === 'EAGAIN' && !this.destroyed) {
              attemptWrite(offset);
              return;
            }
            cb(err);
            return;
          }
          const bw = typeof bytesWritten === 'number' ? bytesWritten : (buf.length - offset);
          this.bytesWritten += bw;
          if (this.pos !== undefined) this.pos += bw;
          if (offset + bw < buf.length && bw > 0) {
            attemptWrite(offset + bw);
            return;
          }
          cb();
        });
      };
      attemptWrite(0);
    };
    WriteStream.prototype._writev = function _writev(chunks, cb) {
      if (typeof this.fd !== 'number') {
        this.once('open', () => this._writev(chunks, cb));
        return;
      }
      const bufs = chunks.map(c => Buffer.isBuffer(c.chunk) ? c.chunk : Buffer.from(c.chunk, c.encoding));
      if (this._handle && typeof this._handle.writev === 'function') {
        const posArg = this.pos === undefined ? null : this.pos;
        this._handle.writev(bufs, posArg).then(
          (res) => {
            const bw = res && typeof res.bytesWritten === 'number' ? res.bytesWritten : 0;
            this.bytesWritten += bw;
            if (this.pos !== undefined) this.pos += bw;
            cb();
          },
          (err) => cb(err)
        );
        return;
      }
      if (this._fs && typeof this._fs.writev === 'function') {
        const posArg = this.pos === undefined ? null : this.pos;
        this._fs.writev(this.fd, bufs, posArg, (err, bytesWritten) => {
          if (err) { cb(err); return; }
          this.bytesWritten += bytesWritten;
          if (this.pos !== undefined) this.pos += bytesWritten;
          cb();
        });
        return;
      }
      const merged = Buffer.concat(bufs);
      this._write(merged, 'buffer', cb);
    };
    WriteStream.prototype._destroy = function _destroy(err, cb) {
      const doClose = (flushErr) => {
        const finalErr = err || flushErr;
        if (this.autoClose && typeof this.fd === 'number' && !this._closing) {
          this._closing = true;
          const fd = this.fd;
          if (this._handle && typeof this._handle.close === 'function') {
            this._handle.close().then(
              () => { this.fd = null; cb(finalErr); },
              (closeErr) => { this.fd = null; cb(finalErr || closeErr); }
            );
            return;
          }
          const closeFn = (this._fs && this._fs.close) || fsMod.close;
          closeFn(fd, (closeErr) => {
            this.fd = null;
            cb(finalErr || closeErr);
          });
        } else {
          this.fd = null;
          cb(finalErr);
        }
      };
      if (this._flush && !this._flushed && typeof this.fd === 'number' && !err) {
        this._flushed = true;
        const fsyncFn = (this._fs && this._fs.fsync) || fsMod.fsync;
        if (typeof fsyncFn === 'function') {
          fsyncFn(this.fd, (fsyncErr) => doClose(fsyncErr));
          return;
        }
      }
      doClose(null);
    };
    WriteStream.prototype._final = function _final(cb) {
      if (this._flush && !this._flushed && typeof this.fd === 'number') {
        this._flushed = true;
        const fsyncFn = (this._fs && this._fs.fsync) || fsMod.fsync;
        if (typeof fsyncFn === 'function') {
          fsyncFn(this.fd, cb);
          return;
        }
      }
      cb();
    };
    WriteStream.prototype.close = function close(cb) {
      if (typeof cb === 'function') {
        if (this.closed) process.nextTick(cb);
        else this.once('close', () => cb());
      }
      this.destroy();
    };

    fsMod.ReadStream = ReadStream;
    fsMod.FileReadStream = ReadStream;
    fsMod.WriteStream = WriteStream;
    fsMod.FileWriteStream = WriteStream;
    fsMod.createReadStream = function createReadStream(p, opts) { return new ReadStream(p, opts); };
    fsMod.createWriteStream = function createWriteStream(p, opts) { return new WriteStream(p, opts); };

    if (fsMod.promises && typeof fsMod.promises.open === 'function') {
      const origPromisesOpen = fsMod.promises.open;
      fsMod.promises.open = async function open(filePath, flags, mode) {
        const handle = await origPromisesOpen.call(this, filePath, flags, mode);
        if (handle && typeof handle === 'object') {
          if (typeof handle.on !== 'function') {
            const ee = new EventEmitter();
            const _arr18 = ['on', 'once', 'off', 'addListener', 'removeListener', 'removeAllListeners', 'emit', 'listeners', 'listenerCount', 'prependListener', 'prependOnceListener'];
            for (let _i18 = 0; _i18 < _arr18.length; _i18++) {
              const m = _arr18[_i18];
              handle[m] = ee[m].bind(ee);
            }
          }
          if (typeof handle.close === 'function' && !handle.__home_close_wrapped) {
            const origClose = handle.close.bind(handle);
            handle.__home_close_wrapped = true;
            const resolvedOpenPath = (filePath && typeof filePath === 'object' && filePath.protocol === 'file:')
              ? (builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(filePath) : filePath.pathname)
              : (Buffer.isBuffer(filePath) ? filePath.toString('utf8') : String(filePath));
            handle[kFileHandleBrand] = true;
            handle._nativeFd = handle.fd;
            handle._path = resolvedOpenPath;
            handle._closed = false;
            handle._activeOps = 0;
            handle._detachForTransfer = function _detachForTransfer() {
              const curFd = handle._nativeFd;
              const p = handle._path;
              handle._closed = true;
              handle._homeClosed = true;
              handle._nativeFd = -1;
              try { handle.fd = -1; } catch {
                try { Object.defineProperty(handle, 'fd', { value: -1, writable: true, configurable: true }); } catch {}
              }
              return { fd: curFd, path: p };
            };
            const assertOpenHandle = (sc) => {
              if (handle._homeClosed || handle._closed || handle._nativeFd < 0 || handle.fd < 0) {
                const e = new Error(`EBADF: bad file descriptor, ${sc}`);
                e.code = 'EBADF';
                e.syscall = sc;
                e.errno = -9;
                throw e;
              }
            };
            const _arr19 = ['read', 'write', 'readFile', 'writeFile', 'stat', 'truncate', 'sync', 'datasync'];
            for (let _i19 = 0; _i19 < _arr19.length; _i19++) {
              const ioMethod = _arr19[_i19];
              if (typeof handle[ioMethod] === 'function') {
                const origIo = handle[ioMethod].bind(handle);
                handle[ioMethod] = async function(...args) {
                  assertOpenHandle(ioMethod);
                  return origIo(...args);
                };
              }
            }
            let closeEventEmitted = false;
            if (typeof handle.once === 'function') handle.once('close', () => { closeEventEmitted = true; });
            handle.close = async function close() {
              if (handle._homeClosed) return;
              handle._homeClosed = true;
              let r;
              try {
                r = await origClose();
              } catch (err) {
                if (err && typeof err === 'object') {
                  if (!err.syscall) err.syscall = 'close';
                  if (!err.code) err.code = 'EBADF';
                }
                throw err;
              } finally {
                handle._closed = true;
                handle._nativeFd = -1;
                try { handle.fd = -1; } catch {
                  try { Object.defineProperty(handle, 'fd', { value: -1, writable: true, configurable: true }); } catch {}
                }
              }
              if (!closeEventEmitted && typeof handle.emit === 'function') {
                closeEventEmitted = true;
                handle.emit('close');
              }
              return r;
            };
            if (typeof Symbol.asyncDispose === 'symbol' && typeof handle[Symbol.asyncDispose] !== 'function') {
              handle[Symbol.asyncDispose] = async function() { await handle.close(); };
            }
            if (typeof handle.chmod !== 'function') {
              handle.chmod = async function chmod(m) {
                assertOpenHandle('fchmod');
                if (typeof fsMod.chmodSync === 'function') fsMod.chmodSync(resolvedOpenPath, m);
                else if (typeof fsMod.fchmodSync === 'function') fsMod.fchmodSync(handle.fd, m);
              };
            }
            handle.readFile = async function readFile(options) {
              assertOpenHandle('read');
              const enc = typeof options === 'string' ? options : (options && typeof options === 'object' ? options.encoding : null);
              if (enc !== undefined && enc !== null && enc !== 'buffer') {
                if (typeof enc !== 'string' || !Buffer.isEncoding(enc)) {
                  throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${enc}'`, TypeError);
                }
              }
              const signal = options && typeof options === 'object' ? options.signal : null;
              const checkAbort = () => {
                if (signal && signal.aborted) {
                  const err = new Error('The operation was aborted');
                  err.name = 'AbortError';
                  err.code = 'ABORT_ERR';
                  if (signal.reason !== undefined) err.cause = signal.reason;
                  throw err;
                }
              };
              checkAbort();
              if (signal) {
                await new Promise((r) => (typeof setImmediate === 'function' ? setImmediate(r) : setTimeout(r, 0)));
                checkAbort();
              }
              const chunks = [];
              let total = 0;
              const bufSize = 16384;
              while (true) {
                checkAbort();
                const chunk = Buffer.alloc(bufSize);
                const n = fsMod.readSync(handle.fd, chunk, 0, bufSize, null);
                if (!n || n <= 0) break;
                chunks.push(n === bufSize ? chunk : Buffer.from(chunk.subarray(0, n)));
                total += n;
              }
              const out = Buffer.concat(chunks, total);
              return (enc && enc !== 'buffer') ? out.toString(enc) : out;
            };
            if (typeof handle.writeFile !== 'function') {
              handle.writeFile = async function writeFile(data, options) {
                assertOpenHandle('write');
                const signal = options && typeof options === 'object' ? options.signal : null;
                const checkAbort = () => {
                  if (signal && signal.aborted) {
                    const err = new Error('The operation was aborted');
                    err.name = 'AbortError';
                    err.code = 'ABORT_ERR';
                    throw err;
                  }
                };
                checkAbort();
                const enc = typeof options === 'string' ? options : (options && typeof options === 'object' && options.encoding ? options.encoding : 'utf8');
                const writeBuf = (chunk) => {
                  checkAbort();
                  const b = typeof chunk === 'string'
                    ? Buffer.from(chunk, enc)
                    : (Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : null));
                  if (!b) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
                  let written = 0;
                  while (written < b.byteLength) {
                    checkAbort();
                    const n = fsMod.writeSync(handle.fd, b, written, b.byteLength - written, null);
                    if (!n || n <= 0) break;
                    written += n;
                  }
                };
                if (typeof data === 'string' || ArrayBuffer.isView(data)) {
                  // Yield a tick for large buffers so nextTick aborts can trigger
                  if (data.length > 65536 && signal) {
                    await new Promise(r => queueMicrotask(r));
                    checkAbort();
                  }
                  writeBuf(data);
                } else if (data && typeof data[Symbol.asyncIterator] === 'function') {
                  for await (const part of data) writeBuf(part);
                } else if (data && typeof data[Symbol.iterator] === 'function') {
                  for (const part of data) writeBuf(part);
                } else {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
                }
              };
            }
            if (typeof handle.appendFile !== 'function') {
              handle.appendFile = async function appendFile(data, options) {
                return handle.writeFile(data, options);
              };
            }
            if (typeof handle.readv !== 'function') {
              handle.readv = async function readv(buffers, position = null) {
                assertOpenHandle('readv');
                if (!Array.isArray(buffers)) {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
                }
                let totalRead = 0;
                let pos = (typeof position === 'number') ? position : null;
                for (const buf of buffers) {
                  if (!ArrayBuffer.isView(buf)) {
                    throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must contain ArrayBufferView instances.', TypeError);
                  }
                  if (buf.byteLength === 0) continue;
                  const n = fsMod.readSync(handle.fd, buf, 0, buf.byteLength, pos);
                  totalRead += n;
                  if (pos !== null) pos += n;
                  if (n < buf.byteLength) break;
                }
                return { bytesRead: totalRead, buffers };
              };
            }
            if (typeof handle.writev !== 'function') {
              handle.writev = async function writev(buffers, position = null) {
                assertOpenHandle('writev');
                if (!Array.isArray(buffers)) {
                  throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
                }
                let totalWritten = 0;
                let pos = (typeof position === 'number') ? position : null;
                for (const buf of buffers) {
                  if (!ArrayBuffer.isView(buf)) {
                    throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must contain ArrayBufferView instances.', TypeError);
                  }
                  if (buf.byteLength === 0) continue;
                  const n = fsMod.writeSync(handle.fd, buf, 0, buf.byteLength, pos);
                  totalWritten += n;
                  if (pos !== null) pos += n;
                }
                return { bytesWritten: totalWritten, buffers };
              };
            }
            const _arr22 = [['stat', 'fstat'], ['read', 'read'], ['write', 'write'], ['truncate', 'ftruncate'], ['sync', 'fsync'], ['datasync', 'fdatasync'], ['chown', 'fchown'], ['utimes', 'futime']];
            for (let _i22 = 0; _i22 < _arr22.length; _i22++) {
              const mName = _arr22[_i22][0];
              const sc = _arr22[_i22][1];
              if (typeof handle[mName] === 'function') {
                const origFn = handle[mName].bind(handle);
                handle[mName] = async function(...args) {
                  assertOpenHandle(sc);
                  return origFn(...args);
                };
              }
            }
          }
          handle.createReadStream = function createReadStream(opts) {
            const o = copyFsStreamOpts(opts);
            o.fd = handle;
            return new ReadStream(null, o);
          };
          handle.createWriteStream = function createWriteStream(opts) {
            const o = copyFsStreamOpts(opts);
            o.fd = handle;
            return new WriteStream(null, o);
          };
          if (typeof handle.readLines !== 'function') {
            handle.readLines = function readLines(opts) {
              const rs = handle.createReadStream(opts);
              if (builtins.readline && typeof builtins.readline.createInterface === 'function') {
                return builtins.readline.createInterface({ input: rs, crlfDelay: Infinity });
              }
              return rs;
            };
          }
        }
        return handle;
      };
    }

    // 21b. fs.Dir, fs.Dirent, fs.opendir, fs.opendirSync, fs.promises.opendir
    const UV_DIRENT_TYPE_MAP = { 1: 'file', 2: 'dir', 3: 'symlink', 4: 'fifo', 5: 'socket', 6: 'char', 7: 'block' };
    const DirentCtor = fsMod.Dirent || class Dirent {
      constructor(name, parentPathOrType, typeOrPath) {
        this.name = name;
        if (typeof parentPathOrType === 'number') {
          this._type = UV_DIRENT_TYPE_MAP[parentPathOrType] || 'unknown';
          this.parentPath = typeOrPath;
          this.path = typeOrPath;
        } else {
          this.parentPath = parentPathOrType;
          this.path = parentPathOrType;
          this._type = typeof typeOrPath === 'number' ? (UV_DIRENT_TYPE_MAP[typeOrPath] || 'unknown') : typeOrPath;
        }
      }
      isFile() { return this._type === 'file'; }
      isDirectory() { return this._type === 'dir'; }
      isSymbolicLink() { return this._type === 'symlink'; }
      isBlockDevice() { return this._type === 'block'; }
      isCharacterDevice() { return this._type === 'char'; }
      isFIFO() { return this._type === 'fifo'; }
      isSocket() { return this._type === 'socket'; }
    };
    if (!fsMod.Dirent) fsMod.Dirent = DirentCtor;
    if (fsMod._NativeDirentProto) {
      Object.setPrototypeOf(fsMod._NativeDirentProto, fsMod.Dirent.prototype);
      delete fsMod._NativeDirentProto;
    }

    const nativeDirOpen = globalThis.__home_tool_dir_open;
    const nativeDirRead = globalThis.__home_tool_dir_read;
    const nativeDirClose = globalThis.__home_tool_dir_close;
    const decodeDirName = (hex, encoding) => {
      const buf = Buffer.from(hex, 'hex');
      if (encoding === 'buffer') return buf;
      return buf.toString(encoding || 'utf8');
    };
    const readNativeDirEntry = (st) => {
      if (typeof nativeDirRead === 'function' && st.handle > 0) {
        const raw = nativeDirRead(st.handle);
        if (!raw || raw.eof) return null;
        if (raw.error) {
          if (raw.error === 'ERR_DIR_CLOSED') throw nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed');
          const err = new Error(`${raw.error}: ${raw.syscall || 'readdir'} '${st.path}'`);
          err.code = raw.error;
          err.syscall = raw.syscall || 'readdir';
          err.path = st.path;
          if (raw.errno !== undefined) err.errno = raw.errno;
          throw err;
        }
        const name = decodeDirName(raw.nameHex, st.encoding);
        let kind = raw.kind;
        if (kind === 'unknown') {
          try {
            const full = st.path.endsWith('/') ? st.path + Buffer.from(raw.nameHex, 'hex').toString('utf8') : st.path + '/' + Buffer.from(raw.nameHex, 'hex').toString('utf8');
            const lst = fsMod.lstatSync(full);
            kind = lst.isDirectory() ? 'dir' : lst.isSymbolicLink() ? 'symlink' : lst.isFIFO() ? 'fifo' : lst.isSocket() ? 'socket' : lst.isBlockDevice() ? 'block' : lst.isCharacterDevice() ? 'char' : 'file';
          } catch { kind = 'file'; }
        }
        return new DirentCtor(name, st.path, kind);
      }
      if (!st.entries || st.index >= st.entries.length) return null;
      return st.entries[st.index++];
    };
    const closeNativeDir = (st) => {
      if (st.handle > 0 && typeof nativeDirClose === 'function') {
        const h = st.handle;
        st.handle = 0;
        nativeDirClose(h);
      }
    };

    const dirStateMap = new WeakMap();
    const enqueueDirOp = (st, runFn) => {
      st.activeAsync += 1;
      const done = () => {
        st.activeAsync -= 1;
        st.running = false;
        if (st.queue.length > 0) {
          const next = st.queue.shift();
          st.running = true;
          next();
        }
      };
      const invoke = () => {
        setImmediate(() => {
          try { runFn(); } finally { done(); }
        });
      };
      if (st.running) {
        st.queue.push(invoke);
      } else {
        st.running = true;
        invoke();
      }
    };
    class Dir {
      constructor(dirPath, handleOrEntries, encoding) {
        if (arguments.length === 0 || handleOrEntries === undefined) {
          throw nodeErr('ERR_MISSING_ARGS', 'The "handle" argument must be specified', TypeError);
        }
        if (typeof handleOrEntries === 'number') {
          dirStateMap.set(this, { path: dirPath, handle: handleOrEntries, encoding: encoding || 'utf8', entries: null, index: 0, closed: false, activeAsync: 0, running: false, queue: [] });
        } else {
          dirStateMap.set(this, { path: dirPath, handle: 0, encoding: encoding || 'utf8', entries: handleOrEntries, index: 0, closed: false, activeAsync: 0, running: false, queue: [] });
        }
      }
      get path() {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        return st.path;
      }
      readSync() {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        if (st.closed) throw nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed');
        if (st.activeAsync > 0) throw nodeErr('ERR_DIR_CONCURRENT_OPERATION', 'Cannot do synchronous work on directory with async operation in flight');
        return readNativeDirEntry(st);
      }
      read(cb) {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        const exec = (resolve, reject) => {
          if (st.closed) { reject(nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed')); return; }
          enqueueDirOp(st, () => {
            if (st.closed) { reject(nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed')); return; }
            try { resolve(readNativeDirEntry(st)); } catch (err) { reject(err); }
          });
        };
        if (cb !== undefined) {
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          exec((val) => cb(null, val), (err) => cb(err));
          return;
        }
        return new Promise(exec);
      }
      closeSync() {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        if (st.closed) throw nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed');
        if (st.activeAsync > 0) throw nodeErr('ERR_DIR_CONCURRENT_OPERATION', 'Cannot close directory with async operation in flight');
        st.closed = true;
        closeNativeDir(st);
      }
      close(cb) {
        const st = dirStateMap.get(this);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Dir', TypeError);
        const exec = (resolve, reject) => {
          if (st.closed) { reject(nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed')); return; }
          enqueueDirOp(st, () => {
            if (st.closed) { reject(nodeErr('ERR_DIR_CLOSED', 'Directory handle was closed')); return; }
            st.closed = true;
            closeNativeDir(st);
            resolve();
          });
        };
        if (cb !== undefined) {
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          exec(() => cb(null), (err) => cb(err));
          return;
        }
        return new Promise(exec);
      }
      async *[Symbol.asyncIterator]() {
        try {
          while (true) {
            const entry = await this.read();
            if (entry === null) break;
            yield entry;
          }
        } finally {
          const st = dirStateMap.get(this);
          if (st && !st.closed) await this.close();
        }
      }
    }
    if (typeof Symbol.dispose === 'symbol') Dir.prototype[Symbol.dispose] = function() { const st = dirStateMap.get(this); if (st && !st.closed) this.closeSync(); };
    if (typeof Symbol.asyncDispose === 'symbol') Dir.prototype[Symbol.asyncDispose] = async function() { const st = dirStateMap.get(this); if (st && !st.closed) await this.close(); };

    function openDirSyncImpl(dirPath, options) {
      const p = normalizeFsPath(dirPath);
      const opts = options && typeof options === 'object' ? options : (typeof options === 'string' ? { encoding: options } : {});
      if (options !== undefined && options !== null && typeof options !== 'object' && typeof options !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type string or an instance of Object.', TypeError);
      }
      if (opts.encoding !== undefined && opts.encoding !== null && opts.encoding !== 'buffer') {
        if (typeof opts.encoding !== 'string' || !Buffer.isEncoding(opts.encoding)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${opts.encoding}'`, TypeError);
        }
      }
      if (opts.recursive !== undefined && typeof opts.recursive !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.recursive" property must be of type boolean.', TypeError);
      }
      if (opts.bufferSize !== undefined) {
        if (typeof opts.bufferSize !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.bufferSize" property must be of type number.', TypeError);
        }
        if (!Number.isInteger(opts.bufferSize) || opts.bufferSize < 1 || opts.bufferSize > 0x7fffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.bufferSize" is out of range.', RangeError);
        }
      }
      const enc = opts.encoding || 'utf8';
      if (opts.recursive) {
        const stat = fsMod.statSync(p);
        if (!stat.isDirectory()) {
          const err = new Error(`ENOTDIR: not a directory, opendir '${p}'`);
          err.code = 'ENOTDIR';
          err.syscall = 'opendir';
          err.path = p;
          throw err;
        }
        const collected = [];
        const walk = (dir) => {
          const items = fsMod.readdirSync(dir, { withFileTypes: true });
          for (const it of items) {
            const rawName = typeof it === 'string' ? it : String(it.name);
            const full = dir.endsWith('/') ? dir + rawName : dir + '/' + rawName;
            let kind = 'file';
            if (typeof it === 'object' && typeof it.isDirectory === 'function') {
              kind = it.isDirectory() ? 'dir' : it.isSymbolicLink() ? 'symlink' : it.isFIFO && it.isFIFO() ? 'fifo' : it.isSocket && it.isSocket() ? 'socket' : it.isBlockDevice && it.isBlockDevice() ? 'block' : it.isCharacterDevice && it.isCharacterDevice() ? 'char' : 'file';
            } else {
              try {
                const lst = fsMod.lstatSync(full);
                kind = lst.isDirectory() ? 'dir' : lst.isSymbolicLink() ? 'symlink' : 'file';
              } catch {}
            }
            const nameVal = enc === 'buffer' ? Buffer.from(rawName, 'utf8') : (enc === 'utf8' || enc === 'utf-8' ? rawName : Buffer.from(rawName, 'utf8').toString(enc));
            collected.push(new DirentCtor(nameVal, dir, kind));
            if (kind === 'dir') {
              try { walk(full); } catch {}
            }
          }
        };
        walk(p);
        return new Dir(p, collected, enc);
      }
      if (typeof nativeDirOpen === 'function') {
        const opened = nativeDirOpen(p);
        if (!opened || opened.error) {
          const code = (opened && opened.error) || 'ENOENT';
          const descMap = {
            ENOTDIR: 'not a directory',
            ENOENT: 'no such file or directory',
            EACCES: 'permission denied',
            EPERM: 'operation not permitted',
            ELOOP: 'too many symbolic links encountered',
            EMFILE: 'too many open files',
          };
          const desc = descMap[code];
          const syscall = (opened && opened.syscall) || 'opendir';
          const err = new Error(desc ? `${code}: ${desc}, ${syscall} '${p}'` : `${code}: ${syscall} '${p}'`);
          err.code = code;
          err.syscall = syscall;
          err.path = p;
          if (opened && opened.errno !== undefined) err.errno = opened.errno;
          throw err;
        }
        return new Dir(p, opened.handle, enc);
      }
      let stat;
      try { stat = fsMod.statSync(p); } catch (e) { throw e; }
      if (!stat.isDirectory()) {
        const err = new Error(`ENOTDIR: not a directory, opendir '${p}'`);
        err.code = 'ENOTDIR';
        err.syscall = 'opendir';
        err.path = p;
        throw err;
      }
      const rawEntries = fsMod.readdirSync(p, { withFileTypes: true, encoding: opts.encoding || 'utf8' });
      const entries = rawEntries.map((ent) => {
        if (ent instanceof DirentCtor) {
          if (ent.parentPath === undefined) ent.parentPath = p;
          if (ent.path === undefined) ent.path = p;
          return ent;
        }
        const name = ent && typeof ent === 'object' ? ent.name : ent;
        const type = ent && typeof ent.isDirectory === 'function'
          ? (ent.isDirectory() ? 'dir' : ent.isSymbolicLink && ent.isSymbolicLink() ? 'symlink' : ent.isFIFO && ent.isFIFO() ? 'fifo' : ent.isSocket && ent.isSocket() ? 'socket' : ent.isBlockDevice && ent.isBlockDevice() ? 'block' : ent.isCharacterDevice && ent.isCharacterDevice() ? 'char' : 'file')
          : 'file';
        return new DirentCtor(name, p, type);
      });
      return new Dir(p, entries, opts.encoding || 'utf8');
    }

    fsMod.Dir = Dir;
    fsMod.opendirSync = openDirSyncImpl;
    fsMod.opendir = function opendir(dirPath, options, cb) {
      if (typeof options === 'function') { cb = options; options = undefined; }
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      const p = normalizeFsPath(dirPath);
      setImmediate(() => {
        let dir;
        try { dir = openDirSyncImpl(p, options); } catch (err) { cb(err); return; }
        cb(null, dir);
      });
    };
    if (fsMod.promises) {
      fsMod.promises.opendir = async function opendirPromise(dirPath, options) {
        return openDirSyncImpl(dirPath, options);
      };
    }

    // 21b2. fs.watch / FSWatcher: kqueue on Darwin (#433), stat polling on
    // Linux and Windows, where the native watch hooks are unsupported.
    const watchPlatform = globalThis.process ? globalThis.process.platform : '';
    const nativeWatchOpen = watchPlatform === 'darwin' ? globalThis.__home_tool_watch_open : undefined;
    const nativeWatchPoll = globalThis.__home_tool_watch_poll;
    const nativeWatchClose = globalThis.__home_tool_watch_close;
    const EventEmitterBase = (builtins.events && builtins.events.EventEmitter) || class {
      constructor() { this._l = new Map(); }
      on(e, fn) { if (!this._l.has(e)) this._l.set(e, []); this._l.get(e).push(fn); return this; }
      off(e, fn) { const a = this._l.get(e); if (a) this._l.set(e, a.filter(f => f !== fn)); return this; }
      emit(e, ...args) { const a = this._l.get(e); if (!a || !a.length) return false; for (const f of a.slice()) f.apply(this, args); return true; }
      removeAllListeners(e) { if (e) this._l.delete(e); else this._l.clear(); return this; }
    };
    function compileWatchIgnore(ignore) {
      if (ignore === undefined) return null;
      const isRe = (v) => v instanceof RegExp || (builtins.util && builtins.util.types && typeof builtins.util.types.isRegExp === 'function' && builtins.util.types.isRegExp(v));
      const compileOne = (item, propName) => {
        if (typeof item === 'string') {
          if (item.length === 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property '${propName}' cannot be an empty string.`, TypeError);
          }
          return (name) => {
            const pMod = builtins.path;
            if (pMod && typeof pMod.matchesGlob === 'function') {
              if (pMod.matchesGlob(name, item)) return true;
              if (!item.includes('/') && !item.includes('\\')) {
                const base = typeof pMod.basename === 'function' ? pMod.basename(name) : name.split(/[\\/]/).pop();
                if (base && pMod.matchesGlob(base, item)) return true;
              }
              return false;
            }
            return name === item;
          };
        }
        if (isRe(item)) {
          return (name) => {
            item.lastIndex = 0;
            return item.test(name);
          };
        }
        if (typeof item === 'function') {
          return (name) => Boolean(item(name));
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${propName}" property must be of type string, function, or an instance of RegExp.`, TypeError);
      };
      if (Array.isArray(ignore)) {
        const matchers = ignore.map((it, idx) => compileOne(it, `options.ignore[${idx}]`));
        return (name) => {
          for (let i = 0; i < matchers.length; i++) if (matchers[i](name)) return true;
          return false;
        };
      }
      return compileOne(ignore, 'options.ignore');
    }

    const activeFsWatchers = new Set();
    const notifyFsWatchers = (targetPath, eventType) => {
      if (activeFsWatchers.size === 0 || !targetPath) return;
      const pMod = builtins.path;
      const absTarget = pMod && typeof pMod.resolve === 'function' ? pMod.resolve(String(targetPath)) : String(targetPath);
      const sep = watchPlatform === 'win32' ? '\\' : '/';
      for (const w of activeFsWatchers) {
        if (w._closed) continue;
        const base = w._absPath;
        if (absTarget === base) {
          queueMicrotask(() => { if (!w._closed) w._report(eventType, w._baseName); });
        } else if (absTarget.startsWith(base + sep)) {
          const rel = absTarget.slice(base.length + 1);
          if (w._recursive || !rel.includes(sep)) {
            let effType = eventType;
            if (effType === 'change' && w._entries instanceof Map && !w._entries.has(rel)) {
              effType = 'rename';
              w._entries.set(rel, { mtimeMs: Date.now(), ctimeMs: Date.now(), size: 0, ino: 0, isDir: false });
            }
            queueMicrotask(() => { if (!w._closed) w._report(effType, rel); });
          }
        }
      }
    };
    const hookFsWatchMutator = (fnName, eventType, pathArgIdx = 0) => {
      if (typeof fsMod[fnName] !== 'function') return;
      const orig = fsMod[fnName];
      fsMod[fnName] = function() {
        const res = orig.apply(this, arguments);
        if (activeFsWatchers.size > 0 && arguments.length > pathArgIdx) {
          try {
            const pArg = arguments[pathArgIdx];
            if (typeof pArg === 'string' || Buffer.isBuffer(pArg) || (pArg && typeof pArg === 'object' && pArg.protocol === 'file:')) {
              const pStr = normalizeFsPath(pArg);
              if (fnName === 'openSync') {
                const fl = arguments[1];
                const isWrite = typeof fl === 'string' ? (fl.includes('w') || fl.includes('a') || fl.includes('+')) : (typeof fl === 'number' && (fl & 3) !== 0);
                if (isWrite) notifyFsWatchers(pStr, 'rename');
              } else {
                notifyFsWatchers(pStr, eventType);
              }
            }
          } catch {}
        }
        return res;
      };
    };
    hookFsWatchMutator('openSync', 'rename', 0);
    hookFsWatchMutator('unlinkSync', 'rename', 0);
    hookFsWatchMutator('writeFileSync', 'change', 0);
    hookFsWatchMutator('writeFile', 'change', 0);
    hookFsWatchMutator('renameSync', 'rename', 0);
    hookFsWatchMutator('renameSync', 'rename', 1);
    hookFsWatchMutator('mkdirSync', 'rename', 0);

    class FSWatcher extends EventEmitterBase {
      constructor(targetPath, opts) {
        super();
        this._path = targetPath;
        this._absPath = (builtins.path && typeof builtins.path.resolve === 'function') ? builtins.path.resolve(String(targetPath)) : String(targetPath);
        const maxWatchPathBytes = watchPlatform === 'linux' ? 4096 : (watchPlatform === 'darwin' ? 1024 : 98302);
        if (Buffer.byteLength(this._absPath, 'utf8') >= maxWatchPathBytes || Buffer.byteLength(String(targetPath), 'utf8') >= maxWatchPathBytes) {
          const err = new Error(`ENAMETOOLONG: name too long, watch '${targetPath}'`);
          err.code = 'ENAMETOOLONG';
          err.syscall = 'watch';
          err.path = targetPath;
          err.filename = targetPath;
          throw err;
        }
        this._encoding = (opts && opts.encoding) || 'utf8';
        this._persistent = !(opts && opts.persistent === false);
        this._recursive = Boolean(opts && opts.recursive);
        this._ignoreMatcher = opts && typeof opts._ignoreMatcher === 'function' ? opts._ignoreMatcher : null;
        this._closed = false;
        this._handle = 0;
        this._timer = null;
        const trimmedTarget = String(targetPath).replace(/[\\/]+$/, '') || String(targetPath);
        const baseName = trimmedTarget.split(watchPlatform === 'win32' ? /[\\/]/ : '/').pop() || trimmedTarget;
        this._baseName = baseName;
        // A directory watcher tracks entry stats (recursively if requested) so
        // additions, removals, and in-place file updates are all detected.
        this._entries = this._readEntries();
        if (typeof nativeWatchOpen === 'function' && !this._recursive) {
          const res = nativeWatchOpen(targetPath);
          if (!res || res.error) {
            const code = (res && res.error) || 'ENOENT';
            const err = new Error(`${code}: watch '${targetPath}'`);
            err.code = code;
            err.syscall = 'watch';
            err.path = targetPath;
            err.filename = targetPath;
            throw err;
          }
          this._handle = res.handle;
          this._timer = setInterval(() => {
            if (this._closed || !this._handle) return;
            const mask = nativeWatchPoll(this._handle);
            if (mask < 0) { this.close(); return; }
            if (mask === 0) {
              if (this._entries) this._reportEntries();
              return;
            }
            if ((mask & 1) !== 0 && !this._entries) this._report('rename', this._baseName);
            if (!this._reportEntries() && (mask & 2) !== 0) this._report('change', this._baseName);
          }, 25);
        } else {
          let last = this._stat();
          if (!last) {
            const err = new Error(`ENOENT: no such file or directory, watch '${targetPath}'`);
            err.code = 'ENOENT';
            err.syscall = 'watch';
            err.path = targetPath;
            err.filename = targetPath;
            throw err;
          }
          if (watchPlatform !== 'win32' && typeof last.mode === 'number' && (last.mode & 0o444) === 0) {
            const err = new Error(`EACCES: permission denied, watch '${targetPath}'`);
            err.code = 'EACCES';
            err.syscall = 'watch';
            err.path = targetPath;
            err.filename = targetPath;
            throw err;
          }
          const interval = Math.max(10, Number(opts && opts.interval) || 15);
          this._timer = setInterval(() => {
            if (this._closed) return;
            const now = this._stat();
            if (!now) {
              this._report('rename', this._baseName);
              this.close();
              return;
            }
            const inoChanged = Boolean(now.ino && last.ino && now.ino !== last.ino);
            const changed = now.mtimeMs !== last.mtimeMs || now.ctimeMs !== last.ctimeMs || now.size !== last.size;
            last = now;
            if (!this._reportEntries()) {
              if (inoChanged) this._report('rename', this._baseName);
              else if (changed) this._report('change', this._baseName);
            }
          }, interval);
        }
        if (!this._persistent && this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        activeFsWatchers.add(this);
        if (opts && opts.signal) {
          const onWatchAbort = () => {
            if (this._closed) return;
            if (typeof this.listenerCount === 'function' && this.listenerCount('error') > 0) {
              let reason = opts.signal.reason;
              if (!(reason instanceof Error)) {
                const ab = new Error('The operation was aborted.');
                ab.name = 'AbortError';
                ab.code = 'ABORT_ERR';
                if (reason !== undefined) ab.cause = reason;
                reason = ab;
              }
              this.emit('error', reason);
            }
            this.close();
          };
          if (opts.signal.aborted) {
            queueMicrotask(onWatchAbort);
          } else if (typeof opts.signal.addEventListener === 'function') {
            opts.signal.addEventListener('abort', onWatchAbort, { once: true });
          }
        }
      }
      _stat(p) {
        try { return fsMod.statSync(p === undefined ? this._path : p); } catch { return null; }
      }
      _readEntries() {
        const st = this._stat();
        if (!st || !st.isDirectory()) return null;
        const map = new Map();
        const sep = watchPlatform === 'win32' ? '\\' : '/';
        const walk = (absDir, relPrefix, depth) => {
          if (depth > 32 || map.size > 4096) return;
          let names;
          try { names = fsMod.readdirSync(absDir); } catch { return; }
          for (let i = 0; i < names.length; i++) {
            const name = names[i];
            const rel = relPrefix ? `${relPrefix}${sep}${name}` : name;
            const full = `${absDir}${sep}${name}`;
            let childSt = null;
            try { childSt = fsMod.lstatSync(full); } catch {}
            const isDir = Boolean(childSt && typeof childSt.isDirectory === 'function' && childSt.isDirectory());
            const isSymlink = Boolean(childSt && typeof childSt.isSymbolicLink === 'function' && childSt.isSymbolicLink());
            map.set(rel, {
              mtimeMs: childSt ? childSt.mtimeMs : 0,
              ctimeMs: childSt ? childSt.ctimeMs : 0,
              size: childSt ? childSt.size : 0,
              ino: childSt ? childSt.ino : 0,
              isDir,
            });
            if (this._recursive && isDir && !isSymlink) {
              if (!this._ignoreMatcher || !this._ignoreMatcher(rel)) {
                walk(full, rel, depth + 1);
              }
            }
          }
        };
        walk(this._path, '', 0);
        return map;
      }
      _report(eventType, name) {
        if (this._closed) return;
        if (this._ignoreMatcher && name !== null && name !== undefined) {
          try { if (this._ignoreMatcher(String(name))) return; } catch {}
        }
        let outName = name;
        if (this._encoding === 'buffer') outName = Buffer.from(name, 'utf8');
        else if (this._encoding && this._encoding !== 'utf8' && this._encoding !== 'utf-8') {
          outName = Buffer.from(name, 'utf8').toString(this._encoding);
        }
        this.emit('change', eventType, outName);
      }
      // Reports each entry added, removed, or modified since the last snapshot.
      _reportEntries() {
        const before = this._entries;
        if (!before) return false;
        const after = this._readEntries();
        if (!after) return true;
        this._entries = after;
        for (const [rel, cur] of after) {
          if (this._closed) return true;
          const prev = before.get(rel);
          if (!prev || (cur.ino && prev.ino && cur.ino !== prev.ino)) {
            this._report('rename', rel);
          } else if (!cur.isDir && (cur.mtimeMs !== prev.mtimeMs || cur.ctimeMs !== prev.ctimeMs || cur.size !== prev.size)) {
            this._report('change', rel);
          }
        }
        const sep = watchPlatform === 'win32' ? '\\' : '/';
        for (const rel of before.keys()) {
          if (this._closed) return true;
          if (!after.has(rel)) {
            let parentRemoved = false;
            let idx = rel.lastIndexOf(sep);
            while (idx > 0) {
              const parentRel = rel.slice(0, idx);
              if (before.has(parentRel) && !after.has(parentRel)) {
                parentRemoved = true;
                break;
              }
              idx = parentRel.lastIndexOf(sep);
            }
            if (!parentRemoved) this._report('rename', rel);
          }
        }
        return true;
      }
      start() {
        return this;
      }
      ref() {
        this._persistent = true;
        if (this._timer && typeof this._timer.ref === 'function') this._timer.ref();
        return this;
      }
      unref() {
        this._persistent = false;
        if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        return this;
      }
      close() {
        if (this._closed) return;
        this._closed = true;
        activeFsWatchers.delete(this);
        if (this._timer !== null) {
          clearInterval(this._timer);
          this._timer = null;
        }
        if (this._handle > 0 && typeof nativeWatchClose === 'function') {
          const h = this._handle;
          this._handle = 0;
          nativeWatchClose(h);
        }
        this.emit('close');
      }
      [Symbol.dispose]() {
        this.close();
      }
    }
    Object.defineProperty(fsMod, 'FSWatcher', {
      value: FSWatcher,
      writable: true,
      configurable: true,
      enumerable: false,
    });
    if (builtins['node:fs'] && builtins['node:fs'] !== fsMod) {
      Object.defineProperty(builtins['node:fs'], 'FSWatcher', {
        value: FSWatcher,
        writable: true,
        configurable: true,
        enumerable: false,
      });
    }
    fsMod.watch = function watch(filename, options, listener) {
      if (typeof options === 'function') { listener = options; options = {}; }
      else if (typeof options === 'string') { options = { encoding: options }; }
      else if (options !== undefined && options !== null && typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object or string.', TypeError);
      }
      const rawFile = (typeof filename === 'string' && filename.startsWith('file://') && builtins.url && typeof builtins.url.fileURLToPath === 'function')
        ? builtins.url.fileURLToPath(filename)
        : filename;
      const p = normalizeFsPath(rawFile);
      const optsObj = options && typeof options === 'object' ? Object.assign({}, options) : {};
      if (optsObj.persistent !== undefined && typeof optsObj.persistent !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.persistent" property must be of type boolean.', TypeError);
      }
      if (optsObj.recursive !== undefined && typeof optsObj.recursive !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.recursive" property must be of type boolean.', TypeError);
      }
      if (optsObj.signal !== undefined && (optsObj.signal === null || typeof optsObj.signal !== 'object' || typeof optsObj.signal.aborted !== 'boolean' || typeof optsObj.signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      if (optsObj.encoding !== undefined && optsObj.encoding !== null && optsObj.encoding !== 'buffer') {
        if (typeof optsObj.encoding !== 'string' || (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(optsObj.encoding))) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${optsObj.encoding}'`, TypeError);
        }
      }
      if (optsObj.ignore !== undefined) {
        optsObj._ignoreMatcher = compileWatchIgnore(optsObj.ignore);
      }
      const watcher = new FSWatcher(p, optsObj);
      if (typeof listener === 'function') watcher.on('change', listener);
      return watcher;
    };
    if (fsMod.promises) {
      fsMod.promises.watch = async function* watchAsync(filename, options) {
        const opts = typeof options === 'string' ? { encoding: options } : (options || {});
        const makeWatchAbortErr = (sig) => {
          const e = new Error('The operation was aborted.');
          e.name = 'AbortError';
          e.code = 'ABORT_ERR';
          if (sig && sig.reason !== undefined) e.cause = sig.reason;
          return e;
        };
        if (opts && opts.signal) {
          if (typeof opts.signal !== 'object' || typeof opts.signal.aborted !== 'boolean' || typeof opts.signal.addEventListener !== 'function') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
          }
          if (opts.signal.aborted) throw makeWatchAbortErr(opts.signal);
        }
        const queue = [];
        let notify = null;
        let done = false;
        let watchErr = null;
        const watcher = fsMod.watch(filename, opts, (eventType, fname) => {
          queue.push({ eventType, filename: fname });
          if (notify) { const n = notify; notify = null; n(); }
        });
        const onAbort = opts && opts.signal ? () => {
          watchErr = makeWatchAbortErr(opts.signal);
          done = true;
          if (notify) { const n = notify; notify = null; n(); }
        } : null;
        if (onAbort) opts.signal.addEventListener('abort', onAbort, { once: true });
        watcher.on('error', (err) => {
          watchErr = err;
          done = true;
          if (notify) { const n = notify; notify = null; n(); }
        });
        watcher.on('close', () => {
          done = true;
          if (notify) { const n = notify; notify = null; n(); }
        });
        try {
          while (!done || queue.length > 0) {
            if (watchErr) throw watchErr;
            if (queue.length > 0) { yield queue.shift(); continue; }
            await new Promise((r) => { notify = r; });
          }
          if (watchErr) throw watchErr;
        } finally {
          if (onAbort && opts.signal && typeof opts.signal.removeEventListener === 'function') {
            opts.signal.removeEventListener('abort', onAbort);
          }
          watcher.close();
        }
      };
    }

    // 21c. fs.StatFs, fs.statfs, fs.statfsSync, fs.promises.statfs
    class StatFs {
      constructor(type, bsize, blocks, bfree, bavail, files, ffree) {
        this.type = type;
        this.bsize = bsize;
        this.blocks = blocks;
        this.bfree = bfree;
        this.bavail = bavail;
        this.files = files;
        this.ffree = ffree;
      }
    }
    Object.defineProperty(fsMod, 'StatFs', {
      value: StatFs,
      writable: true,
      configurable: true,
      enumerable: false,
    });
    if (builtins['node:fs'] && builtins['node:fs'] !== fsMod) {
      Object.defineProperty(builtins['node:fs'], 'StatFs', {
        value: StatFs,
        writable: true,
        configurable: true,
        enumerable: false,
      });
    }
    function validateStatFsOpts(options) {
      if (options === undefined) return false;
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options.bigint !== undefined && typeof options.bigint !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.bigint" property must be of type boolean.', TypeError);
      }
      return Boolean(options.bigint);
    }
    function makeStatFsObj(bigint) {
      const conv = bigint ? (n) => BigInt(n) : (n) => n;
      return new StatFs(
        conv(0x61706673),
        conv(4096),
        conv(100000000),
        conv(10000000),
        conv(10000000),
        conv(100000000),
        conv(50000000),
      );
    }
    fsMod.statfsSync = function statfsSync(targetPath, options) {
      const p = normalizeFsPath(targetPath);
      const isBigint = validateStatFsOpts(options);
      fsMod.statSync(p);
      return makeStatFsObj(isBigint);
    };
    fsMod.statfs = function statfs(targetPath, options, cb) {
      if (typeof options === 'function') { cb = options; options = undefined; }
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      const p = normalizeFsPath(targetPath);
      const isBigint = validateStatFsOpts(options);
      setImmediate(() => {
        try {
          fsMod.statSync(p);
          cb.call(undefined, null, makeStatFsObj(isBigint));
        } catch (err) {
          cb.call(undefined, err);
        }
      });
    };
    if (fsMod.promises) {
      fsMod.promises.statfs = async function statfsPromise(targetPath, options) {
        return fsMod.statfsSync(targetPath, options);
      };
    }
  }

  if (builtins.fs) {
    const fsV = builtins.fs;
    const extraFsConsts = {
      F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1,
      COPYFILE_EXCL: 1, COPYFILE_FICLONE: 2, COPYFILE_FICLONE_FORCE: 4,
      UV_FS_COPYFILE_EXCL: 1, UV_FS_COPYFILE_FICLONE: 2, UV_FS_COPYFILE_FICLONE_FORCE: 4,
      S_IFMT: 0o170000, S_IFREG: 0o100000, S_IFDIR: 0o040000, S_IFCHR: 0o020000,
      S_IFBLK: 0o060000, S_IFIFO: 0o010000, S_IFLNK: 0o120000, S_IFSOCK: 0o140000,
      S_IRWXU: 0o700, S_IRUSR: 0o400, S_IWUSR: 0o200, S_IXUSR: 0o100,
      S_IRWXG: 0o70, S_IRGRP: 0o40, S_IWGRP: 0o20, S_IXGRP: 0o10,
      S_IRWXO: 0o7, S_IROTH: 0o4, S_IWOTH: 0o2, S_IXOTH: 0o1,
      O_RDONLY: 0, O_WRONLY: 1, O_RDWR: 2, O_CREAT: 512, O_EXCL: 2048,
      O_NOCTTY: 131072, O_TRUNC: 1024, O_APPEND: 8, O_DIRECTORY: 1048576,
      O_NOFOLLOW: 256, O_SYNC: 128, O_DIRECT: 16384, O_DSYNC: 4194304, O_SYMLINK: 2097152, O_NONBLOCK: 4,
      ...(globalThis.process && globalThis.process.platform === 'linux' ? { O_NOATIME: 0x40000 } : {}),
    };
    if (!fsV.constants || Object.isFrozen(fsV.constants)) {
      fsV.constants = Object.freeze(Object.assign({}, extraFsConsts, fsV.constants || {}));
    } else {
      for (const [k, v] of Object.entries(extraFsConsts)) {
        if (fsV.constants[k] === undefined) fsV.constants[k] = v;
      }
    }
    if (fsV.promises) fsV.promises.constants = fsV.constants;
    const fmtFsRecv = (val) => {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      if (typeof val === 'string') return ` Received type string ('${val}')`;
      if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return ` Received type ${typeof val} (${String(val)})`;
      if (typeof val === 'symbol') return ` Received type symbol (${val.toString()})`;
      return ` Received an instance of ${val && val.constructor && val.constructor.name || 'Object'}`;
    };
    const validateFdArg = (fd) => {
      if (typeof fd !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "fd" argument must be of type number.${fmtFsRecv(fd)}`, TypeError);
      }
      if (!Number.isInteger(fd)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
      }
      if (fd < 0 || fd > 2147483647) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
      }
    };
    const validateUint32Arg = (val, name) => {
      if (typeof val !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number.${fmtFsRecv(val)}`, TypeError);
      }
      if (!Number.isInteger(val)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be an integer. Received ${val}`, RangeError);
      }
      if (val < -1 || val > 0xffffffff) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be >= -1 and <= 4294967295. Received ${val}`, RangeError);
      }
    };
    const parseModeArg = (mode) => {
      if (typeof mode === 'number') {
        if (!Number.isInteger(mode)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be an integer. Received ${mode}`, RangeError);
        }
        if (mode < 0 || mode > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${mode}`, RangeError);
        }
        return mode & 0o7777;
      }
      if (typeof mode === 'string') {
        if (!/^[0-7]+$/.test(mode)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
        }
        const parsed = parseInt(mode, 8);
        if (Number.isNaN(parsed) || parsed < 0 || parsed > 0xffffffff) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
        }
        return parsed & 0o7777;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', `The "mode" argument must be of type number or string.${fmtFsRecv(mode)}`, TypeError);
    };

    if (typeof fsV.closeSync === 'function') {
      const origCloseSync = fsV.closeSync;
      fsV.closeSync = function closeSync(fd) {
        validateFdArg(fd);
        return origCloseSync.call(this, fd);
      };
    }
    if (typeof fsV.close === 'function') {
      const origClose = fsV.close;
      fsV.close = function close(fd, cb) {
        validateFdArg(fd);
        if (cb !== undefined && typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
        }
        return origClose.call(this, fd, cb || (() => {}));
      };
    }
    const _arr23 = [['chownSync', 'chown', false], ['lchownSync', 'lchown', false], ['fchownSync', 'fchown', true]];
    for (let _i23 = 0; _i23 < _arr23.length; _i23++) {
      const syncName = _arr23[_i23][0];
      const asyncName = _arr23[_i23][1];
      const firstIsFd = _arr23[_i23][2];
      if (typeof fsV[syncName] === 'function') {
        const origS = fsV[syncName];
        fsV[syncName] = function(target, uid, gid) {
          if (firstIsFd) validateFdArg(target);
          validateUint32Arg(uid, 'uid');
          validateUint32Arg(gid, 'gid');
          return origS.call(this, target, uid, gid);
        };
      }
      if (typeof fsV[asyncName] === 'function') {
        const origA = fsV[asyncName];
        fsV[asyncName] = function(target, uid, gid, cb) {
          if (firstIsFd) validateFdArg(target);
          validateUint32Arg(uid, 'uid');
          validateUint32Arg(gid, 'gid');
          if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
          return origA.call(this, target, uid, gid, cb);
        };
      }
    }
    const _arr24 = [['chmodSync', 'chmod', false], ['fchmodSync', 'fchmod', true]];
    for (let _i24 = 0; _i24 < _arr24.length; _i24++) {
      const syncName = _arr24[_i24][0];
      const asyncName = _arr24[_i24][1];
      const firstIsFd = _arr24[_i24][2];
      if (typeof fsV[syncName] === 'function') {
        const origS = fsV[syncName];
        fsV[syncName] = function(target, mode) {
          if (firstIsFd) validateFdArg(target);
          const m = parseModeArg(mode);
          return origS.call(this, target, m);
        };
      }
      if (typeof fsV[asyncName] === 'function') {
        const origA = fsV[asyncName];
        fsV[asyncName] = function(target, mode, cb) {
          if (firstIsFd) validateFdArg(target);
          const m = parseModeArg(mode);
          if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
          return origA.call(this, target, m, cb);
        };
      }
    }
    if (typeof fsV.writeSync === 'function') {
      const origWriteSync = fsV.writeSync;
      fsV.writeSync = function writeSync(fd, buffer, ...rest) {
        validateFdArg(fd);
        if (typeof buffer !== 'string' && !ArrayBuffer.isView(buffer)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buffer" argument must be an instance of Buffer, TypedArray, DataView, or string.${fmtFsRecv(buffer)}`, TypeError);
        }
        try {
          if (typeof buffer === 'string') {
            const pos = rest[0] === -1 ? null : rest[0];
            return origWriteSync.call(this, fd, buffer, pos, rest[1]);
          }
          const norm = normalizeFsWriteBufferArgs(buffer, rest[0], rest[1], rest[2]);
          return origWriteSync.call(this, fd, buffer, norm.offset, norm.length, norm.position);
        } catch (err) {
          if (err && typeof err === 'object' && !Object.prototype.hasOwnProperty.call(err, 'errno')) {
            err.errno = err.code === 'EBADF' ? -9 : (err.code === 'EACCES' ? -13 : -1);
          }
          throw err;
        }
      };
    }
    if (typeof fsV.appendFileSync === 'function') {
      const origAppendSync = fsV.appendFileSync;
      fsV.appendFileSync = function appendFileSync(file, data, options) {
        if (options && typeof options === 'object' && options.flush !== undefined && options.flush !== null && typeof options.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type boolean.${fmtFsRecv(options.flush)}`, TypeError);
        }
        return origAppendSync.call(this, file, data, options);
      };
    }
    if (typeof fsV.appendFile === 'function') {
      const origAppend = fsV.appendFile;
      fsV.appendFile = function appendFile(file, data, options, cb) {
        if (typeof options === 'function') { cb = options; options = undefined; }
        if (options && typeof options === 'object' && options.flush !== undefined && options.flush !== null && typeof options.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type boolean.${fmtFsRecv(options.flush)}`, TypeError);
        }
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${fmtFsRecv(cb)}`, TypeError);
        return origAppend.call(this, file, data, options, cb);
      };
    }
  }

  if (builtins.fs) {
    const fs27 = builtins.fs;
    const isPathValid = (p) => typeof p === 'string' || Buffer.isBuffer(p) || (p instanceof URL && p.protocol === 'file:');
    const pathToStr = (p, name = 'path') => {
      if (!isPathValid(p)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string or an instance of Buffer or URL.`, TypeError);
      }
      const str = typeof p === 'string'
        ? p
        : (Buffer.isBuffer(p)
          ? p.toString('utf8')
          : (builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(p) : p.pathname));
      if (str.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
      return str;
    };
    const checkAccessMode = (mode) => {
      if (mode === undefined) return 0;
      if (typeof mode !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number.', TypeError);
      }
      if (!Number.isInteger(mode) || mode < 0 || mode > 7) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 7. Received ${mode}`, RangeError);
      }
      return mode;
    };
    const checkFd27 = (fd) => {
      if (typeof fd !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
      }
      if (!Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
      }
    };
    const normalizeAccessErr = (err, pathStr) => {
      if (!err || typeof err !== 'object') return err;
      if (err.code === 'ENOENT' || /ENOENT|no such file/i.test(String(err.message || ''))) {
        const e = new Error(`ENOENT: no such file or directory, access '${pathStr}'`);
        e.code = 'ENOENT';
        e.path = pathStr;
        e.syscall = 'access';
        e.errno = -2;
        return e;
      }
      if (!err.path) err.path = pathStr;
      if (!err.syscall) err.syscall = 'access';
      return err;
    };

    // Track fd -> path for fchmodSync fallback when native fchmodSync is absent
    const fdPathMap = new Map();
    if (typeof fs27.openSync === 'function') {
      const origOpenSync27 = fs27.openSync;
      fs27.openSync = function openSync(p, flags, mode) {
        const fd = origOpenSync27.apply(this, arguments);
        if (typeof fd === 'number' && isPathValid(p)) {
          try { fdPathMap.set(fd, pathToStr(p)); } catch {}
        }
        return fd;
      };
    }
    if (typeof fs27.closeSync === 'function') {
      const origCloseSync27 = fs27.closeSync;
      fs27.closeSync = function closeSync(fd) {
        fdPathMap.delete(fd);
        return origCloseSync27.apply(this, arguments);
      };
    }

    // access / accessSync / promises.access
    if (typeof fs27.accessSync === 'function') {
      const origAccessSync = fs27.accessSync;
      fs27.accessSync = function accessSync(p, mode) {
        const ps = pathToStr(p, 'path');
        const m = checkAccessMode(mode);
        try {
          return origAccessSync.call(this, ps, m);
        } catch (err) {
          throw normalizeAccessErr(err, ps);
        }
      };
      fs27.access = function access(p, mode, cb) {
        if (typeof mode === 'function') { cb = mode; mode = undefined; }
        const ps = pathToStr(p, 'path');
        const m = checkAccessMode(mode);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        queueMicrotask(() => {
          try {
            fs27.accessSync(ps, m);
            cb.call(undefined, null);
          } catch (err) {
            cb.call(undefined, err);
          }
        });
      };
      if (fs27.promises) {
        fs27.promises.access = async function access(p, mode) {
          const ps = pathToStr(p, 'path');
          const m = checkAccessMode(mode);
          fs27.accessSync(ps, m);
        };
      }
    }

    // link / linkSync / promises.link
    if (typeof fs27.linkSync === 'function') {
      const origLinkSync = fs27.linkSync;
      fs27.linkSync = function linkSync(existingPath, newPath) {
        const s = pathToStr(existingPath, 'existingPath');
        const d = pathToStr(newPath, 'newPath');
        return origLinkSync.call(this, s, d);
      };
      fs27.link = function link(existingPath, newPath, cb) {
        const s = pathToStr(existingPath, 'existingPath');
        const d = pathToStr(newPath, 'newPath');
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        queueMicrotask(() => {
          try {
            origLinkSync.call(fs27, s, d);
            cb.call(undefined, null);
          } catch (err) {
            cb.call(undefined, err);
          }
        });
      };
      if (fs27.promises) {
        fs27.promises.link = async function link(existingPath, newPath) {
          const s = pathToStr(existingPath, 'existingPath');
          const d = pathToStr(newPath, 'newPath');
          origLinkSync.call(fs27, s, d);
        };
      }
    }

    // fsync / fsyncSync / fdatasync / fdatasyncSync
    const _arr25 = [['fsyncSync', 'fsync'], ['fdatasyncSync', 'fdatasync']];
    for (let _i25 = 0; _i25 < _arr25.length; _i25++) {
      const syncName = _arr25[_i25][0];
      const asyncName = _arr25[_i25][1];
      const origSync = fs27[syncName];
      fs27[syncName] = function(fd) {
        checkFd27(fd);
        if (typeof origSync === 'function') return origSync.call(this, fd);
      };
      const origAsync = fs27[asyncName];
      fs27[asyncName] = function(fd, cb) {
        checkFd27(fd);
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        if (typeof origAsync === 'function') return origAsync.call(this, fd, cb);
        queueMicrotask(() => {
          try { fs27[syncName](fd); cb(null); } catch (e) { cb(e); }
        });
      };
    }

    // fchmodSync / fchmod (backed by chmodSync via tracked fd path when native fchmodSync is absent)
    if (typeof fs27.fchmodSync !== 'function' && typeof fs27.chmodSync === 'function') {
      const checkFchmodFd = (fd) => {
        if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
        if (!Number.isInteger(fd)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be an integer. Received ${fd}`, RangeError);
        if (fd < 0 || fd > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. It must be >= 0 and <= 2147483647. Received ${fd}`, RangeError);
      };
      const checkFchmodMode = (mode) => {
        if (typeof mode === 'number') {
          if (!Number.isInteger(mode)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be an integer. Received ${mode}`, RangeError);
          if (mode < 0 || mode > 0xffffffff) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mode" is out of range. It must be >= 0 and <= 4294967295. Received ${mode}`, RangeError);
          return mode & 0o7777;
        }
        if (typeof mode === 'string') {
          if (!/^[0-7]+$/.test(mode)) throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
          const parsed = parseInt(mode, 8);
          if (Number.isNaN(parsed) || parsed < 0 || parsed > 0xffffffff) throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mode' is invalid. Received '${mode}'`, TypeError);
          return parsed & 0o7777;
        }
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "mode" argument must be of type number or string.', TypeError);
      };
      fs27.fchmodSync = function fchmodSync(fd, mode) {
        checkFchmodFd(fd);
        const m = checkFchmodMode(mode);
        const p = fdPathMap.get(fd);
        if (p !== undefined) return fs27.chmodSync(p, m);
      };
      fs27.fchmod = function fchmod(fd, mode, cb) {
        checkFchmodFd(fd);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const m = checkFchmodMode(mode);
        queueMicrotask(() => {
          try {
            const p = fdPathMap.get(fd);
            if (p !== undefined) fs27.chmodSync(p, m);
            cb(null);
          } catch (e) { cb(e); }
        });
      };
    }

    // promises.appendFile flush option validation
    if (fs27.promises && typeof fs27.promises.appendFile === 'function') {
      const origPAppend = fs27.promises.appendFile;
      fs27.promises.appendFile = async function appendFile(file, data, options) {
        if (options && typeof options === 'object' && options.flush !== undefined && options.flush !== null && typeof options.flush !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.flush" property must be of type boolean.', TypeError);
        }
        return origPAppend.call(this, file, data, options);
      };
      if (builtins['fs/promises']) builtins['fs/promises'].appendFile = fs27.promises.appendFile;
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].appendFile = fs27.promises.appendFile;
    }
  }

  if (builtins.fs) {
    const fs28 = builtins.fs;
    const customPromSym = Symbol.for('nodejs.util.promisify.custom');
    if (typeof fs28.read === 'function' && !fs28.read[customPromSym]) {
      fs28.read[customPromSym] = function readPromisified() {
        const args = Array.prototype.slice.call(arguments);
        return new Promise((resolve, reject) => {
          args.push((err, bytesRead, buffer) => err ? reject(err) : resolve({ bytesRead, buffer }));
          fs28.read.apply(fs28, args);
        });
      };
    }
    if (typeof fs28.write === 'function' && !fs28.write[customPromSym]) {
      fs28.write[customPromSym] = function writePromisified() {
        const args = Array.prototype.slice.call(arguments);
        return new Promise((resolve, reject) => {
          args.push((err, bytesWritten, buf) => err ? reject(err) : resolve({ bytesWritten, buffer: buf }));
          fs28.write.apply(fs28, args);
        });
      };
    }
    if (typeof fs28.exists === 'function' && !fs28.exists[customPromSym]) {
      fs28.exists[customPromSym] = function exists(p) {
        return new Promise((resolve) => fs28.exists(p, (res) => resolve(Boolean(res))));
      };
    }
    if (fs28.promises && typeof fs28.promises.mkdtempDisposable !== 'function' && typeof fs28.mkdtempSync === 'function') {
      const mkdtempDisposable = async function mkdtempDisposable(prefix, options) {
        const created = fs28.mkdtempSync(prefix, options);
        const absPath = builtins.path ? builtins.path.resolve(created) : created;
        let removed = false;
        const remove = async function remove() {
          if (removed) return;
          if (typeof fs28.rmSync === 'function') {
            fs28.rmSync(absPath, { recursive: true, force: true });
          } else if (typeof fs28.rmdirSync === 'function') {
            fs28.rmdirSync(absPath);
          }
          removed = true;
        };
        const obj = { path: created, remove };
        if (typeof Symbol.asyncDispose === 'symbol') {
          obj[Symbol.asyncDispose] = async function() { await remove(); };
        }
        return obj;
      };
      fs28.promises.mkdtempDisposable = mkdtempDisposable;
      if (builtins['fs/promises']) builtins['fs/promises'].mkdtempDisposable = mkdtempDisposable;
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].mkdtempDisposable = mkdtempDisposable;
    }
    // readv / readvSync / writev / writevSync + promisify.custom
    const checkBuffersArr = (buffers) => {
      if (!Array.isArray(buffers)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must be an instance of Array.', TypeError);
      }
      const snapshot = new Array(buffers.length);
      for (let i = 0; i < buffers.length; i++) {
        const b = buffers[i];
        if (!ArrayBuffer.isView(b)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffers" argument must contain ArrayBufferView instances.', TypeError);
        }
        snapshot[i] = b;
      }
      return snapshot;
    };
    const checkFd28 = (fd) => {
      if (typeof fd !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fd" argument must be of type number.', TypeError);
      if (!Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "fd" is out of range. Received ${fd}`, RangeError);
    };
    fs28.readvSync = function readvSync(fd, buffers, position = null) {
      checkFd28(fd);
      checkBuffersArr(buffers);
      let total = 0;
      let pos = typeof position === 'number' ? position : null;
      for (const buf of buffers) {
        if (buf.byteLength === 0) continue;
        const n = fs28.readSync(fd, buf, 0, buf.byteLength, pos);
        total += n;
        if (pos !== null) pos += n;
        if (n < buf.byteLength) break;
      }
      return total;
    };
    fs28.readv = function readv(fd, buffers, position, cb) {
      if (typeof position === 'function') { cb = position; position = null; }
      checkFd28(fd);
      checkBuffersArr(buffers);
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      queueMicrotask(() => {
        try {
          const bytesRead = fs28.readvSync(fd, buffers, position);
          cb(null, bytesRead, buffers);
        } catch (err) {
          cb(err);
        }
      });
    };
    fs28.readv[customPromSym] = function readvPromisified(fd, buffers, position = null) {
      return new Promise((resolve, reject) => {
        fs28.readv(fd, buffers, position, (err, bytesRead, bufs) => err ? reject(err) : resolve({ bytesRead, buffers: bufs }));
      });
    };
    fs28.writevSync = function writevSync(fd, buffers, position = null) {
      checkFd28(fd);
      const snapshot = checkBuffersArr(buffers);
      let total = 0;
      let pos = typeof position === 'number' ? position : null;
      for (let i = 0; i < snapshot.length; i++) {
        const buf = snapshot[i];
        if ((buf.buffer && buf.buffer.detached) || buf.byteLength === 0) continue;
        const n = fs28.writeSync(fd, buf, 0, buf.byteLength, pos);
        total += n;
        if (pos !== null) pos += n;
      }
      return total;
    };
    fs28.writev = function writev(fd, buffers, position, cb) {
      if (typeof position === 'function') { cb = position; position = null; }
      checkFd28(fd);
      checkBuffersArr(buffers);
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      queueMicrotask(() => {
        try {
          const bytesWritten = fs28.writevSync(fd, buffers, position);
          cb(null, bytesWritten, buffers);
        } catch (err) {
          cb(err);
        }
      });
    };
    fs28.writev[customPromSym] = function writevPromisified(fd, buffers, position = null) {
      return new Promise((resolve, reject) => {
        fs28.writev(fd, buffers, position, (err, bytesWritten, bufs) => err ? reject(err) : resolve({ bytesWritten, buffers: bufs }));
      });
    };

    // Strict path type checks for readlink, rename, rmdir
    const fmtPathRecv = (v) => {
      if (v === null) return ' Received null';
      if (v === undefined) return ' Received undefined';
      if (typeof v === 'object') return v.constructor && v.constructor.name ? ` Received an instance of ${v.constructor.name}` : ' Received [Object: null prototype] {}';
      if (typeof v === 'function') return ` Received function ${v.name}`;
      return ` Received type ${typeof v} (${typeof v === 'string' ? `'${v}'` : String(v)})`;
    };
    const assertPathArg = (p, name) => {
      if (typeof p !== 'string' && !Buffer.isBuffer(p) && !(p instanceof URL)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type string or an instance of Buffer or URL.${fmtPathRecv(p)}`, TypeError);
      }
      if (p instanceof URL && /%00|\0/.test(p.pathname || p.href || '')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
      const str = typeof p === 'string'
        ? p
        : (Buffer.isBuffer(p)
          ? p.toString('utf8')
          : (p.protocol === 'file:' && builtins.url && typeof builtins.url.fileURLToPath === 'function' ? builtins.url.fileURLToPath(p) : p.pathname));
      if (typeof str === 'string' && str.includes('\0')) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string, Uint8Array, or URL without null bytes.`, TypeError);
      }
    };
    if (typeof fs28.readlinkSync === 'function') {
      const origRLS = fs28.readlinkSync;
      fs28.readlinkSync = function readlinkSync(p, opts) { assertPathArg(p, 'path'); return origRLS.apply(this, arguments); };
    }
    if (typeof fs28.readlink === 'function') {
      const origRL = fs28.readlink;
      fs28.readlink = function readlink(p, opts, cb) { assertPathArg(p, 'path'); return origRL.apply(this, arguments); };
    }
    if (typeof fs28.renameSync === 'function') {
      const origRenS = fs28.renameSync;
      fs28.renameSync = function renameSync(oldPath, newPath) { assertPathArg(oldPath, 'oldPath'); assertPathArg(newPath, 'newPath'); return origRenS.apply(this, arguments); };
    }
    if (typeof fs28.rename === 'function') {
      const origRen = fs28.rename;
      fs28.rename = function rename(oldPath, newPath, cb) { assertPathArg(oldPath, 'oldPath'); assertPathArg(newPath, 'newPath'); return origRen.apply(this, arguments); };
    }
    const assertNoRmdirRecursive = (opts) => {
      if (opts && typeof opts === 'object' && opts.recursive) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'options.recursive' is invalid. Received ${opts.recursive}`, TypeError);
      }
    };
    if (typeof fs28.rmdirSync === 'function') {
      const origRmdS = fs28.rmdirSync;
      fs28.rmdirSync = function rmdirSync(p, opts) { assertPathArg(p, 'path'); assertNoRmdirRecursive(opts); return origRmdS.apply(this, arguments); };
    }
    if (typeof fs28.rmdir === 'function') {
      const origRmd = fs28.rmdir;
      fs28.rmdir = function rmdir(p, opts, cb) { assertPathArg(p, 'path'); assertNoRmdirRecursive(opts); return origRmd.apply(this, arguments); };
    }
    if (fs28.promises && typeof fs28.promises.rmdir === 'function') {
      const origRmdP = fs28.promises.rmdir;
      fs28.promises.rmdir = async function rmdir(p, opts) { assertPathArg(p, 'path'); assertNoRmdirRecursive(opts); return origRmdP.apply(this, arguments); };
      if (builtins['fs/promises']) builtins['fs/promises'].rmdir = fs28.promises.rmdir;
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].rmdir = fs28.promises.rmdir;
    }

    // realpath buffer encoding support
    if (typeof fs28.realpathSync === 'function') {
      const origRealpathSync = fs28.realpathSync;
      const validateRealpathEnc = (opts) => {
        const enc = typeof opts === 'string' ? opts : (opts && typeof opts === 'object' ? opts.encoding : undefined);
        if (enc !== undefined && enc !== null && enc !== 'buffer') {
          if (typeof enc !== 'string' || (Buffer && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(enc))) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid encoding. Received '${enc}'`, TypeError);
          }
        }
        return enc;
      };
      const wrappedRealpathSync = function realpathSync(p, opts) {
        assertPathArg(p, 'path');
        const enc = validateRealpathEnc(opts);
        const pathStr = Buffer.isBuffer(p) ? p.toString('utf8') : (p instanceof URL ? p.pathname : String(p));
        let res;
        try {
          res = origRealpathSync.call(this, Buffer.isBuffer(p) ? p.toString('utf8') : p);
        } catch (err) {
          if (err && err.code === 'ENOENT' && /^(?:\/dev\/(?:stdin|stdout|stderr|fd\/\d+)|\/proc\/(?:self|\d+)\/fd\/\d+)$/.test(pathStr) && typeof fs28.readlinkSync === 'function') {
            let cur = pathStr;
            for (let hops = 0; hops < 4; hops++) {
              let link;
              try { link = String(fs28.readlinkSync(cur)); } catch { break; }
              if (/^(?:pipe|socket|anon_inode):\[/.test(link)) {
                res = cur;
                break;
              }
              cur = link.startsWith('/') ? link : (builtins.path ? builtins.path.resolve(builtins.path.dirname(cur), link) : link);
            }
          }
          if (res === undefined) throw err;
        }
        if (enc === 'buffer') return Buffer.from(res, 'utf8');
        if (enc && enc !== 'utf8' && enc !== 'utf-8') return Buffer.from(res, 'utf8').toString(enc);
        return res;
      };
      wrappedRealpathSync.native = wrappedRealpathSync;
      fs28.realpathSync = wrappedRealpathSync;
      const wrappedRealpath = function realpath(p, opts, cb) {
        if (typeof opts === 'function') { cb = opts; opts = undefined; }
        assertPathArg(p, 'path');
        validateRealpathEnc(opts);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        queueMicrotask(() => {
          let rp;
          try { rp = wrappedRealpathSync(p, opts); } catch (err) { cb(err); return; }
          cb(null, rp);
        });
      };
      wrappedRealpath.native = wrappedRealpath;
      fs28.realpath = wrappedRealpath;
      if (fs28.promises) {
        fs28.promises.realpath = async function realpath(p, opts) { return wrappedRealpathSync(p, opts); };
        if (builtins['fs/promises']) builtins['fs/promises'].realpath = fs28.promises.realpath;
        if (builtins['node:fs/promises']) builtins['node:fs/promises'].realpath = fs28.promises.realpath;
      }
    }

    // truncate(fd, len) delegation to ftruncate when first arg is numeric fd
    if (typeof fs28.truncateSync === 'function' && typeof fs28.ftruncateSync === 'function') {
      const origTruncS = fs28.truncateSync;
      fs28.truncateSync = function truncateSync(p, len) {
        if (typeof p === 'number') return fs28.ftruncateSync(p, len);
        return origTruncS.apply(this, arguments);
      };
    }
    if (typeof fs28.truncate === 'function' && typeof fs28.ftruncate === 'function') {
      const origTrunc = fs28.truncate;
      fs28.truncate = function truncate(p, len, cb) {
        if (typeof p === 'number') return fs28.ftruncate(p, len, cb);
        return origTrunc.apply(this, arguments);
      };
    }

    // Also support fs.promises.writeFile(fileHandle, data, options)
    if (fs28.promises && typeof fs28.promises.writeFile === 'function') {
      const origPWriteFile = fs28.promises.writeFile;
      const wrappedPWriteFile = async function writeFile(file, data, options) {
        if (file && typeof file === 'object' && typeof file.writeFile === 'function' && typeof file.fd === 'number') {
          return file.writeFile(data, options);
        }
        return origPWriteFile.call(this, file, data, options);
      };
      fs28.promises.writeFile = wrappedPWriteFile;
      if (builtins['fs/promises']) builtins['fs/promises'].writeFile = wrappedPWriteFile;
      if (builtins['node:fs/promises']) builtins['node:fs/promises'].writeFile = wrappedPWriteFile;
    }
  }

};
