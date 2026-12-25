// Node and Bun APIs that sit on top of the rest of the runtime: fs watching and
// timestamps, process credentials and lifecycle, key and random helpers of
// node:crypto, util's legacy predicates, dialog globals and small Bun helpers.
// Behaviour and messages follow Bun 1.4.4.
globalThis.__home_tool_api_extras_factory = function(host) {
  'use strict';
  const { builtins, bunApi, cryptoApi, fs, Stats, unixTime, Buffer, types, digests, subtle, CryptoKey, makeCryptoKey, KeyObject, received } = host;
  const { isAnyArrayBuffer } = types;
  const process = globalThis.process;
  const util = builtins.util;
  const native = {};
  for (const name of ['set', 'setgroups', 'initgroups', 'lookup', 'futimes', 'lchmod', 'execve', 'exit', 'thread_cpu']) {
    native[name] = globalThis[`__home_tool_ids_${name}`];
    delete globalThis[`__home_tool_ids_${name}`];
  }

  // ---- Errors and validation ----
  function fail(ErrorType, code, message, extra) {
    throw Object.assign(new ErrorType(message), { code }, extra);
  }
  const wrongType = (name, expected, value) => fail(TypeError, 'ERR_INVALID_ARG_TYPE',
    `The "${name}" ${name.includes('.') ? 'property' : 'argument'} must be ${expected}. ${received(value)}`);
  const outOfRange = (name, range, value) =>
    fail(RangeError, 'ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be ${range}. Received ${value}`);
  const invalidValue = (name, value, reason = 'is invalid') => fail(TypeError, 'ERR_INVALID_ARG_VALUE',
    `The ${name.includes('.') ? 'property' : 'argument'} '${name}' ${reason}. Received ${util.inspect(value)}`);
  const needFunction = (value, name) => { if (typeof value !== 'function') wrongType(name, 'of type function', value); };
  const needString = (value, name) => { if (typeof value !== 'string') wrongType(name, 'of type string', value); };
  const needObject = (value, name) => { if (value === null || typeof value !== 'object') wrongType(name, 'of type object', value); };
  function needInteger(value, name, min, max) {
    if (typeof value !== 'number') wrongType(name, 'of type number', value);
    if (!Number.isInteger(value)) outOfRange(name, 'an integer', value);
    if (value < min || value > max) outOfRange(name, `>= ${min} && <= ${max}`, value);
  }
  function systemError(errno, syscall, path) {
    const [name, message] = util.getSystemErrorMap().get(-errno) || [`E${errno}`, 'unknown error'];
    const error = new Error(`${name}: ${message}, ${syscall}${path === undefined ? '' : ` '${path}'`}`);
    return Object.assign(error, { errno: -errno, code: name, syscall }, path === undefined ? undefined : { path });
  }
  // execve and the credential calls word theirs from strerror.
  const strerror = errno => {
    const [name, message] = util.getSystemErrorMap().get(-errno) || [`E${errno}`, 'unknown error'];
    return [name, message[0].toUpperCase() + message.slice(1)];
  };
  function credentialError(errno, syscall) {
    const [code, message] = strerror(errno);
    const error = new Error(`${syscall}() failed: ${code}: ${message}`);
    Object.defineProperty(error, 'name', { value: 'SystemError', writable: true, configurable: true });
    return Object.assign(error, { code, errno, syscall });
  }
  const later = (work, callback) => globalThis.setImmediate(() => {
    let result;
    try { result = work(); }
    catch (error) { callback(error); return; }
    if (result === undefined) callback(null);
    else callback(null, result);
  });
  const isObject = value => value !== null && typeof value === 'object';
  const missing = (target, members) => {
    for (const name of Object.keys(members)) {
      if (target[name] === undefined) Object.defineProperty(target, name, { ...Object.getOwnPropertyDescriptor(members, name), configurable: true });
    }
  };
  const utf8 = text => new Uint8Array(Buffer.from(text, 'utf8'));

  // ---- node:fs ----
  const fsp = fs.promises;
  const pathText = path => (path instanceof URL ? builtins.url.fileURLToPath(path) : Buffer.isBuffer(path) ? path.toString() : path);
  function needPath(path) {
    if (typeof path !== 'string' && !(path instanceof URL) && !ArrayBuffer.isView(path)) wrongType('path', 'of type string or an instance of Buffer or URL', path);
    return pathText(path);
  }
  Object.assign(fs, { Stats, F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 });
  function fileTime(value, name) {
    const usable = value instanceof Date ? !Number.isNaN(value.getTime())
      : typeof value === 'number' ? Number.isFinite(value) : typeof value === 'string' && value !== '' && Number.isFinite(Number(value));
    if (!usable && !(value !== null && typeof value === 'object' && typeof value.epochNanoseconds === 'bigint'))
      fail(TypeError, 'ERR_INVALID_ARG_TYPE', `${name} must be a number or a Date`);
    return unixTime(value);
  }
  for (const [name, syscall] of [['utimesSync', 'utime'], ['lutimesSync', 'lutime']]) {
    const change = fs[name];
    fs[name] = function(path, atime, mtime) {
      const file = needPath(path);
      fileTime(atime, 'atime');
      fileTime(mtime, 'mtime');
      try { change(file, atime, mtime); }
      catch (error) { throw error.errno === undefined ? error : systemError(Math.abs(error.errno), syscall, file); }
    };
    Object.defineProperty(fs[name], 'name', { value: name });
    fs[name].__homeNativeNs = true;
  }
  fs.futimesSync = function futimesSync(fd, atime, mtime) {
    needInteger(fd, 'fd', 0, 2147483647);
    const a = fileTime(atime, 'atime');
    const m = fileTime(mtime, 'mtime');
    const errno = native.futimes(fd, a.sec, a.nsec, m.sec, m.nsec);
    if (errno !== 0) throw systemError(errno, 'futime');
  };
  if (process.platform === 'darwin') {
    fs.lchmodSync = function lchmodSync(path, mode) {
      const file = needPath(path);
      const bits = typeof mode === 'string' ? parseInt(mode, 8) : mode;
      needInteger(bits, 'mode', 0, 0o7777);
      const errno = native.lchmod(utf8(file), bits);
      if (errno !== 0) throw systemError(errno, 'lchmod', file);
    };
  }
  for (const name of ['utimes', 'lutimes', 'futimes', 'lchmod']) {
    const sync = fs[`${name}Sync`];
    if (sync === undefined) continue;
    fs[name] = {
      [name](...args) {
        const callback = args.pop();
        needFunction(callback, 'callback');
        later(() => sync(...args), callback);
      },
    }[name];
    fsp[name] = { async [name](...args) { sync(...args); } }[name];
  }
  fsp.stat = async function stat(path, options) { return fs.statSync(path, options); };
  fsp.lstat = async function lstat(path, options) { return fs.lstatSync(path, options); };
  fs._toUnixTimestamp = function _toUnixTimestamp(time) {
    if (typeof time === 'string' && +time == time) return +time; // eslint-disable-line eqeqeq
    if (Number.isFinite(time)) return time < 0 ? Date.now() / 1000 : time;
    if (types.isDate(time)) return time.getTime() / 1000;
    return wrongType('time', 'an instance of Date or of type Time in seconds', time);
  };
  missing(fs, {
    openAsBlob(path, options) { return Promise.resolve(bunApi.file(needPath(path), options)); },
    mkdtempDisposableSync(prefix, options) {
      const path = fs.mkdtempSync(prefix, options);
      // Resolved now, so a later chdir cannot change what is removed.
      const full = builtins.path.resolve(path);
      const remove = () => fs.rmSync(full, { maxRetries: 0, recursive: true, force: true, retryDelay: 0 });
      const result = { path, remove };
      Object.defineProperty(result, Symbol.dispose, { value: remove, enumerable: false, configurable: true, writable: true });
      return result;
    },
  });
  // The descriptor calls Bun's fs/promises has besides Node's.
  const readInto = (fd, buffer, ...rest) => fs.readSync(fd, buffer, ...rest);
  missing(fsp, {
    async mkdtempDisposable(prefix, options) {
      const { path, remove } = fs.mkdtempDisposableSync(prefix, options);
      const result = { path, remove: async () => remove() };
      Object.defineProperty(result, Symbol.asyncDispose, { value: result.remove, enumerable: false, configurable: true, writable: true });
      return result;
    },
    async exists(path) {
      try { fs.accessSync(path); }
      catch { return false; }
      return true;
    },
    async close(fd) { fs.closeSync(fd); },
    async fstat(fd, options) { return fs.fstatSync(fd, options); },
    async fsync(fd) { fs.fsyncSync(fd); },
    async fdatasync(fd) { (fs.fdatasyncSync || fs.fsyncSync)(fd); },
    async ftruncate(fd, length) { fs.ftruncateSync(fd, length); },
    async fchmod(fd, mode) { fs.fchmodSync(fd, mode); },
    async fchown(fd, uid, gid) { fs.fchownSync(fd, uid, gid); },
    async read(fd, buffer, ...rest) { return readInto(fd, buffer, ...rest); },
    async write(fd, data, ...rest) { return fs.writeSync(fd, data, ...rest); },
    async readv(fd, buffers, position) { return fs.readvSync(fd, buffers, position); },
    async writev(fd, buffers, position) { return fs.writevSync(fd, buffers, position); },
  });
  for (const [name, sync] of [['fchmod', 'fchmodSync'], ['fchown', 'fchownSync'], ['readv', 'readvSync'], ['writev', 'writevSync'], ['fsync', 'fsyncSync'], ['ftruncate', 'ftruncateSync']])
    if (typeof fs[sync] !== 'function') delete fsp[name];

  // fs.watchFile polls, as the system call it is named after does.
  const EventEmitter = builtins.events;
  const watched = new Map();
  const statFields = ['dev', 'ino', 'mode', 'uid', 'gid', 'size'];
  const timeFields = ['ctimeMs', 'mtimeMs', 'birthtimeMs'];
  class StatWatcher extends EventEmitter {
    #path; #interval; #bigint; #timer; #previous; #persistent = true;
    start(path, { interval, bigint, persistent }) {
      this.#path = path;
      this.#interval = interval;
      this.#bigint = bigint;
      this.#persistent = persistent;
      this.#previous = this.#read();
      // A file that is not there yet is reported once, as Node does.
      if (this.#previous.missing) globalThis.setImmediate(() => { if (this.#timer) this.emit('change', this.#previous.stats, this.#previous.stats); });
      this.#timer = globalThis.setInterval(() => this.#poll(), interval);
      if (!persistent) this.#timer.unref();
    }
    #read() {
      const stats = fs.statSync(this.#path, { bigint: this.#bigint, throwIfNoEntry: false });
      if (stats) return { stats, missing: false };
      return { stats: host.zeroStats(this.#bigint), missing: true };
    }
    #poll() {
      let current;
      try { current = this.#read(); }
      catch { return; }
      const { stats: before, missing: wasMissing } = this.#previous;
      const changed = wasMissing !== current.missing ||
        [...statFields, ...timeFields].some(field => before[field] !== current.stats[field]);
      if (!changed) return;
      this.#previous = current;
      this.emit('change', current.stats, before);
    }
    stop() {
      if (!this.#timer) return;
      globalThis.clearInterval(this.#timer);
      this.#timer = undefined;
      globalThis.setImmediate(() => this.emit('stop'));
    }
    ref() {
      if (this.#timer) this.#timer.ref();
      return this;
    }
    unref() {
      if (this.#timer) this.#timer.unref();
      return this;
    }
  }
  fs.watchFile = function watchFile(filename, options, listener) {
    if (typeof filename !== 'string' && !(filename instanceof URL) && !ArrayBuffer.isView(filename)) wrongType('path', 'of type string or URL', filename);
    const path = builtins.path.resolve(pathText(filename));
    if (options === null || typeof options !== 'object') { listener = options; options = undefined; }
    options = { interval: 5007, persistent: true, bigint: false, ...options };
    needFunction(listener, 'listener');
    let watcher = watched.get(path);
    if (!watcher) {
      watcher = new StatWatcher();
      watched.set(path, watcher);
      watcher.start(path, options);
    }
    watcher.addListener('change', listener);
    return watcher;
  };
  fs.unwatchFile = function unwatchFile(filename, listener) {
    const path = builtins.path.resolve(needPath(filename));
    const watcher = watched.get(path);
    if (!watcher) return;
    if (typeof listener === 'function') watcher.removeListener('change', listener);
    else watcher.removeAllListeners('change');
    if (watcher.listenerCount('change') === 0) {
      watcher.stop();
      watched.delete(path);
    }
  };

  // ---- node:crypto: secret keys ----
  const secrets = new WeakMap();
  class SecretKeyObject extends KeyObject {
    constructor(bytes) {
      super('secret', host.keyToken);
      secrets.set(this, new Uint8Array(bytes));
    }
    get symmetricKeySize() { return secrets.get(this).length; }
    export(options) {
      const bytes = Buffer.from(secrets.get(this));
      if (options === undefined) return bytes;
      needObject(options, 'options');
      if (options.format === 'jwk') return { kty: 'oct', k: bytes.toString('base64url') };
      if (options.format !== undefined && options.format !== 'buffer') {
        fail(TypeError, 'ERR_INVALID_ARG_VALUE',
          `The property 'options.format' must be one of: undefined, 'buffer', 'jwk'. Received ${util.inspect(options.format)}`);
      }
      return bytes;
    }
    toCryptoKey(algorithm, extractable, usages) {
      const given = typeof algorithm === 'string' ? { name: algorithm } : algorithm;
      needObject(given, 'algorithm');
      const bytes = secrets.get(this);
      const described = { ...given, length: given.length ?? bytes.length * 8 };
      if (typeof given.hash === 'string') described.hash = { name: given.hash };
      return makeCryptoKey('secret', Boolean(extractable), described, usages, { _raw: new Uint8Array(bytes) });
    }
  }
  host.exposeMembers(SecretKeyObject.prototype);
  types.isKeyObject = function isKeyObject(value) { return value instanceof KeyObject; };
  digests.setSecretBytes(value => secrets.get(value) ||
    (value instanceof CryptoKey && value.type === 'secret' && value._raw ? new Uint8Array(value._raw) : undefined));
  KeyObject.from = function from(key) {
    if (!(key instanceof CryptoKey)) wrongType('key', 'an instance of CryptoKey', key);
    if (key.type === 'secret') return new SecretKeyObject(key._raw);
    return host.keyObjectFrom(key);
  };
  function needAlgorithmLength(type, options) {
    needString(type, 'type');
    needObject(options, 'options');
    const { length } = options;
    if (type === 'hmac') {
      needInteger(length, 'options.length', 8, 2147483647);
    } else if (type === 'aes') {
      if (length !== 128 && length !== 192 && length !== 256)
        fail(TypeError, 'ERR_INVALID_ARG_VALUE', "The property 'options.length' must be one of: 128, 192, 256");
    } else {
      fail(TypeError, 'ERR_INVALID_ARG_VALUE', `The argument 'type' must be a supported key type. Received ${util.inspect(type)}`);
    }
    return Math.floor(length / 8);
  }
  const makeKey = size => new SecretKeyObject(cryptoApi.randomBytes(size));
  const bytesOf = view => (isAnyArrayBuffer(view) ? new Uint8Array(view) : new Uint8Array(view.buffer, view.byteOffset, view.byteLength));
  // Offsets and sizes count elements of a typed array, as in Node.
  function fillRange(buffer, offset, size) {
    if (!ArrayBuffer.isView(buffer) && !isAnyArrayBuffer(buffer)) wrongType('buf', 'of type ArrayBuffer or ArrayBufferView', buffer);
    const unit = buffer.BYTES_PER_ELEMENT || 1;
    const total = buffer.byteLength;
    const start = offset === undefined ? 0 : offset;
    if (typeof start !== 'number') wrongType('offset', 'of type number', start);
    if (!(start >= 0 && start * unit <= total)) outOfRange('offset', `>= 0 && <= ${total}`, start * unit);
    const count = size === undefined ? total / unit - start : size;
    if (typeof count !== 'number') wrongType('size', 'of type number', count);
    if (!(count >= 0 && count <= 2147483647)) outOfRange('size', '>= 0 && <= 2147483647', count);
    if ((start + count) * unit > total) outOfRange('size + offset', `<= ${total}`, (start + count) * unit);
    return bytesOf(buffer).subarray(start * unit, (start + count) * unit);
  }
  const grouped = value => {
    const text = String(value);
    return Math.abs(value) > 2 ** 32 ? text.replace(/\B(?=(\d{3})+$)/g, '_') : text;
  };
  const RANDOM_SPAN = 2 ** 48 - 1;
  function randomBelow(range) {
    // Values past the last whole multiple of `range` would favour small results.
    const limit = RANDOM_SPAN - (RANDOM_SPAN % range);
    for (;;) {
      const value = cryptoApi.randomBytes(6).readUIntBE(0, 6);
      if (value < limit) return value % range;
    }
  }
  const CIPHER_MODES = {
    'aes-128-cbc': [419, 16, 16, 16], 'aes-256-cbc': [427, 16, 16, 32], 'aes-128-ctr': [904, 1, 16, 16],
    'aes-256-ctr': [906, 1, 16, 32], 'aes-128-gcm': [895, 1, 12, 16], 'aes-192-gcm': [898, 1, 12, 24], 'aes-256-gcm': [901, 1, 12, 32],
  };
  function generateKey(type, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    const size = needAlgorithmLength(type, options);
    needFunction(callback, 'callback');
    later(() => makeKey(size), callback);
  }
  Object.assign(cryptoApi, {
    KeyObject,
    createSecretKey: function createSecretKey(key, encoding) {
      if (typeof key === 'string') return new SecretKeyObject(Buffer.from(key, encoding));
      if (!ArrayBuffer.isView(key) && !isAnyArrayBuffer(key)) wrongType('key', 'an instance of ArrayBuffer, Buffer, TypedArray, or DataView', key);
      return new SecretKeyObject(bytesOf(key));
    },
    generateKey,
    generateKeySync: function generateKeySync(type, options) { return makeKey(needAlgorithmLength(type, options)); },
    randomFillSync: function randomFillSync(buffer, offset, size) {
      host.fillRandom(fillRange(buffer, offset, size));
      return buffer;
    },
    randomFill: function randomFill(buffer, offset, size, callback) {
      if (typeof offset === 'function') { callback = offset; offset = size = undefined; }
      else if (typeof size === 'function') { callback = size; size = undefined; }
      needFunction(callback, 'callback');
      const range = fillRange(buffer, offset, size);
      later(() => { host.fillRandom(range); return buffer; }, callback);
    },
    randomBytes: function randomBytes(size, callback) {
      if (typeof size !== 'number') wrongType('size', 'of type number', size);
      if (!(size >= 0 && size <= 2147483647)) outOfRange('size', '>= 0 && <= 2147483647', size);
      if (callback !== undefined) needFunction(callback, 'callback');
      const make = () => {
        const bytes = Buffer.alloc(Math.floor(size));
        host.fillRandom(bytesOf(bytes));
        return bytes;
      };
      if (callback === undefined) return make();
      later(make, callback);
      return undefined;
    },
    randomInt: function randomInt(min, max, callback) {
      const single = max === undefined || typeof max === 'function';
      if (single) { callback = max; max = min; min = 0; }
      if (callback !== undefined) needFunction(callback, 'callback');
      if (!Number.isSafeInteger(min)) wrongType('min', 'a safe integer', min);
      if (!Number.isSafeInteger(max)) wrongType('max', 'a safe integer', max);
      if (max <= min) outOfRange('max', `greater than the value of "min" (${min})`, max);
      const range = max - min;
      if (range > RANDOM_SPAN) outOfRange(single ? 'max' : 'max - min', `<= ${RANDOM_SPAN}`, grouped(range));
      if (callback === undefined) return min + randomBelow(range);
      later(() => min + randomBelow(range), callback);
      return undefined;
    },
    timingSafeEqual: function timingSafeEqual(a, b) {
      for (const [value, name] of [[a, 'buf1'], [b, 'buf2']]) {
        if (!ArrayBuffer.isView(value) && !isAnyArrayBuffer(value)) {
          fail(TypeError, 'ERR_INVALID_ARG_TYPE', `The "${name}" argument must be an instance of ArrayBuffer, Buffer, TypedArray, or DataView.`);
        }
      }
      if (a.byteLength !== b.byteLength) fail(RangeError, 'ERR_CRYPTO_TIMING_SAFE_EQUAL_LENGTH', 'Input buffers must have the same byte length');
      return host.timingSafeEqual(bytesOf(a), bytesOf(b)) === true;
    },
    randomUUIDv7: function randomUUIDv7(options) { return bunApi.randomUUIDv7(undefined, options && options.timestamp); },
    // Only what createCipheriv can run.
    getCiphers: function getCiphers() { return host.cipherNames.slice().sort(); },
    getCurves: function getCurves() { return host.curveNames.slice(); },
    getCipherInfo: function getCipherInfo(nameOrNid, options) {
      if (typeof nameOrNid !== 'string' && typeof nameOrNid !== 'number') wrongType('nameOrNid', 'of type string or number', nameOrNid);
      const wanted = typeof nameOrNid === 'string' ? nameOrNid.toLowerCase() : undefined;
      const found = Object.keys(CIPHER_MODES).find(name => name === wanted || CIPHER_MODES[name][0] === nameOrNid);
      if (!found) return undefined;
      const [nid, blockSize, ivLength, keyLength] = CIPHER_MODES[found];
      const mode = found.slice(-3);
      let iv = ivLength;
      if (options !== undefined) {
        needObject(options, 'options');
        if (options.keyLength !== undefined) needInteger(options.keyLength, 'options.keyLength', 0, 2147483647);
        if (options.ivLength !== undefined) needInteger(options.ivLength, 'options.ivLength', 0, 2147483647);
        if (options.keyLength !== undefined && options.keyLength !== keyLength) return undefined;
        if (options.ivLength !== undefined) {
          if (mode === 'gcm' ? options.ivLength === 0 : options.ivLength !== ivLength) return undefined;
          iv = options.ivLength;
        }
      }
      const name = mode === 'gcm' ? found.replace('aes-', 'id-aes') : found;
      return { mode, name, nid, blockSize, ivLength: iv, keyLength };
    },
    getFips: function getFips() { return 0; },
    setFips: function setFips(value) {
      if (value) fail(Error, 'ERR_CRYPTO_FIPS_UNAVAILABLE', 'Cannot set FIPS mode in a non-FIPS build.');
    },
    secureHeapUsed: function secureHeapUsed() {},
  });
  for (const name of ['pseudoRandomBytes', 'prng', 'rng']) cryptoApi[name] = cryptoApi.randomBytes;
  Object.defineProperty(cryptoApi, 'fips', { get: cryptoApi.getFips, set: cryptoApi.setFips, enumerable: true, configurable: true });

  // ---- Web Crypto globals ----
  const integerArrays = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, BigInt64Array, BigUint64Array];
  function getRandomValues(array) {
    if (!integerArrays.some(type => array instanceof type))
      throw new DOMException('The data argument must be an integer-type TypedArray', 'TypeMismatchError');
    host.fillRandom(bytesOf(array));
    return array;
  }
  const illegal = () => fail(TypeError, 'ERR_ILLEGAL_CONSTRUCTOR', 'Illegal constructor');
  if (typeof globalThis.Crypto !== 'function') {
    class SubtleCrypto { constructor() { illegal(); } }
    for (const name of Object.keys(subtle)) Object.defineProperty(SubtleCrypto.prototype, name, { value: subtle[name], writable: true, enumerable: true, configurable: true });
    Object.defineProperty(SubtleCrypto.prototype, Symbol.toStringTag, { value: 'SubtleCrypto', configurable: true });
    const instance = Object.create(SubtleCrypto.prototype);
    class Crypto {
      constructor() { illegal(); }
      get subtle() { return instance; }
    }
    for (const [name, value] of Object.entries({
      getRandomValues,
      randomUUID: cryptoApi.randomUUID,
      timingSafeEqual: cryptoApi.timingSafeEqual,
    })) Object.defineProperty(Crypto.prototype, name, { value, writable: true, enumerable: true, configurable: true });
    Object.defineProperty(Crypto.prototype, Symbol.toStringTag, { value: 'Crypto', configurable: true });
    const webcrypto = Object.create(Crypto.prototype);
    for (const [name, value] of Object.entries({ Crypto, SubtleCrypto, crypto: webcrypto }))
      Object.defineProperty(globalThis, name, { value, writable: true, enumerable: true, configurable: true });
    Object.assign(cryptoApi, { webcrypto, subtle: instance });
  }
  cryptoApi.getRandomValues = function(array) { return getRandomValues(array); };

  // ---- process: credentials ----
  function identifier(value, group, name = 'id') {
    if (typeof value === 'number') {
      needInteger(value, name, 0, 2147483647);
      return value;
    }
    if (typeof value !== 'string') wrongType(name, 'of type number or string', value);
    const found = native.lookup(utf8(value), group ? 1 : 0);
    if (found === -1) fail(Error, 'ERR_UNKNOWN_CREDENTIAL', `${group ? 'Group' : 'User'} identifier does not exist: ${value}`);
    return found >>> 0;
  }
  const credentials = {};
  for (const [which, name] of ['setuid', 'seteuid', 'setgid', 'setegid'].entries()) {
    credentials[name] = {
      [name](id) {
        const errno = native.set(which, identifier(id, which > 1));
        if (errno !== 0) throw credentialError(errno, name);
        return 0;
      },
    }[name];
  }
  credentials.setgroups = function setgroups(groups) {
    if (!Array.isArray(groups)) wrongType('groups', 'an instance of Array', groups);
    const ids = Uint32Array.from(groups, (group, index) => identifier(group, true, `groups[${index}]`));
    const errno = native.setgroups(bytesOf(ids));
    if (errno !== 0) throw credentialError(errno, 'setgid');
    return 0;
  };
  credentials.initgroups = function initgroups(user, extraGroup) {
    if (typeof user === 'number') fail(Error, 'ERR_FEATURE_UNAVAILABLE_ON_PLATFORM', 'initgroups needs a user name');
    if (typeof user !== 'string') wrongType('user', 'of type number or string', user);
    const errno = native.initgroups(utf8(user), identifier(extraGroup, true, 'extraGroup'));
    if (errno !== 0) throw credentialError(errno, 'initgroups');
    return 0;
  };
  if (process.platform !== 'win32') missing(process, credentials);

  // ---- process: the rest ----
  function terminated(list) { return utf8(list.map(text => `${text}\0`).join('')); }
  let warnedExecve = false;
  let title = process.argv0 || process.execPath;
  const emptyList = [];
  missing(process, {
    isBun: true,
    browser: false,
    connected: false,
    debugPort: 9229,
    _exiting: false,
    moduleLoadList: [],
    _preload_modules: [],
    execve(execPath, args = [], env = process.env) {
      needString(execPath, 'execPath');
      if (!Array.isArray(args)) wrongType('args', 'an instance of Array', args);
      args.forEach((text, index) => {
        if (typeof text !== 'string' || text.includes('\0')) invalidValue(`args[${index}]`, text, 'must be a string without null bytes');
      });
      needObject(env, 'env');
      const pairs = Object.entries(env);
      for (const [key, value] of pairs) {
        if (typeof value !== 'string' || key.includes('\0') || value.includes('\0'))
          invalidValue('env', env, 'must be an object with string keys and values without null bytes');
      }
      if (!warnedExecve) {
        warnedExecve = true;
        process.emitWarning('process.execve is an experimental feature and might change at any time', 'ExperimentalWarning');
      }
      const errno = native.execve(utf8(execPath), terminated(args), terminated(pairs.map(([key, value]) => `${key}=${value}`)));
      const [code, message] = strerror(errno);
      fail(Error, code, `${code}, ${message} '${execPath}'`, { errno, syscall: 'execve', path: execPath });
    },
    threadCpuUsage(previous) {
      const now = { user: native.thread_cpu(0), system: native.thread_cpu(1) };
      if (previous === undefined) return now;
      needObject(previous, 'prevValue');
      for (const key of ['user', 'system']) {
        if (typeof previous[key] !== 'number') wrongType(`prevValue.${key}`, 'of type number', previous[key]);
        if (!(previous[key] >= 0 && previous[key] <= Number.MAX_SAFE_INTEGER))
          fail(RangeError, 'ERR_INVALID_ARG_VALUE', `The property 'prevValue.${key}' is invalid. Received ${previous[key]}`);
      }
      return { user: now.user - previous.user, system: now.system - previous.system };
    },
    reallyExit(code) { native.exit(Number(code ?? process.exitCode ?? 0) | 0); },
    openStdin() {
      process.stdin.resume();
      return process.stdin;
    },
    ref(value) { if (value) (value[Symbol.for('nodejs.ref')] || value.ref)?.call(value); },
    unref(value) { if (value) (value[Symbol.for('nodejs.unref')] || value.unref)?.call(value); },
    _kill(pid, signal) {
      try { process.kill(pid, signal); }
      catch (error) { return Math.abs(error.errno) || 1; }
      return 0;
    },
    _rawDebug(...args) { fs.writeSync(2, `${util.format(...args)}\n`); },
    // Bun has no list of these either and answers with an empty array.
    _getActiveHandles() { return emptyList.slice(); },
    _getActiveRequests() { return emptyList.slice(); },
    getActiveResourcesInfo() { return emptyList.slice(); },
    loadEnvFile(path = '.env') {
      const file = path instanceof URL ? builtins.url.fileURLToPath(path) : path;
      needString(file, 'path');
      for (const [key, value] of Object.entries(util.parseEnv(fs.readFileSync(file, 'utf8'))))
        if (process.env[key] === undefined) process.env[key] = value;
    },
    setSourceMapsEnabled(enabled) {
      if (typeof enabled !== 'boolean') wrongType('enabled', 'of type boolean', enabled);
    },
  });
  if (Object.getOwnPropertyDescriptor(process, 'title')?.value === undefined) {
    Object.defineProperty(process, 'title', {
      get() { return title; },
      set(value) { title = String(value); },
      enumerable: true,
      configurable: true,
    });
  }
  if (process.finalization === undefined) {
    let entries = [];
    let installed = false;
    const run = event => {
      for (const entry of entries.filter(each => each.event === event)) {
        entries.splice(entries.indexOf(entry), 1);
        const value = entry.reference.deref();
        if (value !== undefined) entry.callback(value, event);
      }
    };
    const add = event => (reference, callback) => {
      if (reference === null || (typeof reference !== 'object' && typeof reference !== 'function')) wrongType('obj', 'of type object', reference);
      needFunction(callback, 'fn');
      if (!installed) {
        installed = true;
        process.on('beforeExit', () => run('beforeExit'));
        process.on('exit', () => run('exit'));
      }
      entries.push({ event, callback, reference: new WeakRef(reference) });
    };
    const finalization = {
      register: add('exit'),
      registerBeforeExit: add('beforeExit'),
      unregister(reference) { entries = entries.filter(entry => entry.reference.deref() !== reference); },
    };
    Object.defineProperty(finalization.register, 'name', { value: 'register' });
    Object.defineProperty(finalization.registerBeforeExit, 'name', { value: 'registerBeforeExit' });
    process.finalization = finalization;
  }

  // ---- Exit codes ----
  let exitCode;
  Object.defineProperty(process, 'exitCode', {
    get() { return exitCode; },
    set(value) {
      if (value === undefined || value === null) { exitCode = undefined; return; }
      const number = typeof value === 'string' && value.trim() !== '' ? Number(value) : value;
      if (typeof number !== 'number' || (Number.isNaN(number) && typeof value === 'string')) wrongType('code', 'of type number', value);
      if (!Number.isInteger(number)) outOfRange('code', 'an integer', value);
      exitCode = number & 255;
    },
    enumerable: true, configurable: true,
  });
  const leave = process.exit;
  process.exit = function exit(code) {
    if (code !== undefined && code !== null) process.exitCode = code;
    if (!process._exiting) {
      process._exiting = true;
      try { process.emit('exit', exitCode || 0); }
      catch (error) {
        // What a listener throws ends the process at once; the caller of exit() never sees it.
        fs.writeSync(2, `${util.inspect(error)}\n`);
        exitCode = 1;
      }
    }
    leave(exitCode || 0);
  };

  // ---- Globals ----
  function readLine() {
    const bytes = [];
    const one = Buffer.alloc(1);
    for (;;) {
      let count;
      try { count = fs.readSync(0, one, 0, 1, null); }
      catch (error) {
        if (error.code === 'EAGAIN') { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5); continue; }
        if (error.code !== 'EOF') throw error;
        count = 0;
      }
      if (count === 0) return bytes.length === 0 ? null : Buffer.from(bytes).toString('utf8');
      if (one[0] === 10) break;
      bytes.push(one[0]);
    }
    if (bytes[bytes.length - 1] === 13) bytes.pop();
    return Buffer.from(bytes).toString('utf8');
  }
  const say = text => { fs.writeSync(1, text); };
  function globalFunction(name, value) {
    if (typeof globalThis[name] !== 'function') Object.defineProperty(globalThis, name, { value, writable: true, enumerable: true, configurable: true });
  }
  globalFunction('alert', function alert(message) {
    say(`${message === undefined ? 'Alert' : message} [Enter] `);
    readLine();
  });
  globalFunction('confirm', function confirm(message) {
    say(`${message === undefined ? 'Confirm' : message} [y/N] `);
    const answer = readLine();
    return answer === 'y' || answer === 'Y';
  });
  globalFunction('prompt', function prompt(message, initial) {
    say(`${message === undefined ? 'Prompt' : message} ${initial === undefined || initial === null ? '' : `[${initial}] `}`);
    const answer = readLine();
    if (answer === null) return null;
    if (answer !== '') return answer;
    return initial === undefined || initial === null ? null : String(initial);
  });
  globalFunction('reportError', function reportError(error) {
    if (process.listenerCount('uncaughtException') > 0) process.emit('uncaughtException', error, 'uncaughtException');
    // Uncaught, but the caller keeps running first.
    else globalThis.queueMicrotask(() => { throw error; });
  });
  if (globalThis.navigator === undefined) {
    const { arch, platform } = process;
    const names = { darwin: 'MacIntel', win32: 'Win32', linux: arch === 'arm64' ? 'Linux aarch64' : 'Linux x86_64' };
    const cores = builtins.os.availableParallelism ? builtins.os.availableParallelism() : builtins.os.cpus().length;
    const navigator = Object.defineProperty({}, Symbol.toStringTag, { value: 'Navigator', configurable: true });
    for (const [name, value] of [['userAgent', `Bun/${bunApi.version}`], ['platform', names[platform] || platform], ['hardwareConcurrency', cores]])
      Object.defineProperty(navigator, name, { get: () => value, enumerable: true, configurable: true });
    Object.defineProperty(globalThis, 'navigator', { value: navigator, writable: true, enumerable: true, configurable: true });
  }
  if (globalThis.self === undefined) {
    Object.defineProperty(globalThis, 'self', {
      get() { return globalThis; },
      set(value) { Object.defineProperty(globalThis, 'self', { value, writable: true, enumerable: true, configurable: true }); },
      enumerable: true,
      configurable: true,
    });
  }
  for (const [name, size] of [['ByteLengthQueuingStrategy', chunk => chunk.byteLength], ['CountQueuingStrategy', () => 1]]) {
    globalFunction(name, {
      [name]: class {
        #highWaterMark;
        constructor(init) {
          if (arguments.length === 0) throw new TypeError('Not enough arguments');
          if (init !== null && init !== undefined && !isObject(init) && typeof init !== 'function') throw new TypeError('The QueuingStrategyInit argument must be an object');
          if (!init || init.highWaterMark === undefined) throw new TypeError("QueuingStrategyInit requires a 'highWaterMark' member");
          this.#highWaterMark = Number(init.highWaterMark);
        }
        get highWaterMark() { return this.#highWaterMark; }
        get size() { return size; }
      },
    }[name]);
  }

  // ---- node:util, node:stream and node:url leftovers ----
  missing(util, {
    _extend(target, source) {
      if (!isObject(source)) return target;
      for (const key of Object.keys(source)) target[key] = source[key];
      return target;
    },
    isArray: Array.isArray,
    isBoolean(value) { return typeof value === 'boolean'; },
    isBuffer(value) { return Buffer.isBuffer(value); },
    isDate(value) { return types.isDate(value); },
    isError(value) { return types.isNativeError(value) || value instanceof Error; },
    isFunction(value) { return typeof value === 'function'; },
    isNull(value) { return value === null; },
    isNullOrUndefined(value) { return value === null || value === undefined; },
    isNumber(value) { return typeof value === 'number'; },
    isObject(value) { return isObject(value); },
    isPrimitive(value) { return value === null || (typeof value !== 'object' && typeof value !== 'function'); },
    isRegExp(value) { return types.isRegExp(value); },
    isString(value) { return typeof value === 'string'; },
    isSymbol(value) { return typeof value === 'symbol'; },
    isUndefined(value) { return value === undefined; },
    log(...args) {
      const now = new Date();
      const pad = value => String(value).padStart(2, '0');
      const month = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'][now.getMonth()];
      globalThis.console.log('%s - %s', `${now.getDate()} ${month} ${[now.getHours(), now.getMinutes(), now.getSeconds()].map(pad).join(':')}`, util.format(...args));
    },
    _errnoException(errno, syscall, original) {
      const name = util.getSystemErrorName(errno);
      const error = new Error(`${syscall} ${name}${original ? ` ${original}` : ''}`);
      return Object.assign(error, { errno, code: name, syscall });
    },
    convertProcessSignalToExitCode(signal) {
      const number = builtins.os.constants.signals[signal];
      if (number === undefined) invalidValue('signalCode', signal);
      return 128 + number;
    },
  });
  const { stream } = builtins;
  if (stream) {
    missing(stream, {
      _isArrayBufferView: ArrayBuffer.isView,
      _isUint8Array: types.isUint8Array,
      _uint8ArrayToBuffer(chunk) { return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength); },
      eos: stream.finished,
    });
  }
  if (builtins.url) {
    missing(builtins.url, {
      fileURLToPathBuffer(input) {
        const address = typeof input === 'string' ? new URL(input) : input;
        // Validates the address; the path is then decoded byte by byte.
        builtins.url.fileURLToPath(new URL(address.href.replace(/%[89a-f][0-9a-f]/gi, 'x')));
        return Buffer.from(address.pathname.replace(/%([0-9a-f]{2})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16))), 'latin1');
      },
    });
  }

  // ---- Bun ----
  const NAMESPACES = { dns: 0x10, url: 0x11, oid: 0x12, x500: 0x14 };
  function uuidBytes(namespace) {
    if (typeof namespace !== 'string') {
      if (!ArrayBuffer.isView(namespace) && !isAnyArrayBuffer(namespace))
        fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'namespace must be a string, ArrayBuffer or ArrayBufferView');
      const bytes = bytesOf(namespace);
      if (bytes.length !== 16) fail(TypeError, 'ERR_INVALID_ARG_VALUE', 'Namespace must be exactly 16 bytes');
      return bytes;
    }
    const known = NAMESPACES[namespace.toLowerCase()];
    if (known !== undefined) return Buffer.from(`6ba7b8${known.toString(16)}9dad11d180b400c04fd430c8`, 'hex');
    if (!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(namespace)) fail(TypeError, 'ERR_INVALID_ARG_VALUE', 'Invalid UUID format for namespace');
    return Buffer.from(namespace.replaceAll('-', ''), 'hex');
  }
  function matches(expected, actual) {
    if (!isObject(expected)) return Object.is(expected, actual);
    if (!isObject(actual)) return false;
    if (Array.isArray(expected) || Array.isArray(actual)) {
      return Array.isArray(expected) && Array.isArray(actual) && expected.length === actual.length && expected.every((value, index) => matches(value, actual[index]));
    }
    const prototype = Object.getPrototypeOf(expected);
    if (prototype !== Object.prototype && prototype !== null) return bunApi.deepEquals(expected, actual);
    return Reflect.ownKeys(expected).every(key => key in actual && matches(expected[key], actual[key]));
  }
  missing(bunApi, {
    get cwd() { return process.cwd(); },
    origin: '',
    isStandaloneExecutable: false,
    enableANSIColors: Boolean(!process.env.NO_COLOR && (process.env.FORCE_COLOR ? process.env.FORCE_COLOR !== '0' : process.stdout && process.stdout.isTTY)),
    version_with_sha: `v${bunApi.version} (${String(bunApi.revision).slice(0, 9)})`,
    fetch(input, init) { return globalThis.fetch(input, init); },
    shrink() { bunApi.gc(true); },
    randomUUIDv5(name, namespace, encoding) {
      if (typeof name !== 'string' && !ArrayBuffer.isView(name) && !isAnyArrayBuffer(name))
        fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'name must be a string, ArrayBuffer or ArrayBufferView');
      const hash = cryptoApi.createHash('sha1').update(uuidBytes(namespace)).update(typeof name === 'string' ? name : bytesOf(name)).digest();
      const bytes = hash.subarray(0, 16);
      bytes[6] = (bytes[6] & 0x0f) | 0x50;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      if (encoding === 'buffer') return Buffer.from(bytes);
      if (encoding !== undefined && encoding !== 'hex') return bytes.toString(encoding);
      return bytes.toString('hex').replace(/^(.{8})(.{4})(.{4})(.{4})/, '$1-$2-$3-$4-');
    },
    deepMatch(subset, object) {
      if (!isObject(subset) || !isObject(object)) throw new TypeError('Expected 2 objects to match');
      return matches(subset, object);
    },
    async readableStreamToBlob(stream) { return new Blob([await bunApi.readableStreamToBytes(stream)]); },
    async readableStreamToFormData(stream, boundary) {
      const type = boundary === undefined ? 'application/x-www-form-urlencoded'
        : `multipart/form-data; boundary=${typeof boundary === 'string' ? boundary : Buffer.from(bytesOf(boundary)).toString()}`;
      return new Response(stream, { headers: { 'content-type': type } }).formData();
    },
  });
  function formatSize(value) {
    if (value === 0) return '0 KB';
    if (value < 512) return `${value} bytes`;
    const magnitude = Math.min(Math.floor(Math.floor(Math.log2(value)) / 9), 8);
    if (magnitude === 0) return `${(value / 1000).toFixed(2)} KB`;
    const scaled = value / 1000 ** magnitude;
    return `${scaled.toFixed(scaled - Math.trunc(scaled) <= 0.1 ? 1 : 2)} ${' KMGTPEZY'[magnitude]}B`;
  }
  const { Archive, archiveBytes } = host.archiveFactory({
    fs, path: builtins.path, zlib: builtins.zlib, Buffer, Blob, File, Glob: bunApi.Glob, blobBytes: host.blobBytes, formatSize, isAnyArrayBuffer,
  });
  missing(bunApi, { Archive });
  const { write } = bunApi;
  bunApi.write = function(destination, input, options) {
    return write.call(bunApi, destination, archiveBytes(input) || input, options);
  };
  Object.defineProperty(bunApi.write, 'name', { value: 'write' });
  // Sleeping holds the thread, not a processor.
  bunApi.sleepSync = function sleepSync(ms) {
    if (typeof ms !== 'number') fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'milliseconds must be a number');
    if (ms < 0) fail(TypeError, 'ERR_INVALID_ARG_TYPE', `argument to sleepSync must not be negative, got ${ms}`);
    if (ms > 0) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
  };
};
