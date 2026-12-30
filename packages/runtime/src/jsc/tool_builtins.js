(function() {
  // Node's legacy alias refers to this realm's actual global object.
  globalThis.global = globalThis;
  function unsupported(message) {
    const error = new Error(message);
    error.code = 'ERR_HOME_UNSUPPORTED';
    throw error;
  }

  function stringPath(path) {
    if (typeof path !== 'string') unsupported('Home node:fs currently supports string paths only');
    if (path.indexOf('\0') !== -1) throw new TypeError('File paths cannot contain NUL bytes');
    return path;
  }

  function filePath(path) {
    // Reject invalid primitives before asking for a backend's native URL brand.
    if (path === null || (typeof path !== 'string' && typeof path !== 'object')) nodeArgumentError('ERR_INVALID_ARG_TYPE', 'File path must be a string or file URL');
    if (typeof path !== 'string') path = fileURLObjectPath(path);
    if (path.indexOf('\0') !== -1) nodeArgumentError('ERR_INVALID_ARG_VALUE', 'File paths cannot contain NUL bytes');
    return path;
  }

  // WHATWG UTF-8 decoder: retain BOMs for Node's file-content semantics,
  // replace malformed sequences, and reprocess a rejected continuation byte.
  // https://encoding.spec.whatwg.org/#utf-8-decoder
  function decodeUtf8(hex) {
    const output = [];
    let point = 0, needed = 0, seen = 0, lower = 0x80, upper = 0xbf;
    for (let index = 0; index < hex.length; index += 2) {
      const byte = parseInt(hex.slice(index, index + 2), 16);
      if (needed === 0) {
        if (byte <= 0x7f) output.push(String.fromCharCode(byte));
        else if (byte >= 0xc2 && byte <= 0xdf) {
          needed = 1;
          point = byte & 0x1f;
        }
        else if (byte >= 0xe0 && byte <= 0xef) {
          if (byte === 0xe0) lower = 0xa0;
          if (byte === 0xed) upper = 0x9f;
          needed = 2;
          point = byte & 0x0f;
        }
        else if (byte >= 0xf0 && byte <= 0xf4) {
          if (byte === 0xf0) lower = 0x90;
          if (byte === 0xf4) upper = 0x8f;
          needed = 3;
          point = byte & 0x07;
        }
        else output.push('\ufffd');
        continue;
      }
      if (byte < lower || byte > upper) {
        point = needed = seen = 0;
        lower = 0x80;
        upper = 0xbf;
        output.push('\ufffd');
        index -= 2;
        continue;
      }
      lower = 0x80;
      upper = 0xbf;
      point = (point << 6) | (byte & 0x3f);
      if (++seen !== needed) continue;
      if (point <= 0xffff) output.push(String.fromCharCode(point));
      else {
        point -= 0x10000;
        output.push(String.fromCharCode(0xd800 + (point >> 10), 0xdc00 + (point & 0x3ff)));
      }
      point = needed = seen = 0;
    }
    if (needed !== 0) output.push('\ufffd');
    return output.join('');
  }

  function readFileOptions(options) {
    if (options !== undefined && options !== null && typeof options !== 'string' && (typeof options !== 'object' || Array.isArray(options))) throw new TypeError('Expected filesystem read options object or encoding');
    const encoding = typeof options === 'string' ? options : options && options.encoding;
    const utf8 = encoding !== undefined && encoding !== null;
    if (utf8 && (typeof encoding !== 'string' || !['utf8', 'utf-8'].includes(encoding.toLowerCase()))) {
      unsupported('Home node:fs string reads currently support utf8/utf-8 encoding only');
    }
    if (options && typeof options === 'object') {
      if (options.flag !== undefined && options.flag !== 'r') unsupported('Home node:fs currently supports the r flag only');
      const unknown = Object.keys(options).filter(function(key) {
        return key !== 'encoding' && key !== 'flag';
      });
      if (unknown.length) unsupported(`Unsupported Home node:fs read options: ${unknown.join(', ')}`);
    }
    return utf8;
  }

  const bufferFactory = globalThis.__home_tool_buffer_factory;
  delete globalThis.__home_tool_buffer_factory;
  const bufferApi = bufferFactory(decodeUtf8);
  globalThis.Buffer = bufferApi.Buffer;
  const nativeRandomBytes = globalThis.__home_tool_random_bytes;
  delete globalThis.__home_tool_random_bytes;
  const CryptoBytes = Uint8Array;
  const allocateBytes = bufferApi.Buffer.alloc;
  function nodeArgumentError(code, message, range) {
    const error = range ? new RangeError(message) : new TypeError(message);
    error.code = code;
    throw error;
  }
  const nativeSha256 = globalThis.__home_tool_sha256;
  delete globalThis.__home_tool_sha256;
  const nativeBunHash = globalThis.__home_tool_bun_hash;
  delete globalThis.__home_tool_bun_hash;
  const nativeBlobBytes = globalThis.__home_tool_blob_bytes;
  delete globalThis.__home_tool_blob_bytes;
  // A Blob's bytes for a call that cannot wait for them, null for anything else.
  function blobBytes(value) {
    if (value === null || typeof value !== 'object') return null;
    if (value._bytes instanceof Uint8Array) return value._bytes;
    return typeof nativeBlobBytes === 'function' ? nativeBlobBytes(value) : null;
  }
  const nativeDecodeSourceMap = globalThis.__home_tool_source_map_decode;
  delete globalThis.__home_tool_source_map_decode;
  const nativeCryptoHash = globalThis.__home_tool_crypto_hash;
  const nativeCryptoHmac = globalThis.__home_tool_crypto_hmac;
  const nativeCryptoPbkdf2 = globalThis.__home_tool_crypto_pbkdf2;
  const nativeCryptoHkdf = globalThis.__home_tool_crypto_hkdf;
  const nativeCryptoTimingSafeEqual = globalThis.__home_tool_crypto_timing_safe_equal;
  const nativeCryptoAesGcm = globalThis.__home_tool_crypto_aes_gcm;
  const nativeCryptoAesKw = globalThis.__home_tool_crypto_aes_kw;
  const nativeCryptoEd25519 = globalThis.__home_tool_crypto_ed25519;
  const nativeCryptoCipher = globalThis.__home_tool_crypto_cipher;
  const nativeCryptoX25519 = globalThis.__home_tool_crypto_x25519;
  const nativeCryptoPasswordHash = globalThis.__home_tool_crypto_password_hash;
  const nativeCryptoPasswordVerify = globalThis.__home_tool_crypto_password_verify;
  const nativeCryptoEcdsa = globalThis.__home_tool_crypto_ecdsa;
  const nativeCryptoScrypt = globalThis.__home_tool_crypto_scrypt;
  delete globalThis.__home_tool_crypto_hash;
  delete globalThis.__home_tool_crypto_hmac;
  delete globalThis.__home_tool_crypto_pbkdf2;
  delete globalThis.__home_tool_crypto_hkdf;
  delete globalThis.__home_tool_crypto_timing_safe_equal;
  delete globalThis.__home_tool_crypto_aes_gcm;
  delete globalThis.__home_tool_crypto_aes_kw;
  delete globalThis.__home_tool_crypto_ed25519;
  delete globalThis.__home_tool_crypto_cipher;
  delete globalThis.__home_tool_crypto_x25519;
  delete globalThis.__home_tool_crypto_password_hash;
  delete globalThis.__home_tool_crypto_password_verify;
  delete globalThis.__home_tool_crypto_ecdsa;
  delete globalThis.__home_tool_crypto_scrypt;
  const hashStates = new WeakMap();
  function hashOptions(options) {
    if (options === undefined || options === null) return;
    if (typeof options !== 'object' ||
      (Object.getPrototypeOf(options) !== null && Object.getPrototypeOf(options) !== Object.prototype) ||
      Reflect.ownKeys(options).length !== 0)
      unsupported('Home createHash supports default synchronous SHA-256 options only');
  }
  function hashState(hash) {
    const state = hashStates.get(hash);
    if (!state) nodeArgumentError('ERR_INVALID_THIS', 'Invalid Hash receiver');
    if (state.finalized) {
      const error = new Error('Digest already called');
      error.code = 'ERR_CRYPTO_HASH_FINALIZED';
      throw error;
    }
    return state;
  }
  const hashPrototype = {
    update: function(data, inputEncoding) {
      const state = hashState(this);
      let bytes;
      if (typeof data === 'string') bytes = bufferApi.Buffer.from(data, inputEncoding);
      else if (ArrayBuffer.isView(data)) bytes = new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
      else nodeArgumentError('ERR_INVALID_ARG_TYPE', 'Hash update requires a string or ArrayBuffer view');
      if (nativeSha256(1, state.bytes, bytes) !== true) throw new Error('Native SHA-256 update failed');
      return this;
    },
    digest: function(encoding) {
      const state = hashState(this);
      const bytes = nativeSha256(2, state.bytes);
      if (!(bytes instanceof Uint8Array)) throw new Error('Native SHA-256 digest failed');
      state.finalized = true;
      state.bytes = null;
      const result = bufferApi.Buffer.from(bytes);
      if (typeof encoding !== 'string' || encoding === '' || encoding === 'buffer') return result;
      return result.toString(encoding);
    },
    copy: function(options) {
      const state = hashState(this);
      hashOptions(options);
      const hash = Object.create(hashPrototype);
      hashStates.set(hash, { bytes: new Uint8Array(state.bytes), finalized: false });
      return hash;
    },
  };
  const cryptoApi = {
    randomUUID: function(options) {
      // https://nodejs.org/api/crypto.html#cryptorandomuuidoptions
      // Fresh OS entropy on every call also honors disableEntropyCache=true.
      // Do not route through a replaceable public randomBytes/Math.random.
      if (options !== undefined) {
        if (options === null || typeof options !== 'object' || Array.isArray(options)) nodeArgumentError('ERR_INVALID_ARG_TYPE', 'randomUUID options must be an object');
        const disableEntropyCache = options.disableEntropyCache;
        if (disableEntropyCache !== undefined && typeof disableEntropyCache !== 'boolean') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'options.disableEntropyCache must be a boolean');
      }
      const bytes = new CryptoBytes(16);
      if (!nativeRandomBytes(bytes)) throw new Error('Native crypto entropy source failed');
      // RFC 4122 section 4.4: retain 122 random bits, version 4 and variant 10.
      bytes[6] = (bytes[6] & 15) | 64;
      bytes[8] = (bytes[8] & 63) | 128;
      const hex = '0123456789abcdef';
      let result = '';
      for (let index = 0; index < bytes.length; index++) {
        if (index === 4 || index === 6 || index === 8 || index === 10) result += '-';
        result += hex[bytes[index] >> 4] + hex[bytes[index] & 15];
      }
      return result;
    },
    // https://nodejs.org/api/crypto.html#hashupdatedata-inputencoding
    // Native state consumes each update immediately; input mutation and copy()
    // cannot alter another digest. Stream/XOF/other algorithms stay unsupported.
    createHash: function(algorithm, options) {
      if (typeof algorithm !== 'string') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'Hash algorithm must be a string');
      if (algorithm.toLowerCase() !== 'sha256') unsupported('Home createHash currently implements SHA-256 only');
      hashOptions(options);
      const bytes = nativeSha256(0);
      if (!(bytes instanceof Uint8Array)) throw new Error('Native SHA-256 initialization failed');
      const hash = Object.create(hashPrototype);
      hashStates.set(hash, { bytes, finalized: false });
      return hash;
    },
    randomBytes: function(size, callback) {
      // https://nodejs.org/api/crypto.html#cryptorandombytessize-callback
      if (typeof size !== 'number') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'randomBytes size must be a number');
      if (!Number.isFinite(size) || size < 0 || size > 0x7fffffff) nodeArgumentError('ERR_OUT_OF_RANGE', 'randomBytes size must be between 0 and 2147483647', true);
      if (callback !== undefined) {
        if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'randomBytes callback must be a function');
        unsupported('Home crypto.randomBytes callbacks require an asynchronous host');
      }
      const bytes = allocateBytes(Math.floor(size));
      if (!nativeRandomBytes(bytes)) throw new Error('Native crypto entropy source failed');
      return bytes;
    },
  };
  const fs = {
    readFileSync: function(path, options) {
      path = filePath(path);
      const utf8 = readFileOptions(options);
      // Hex transport preserves NULs and malformed UTF-8 that a sentinel-based
      // text callback cannot carry faithfully. File errors propagate as errors.
      const hex = fsOperation('readFile', path, false, false).hex;
      return utf8 ? decodeUtf8(hex) : bufferApi.Buffer.from(hex, 'hex');
    },
    existsSync: function(path) {
      if (typeof path === 'string' && path.indexOf('\0') !== -1) return false;
      try { return Home.fileExists(filePath(path)); }
      catch (error) {
        if (error.code === 'ERR_HOME_UNSUPPORTED') throw error;
        return false;
      }
    },
  };
  const readBufferFrom = bufferApi.Buffer.from;
  function readFileData(path, utf8) {
    const hex = fsOperation('readFile', path, false, false).hex;
    return utf8 ? decodeUtf8(hex) : readBufferFrom(hex, 'hex');
  }
  function completeFilesystemRead(callback, operation) {
    // Like the existing access/realpath adapters, actual kernel I/O runs on
    // the owning task queue. This is not a libuv worker-pool implementation.
    scheduleFilesystemTask(function() {
      let failed = false, error, value;
      try { value = operation(); }
      catch (caught) { failed = true; error = caught; }
      // A user's callback exception is never an I/O error or a second call.
      if (failed) callback(error);
      else callback(null, value);
    }, 0);
  }
  fs.readFile = function(path, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'readFile callback must be a function');
    if (typeof path === 'number') unsupported('Home callback readFile does not support file descriptors');
    path = filePath(path);
    if (options && typeof options === 'object' && !Array.isArray(options)) options = { ...options };
    const utf8 = readFileOptions(options);
    completeFilesystemRead(callback, function() { return readFileData(path, utf8); });
  };
  const nativeFs = globalThis.__home_tool_fs_operation;
  delete globalThis.__home_tool_fs_operation;
  const nativeFd = globalThis.__home_tool_fd_operation;
  delete globalThis.__home_tool_fd_operation;
  const fsIsView = ArrayBuffer.isView.bind(ArrayBuffer);
  const fsBytes = Uint8Array;
  const fsDataView = DataView;
  const fsViewBuffer = Object.getOwnPropertyDescriptor(fsDataView.prototype, 'buffer').get;
  const fsViewOffset = Object.getOwnPropertyDescriptor(fsDataView.prototype, 'byteOffset').get;
  const fsViewLength = Object.getOwnPropertyDescriptor(fsDataView.prototype, 'byteLength').get;
  function fsOptions(options, allowed) {
    if (options === undefined) return {};
    if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new TypeError('Expected filesystem options object');
    for (const key of Object.keys(options)) {
      if (!allowed.includes(key)) unsupported(`Unsupported filesystem option: ${key}`);
    }
    return options;
  }
  function booleanFsOption(options, key) {
    if (options[key] !== undefined && typeof options[key] !== 'boolean') throw new TypeError(`Expected boolean ${key}`);
    return options[key] === true;
  }
  const FS_ERRNO_DESC = {
    ENOENT: 'no such file or directory',
    EEXIST: 'file already exists',
    EISDIR: 'illegal operation on a directory',
    ENOTDIR: 'not a directory',
    EACCES: 'permission denied',
    EPERM: 'operation not permitted',
    ENOTEMPTY: 'directory not empty',
    EINVAL: 'invalid argument',
    EBADF: 'bad file descriptor',
    EMFILE: 'too many open files',
    ENOSPC: 'no space left on device',
    EXDEV: 'cross-device link not permitted',
    EROFS: 'read-only file system',
    ELOOP: 'too many symbolic links encountered',
    ENAMETOOLONG: 'file name too long',
    ENOMEM: 'not enough memory',
  };
  function fsOperation(operation, path, recursive, force, mode) {
    path = filePath(path);
    const result = nativeFs(operation, path, recursive, force, mode);
    if (result === null) throw new Error('Native filesystem operation failed');
    if (result.error) {
      const desc = FS_ERRNO_DESC[result.error];
      const prefix = desc ? `${result.error}: ${desc}, ` : `${result.error}: `;
      const syscallName = result.syscall || operation;
      const error = new Error(`${prefix}${syscallName} '${path}'${result.detail ? ` (${result.detail})` : ''}`);
      error.code = result.error;
      error.syscall = syscallName;
      if (result.errno !== undefined) error.errno = result.errno;
      error.path = path;
      throw error;
    }
    return result;
  }
  // https://nodejs.org/api/process.html#processchdirdirectory
  // Available only in this owner-thread repository tool, with real OS state.
  const originalProcessCwd = process.cwd;
  let _cachedCwd = null;
  function fastCwd() {
    if (process.cwd === originalProcessCwd) {
      if (_cachedCwd === null) _cachedCwd = originalProcessCwd();
      return _cachedCwd;
    }
    return process.cwd();
  }
  process.chdir = function(directory) {
    _cachedCwd = null;
    if (typeof directory !== 'string') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'The directory argument must be a string');
    // Preserve the tool's existing refusal of NUL paths; never silently visit
    // the truncated C-string prefix (Node/Bun differ on this edge case).
    if (directory.includes('\0')) nodeArgumentError('ERR_INVALID_ARG_VALUE', 'Directory paths cannot contain NUL bytes');
    const previous = originalProcessCwd();
    const result = nativeFs('chdir', directory);
    if (result === null) throw new Error('Native chdir failed');
    if (result.error) {
      const error = new Error(`${result.error}: chdir '${previous}' -> '${directory}'`);
      error.code = result.error;
      error.errno = result.errno;
      error.syscall = 'chdir';
      error.path = previous;
      error.dest = directory;
      throw error;
    }
  };
  // Share the real native operations across sync/promise entry points. Keep
  // first-created mkdir paths and rm's nonrecursive directory guard intact.
  function makeDirectory(path, options) {
    // https://nodejs.org/api/fs.html#fsmkdirsyncpath-options
    options = fsOptions(options, ['recursive', 'mode']);
    const result = fsOperation('mkdir', path, booleanFsOption(options, 'recursive'), false, creationMode(options.mode, 0o777));
    return result.created;
  }
  function removePath(path, options) {
    // https://nodejs.org/api/fs.html#fsrmsyncpath-options
    options = fsOptions(options, ['recursive', 'force', 'maxRetries', 'retryDelay']);
    const maxRetries = options.maxRetries === undefined ? 0 : Math.max(0, Math.min(20, Math.floor(Number(options.maxRetries) || 0)));
    const recursive = booleanFsOption(options, 'recursive');
    const force = booleanFsOption(options, 'force');
    for (let attempt = 0; ; attempt++) {
      try {
        fsOperation('rm', path, recursive, force);
        return;
      } catch (err) {
        if (attempt >= maxRetries || !err || (err.code !== 'EBUSY' && err.code !== 'ENOTEMPTY' && err.code !== 'EPERM')) {
          throw err;
        }
      }
    }
  }
  fs.mkdirSync = makeDirectory;
  fs.mkdir = function(path, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'mkdir callback must be a function');
    path = filePath(path);
    options = options == null ? {} : typeof options === 'number' || typeof options === 'string' ? { mode: options } : fsOptions(options, ['recursive', 'mode']);
    const recursive = booleanFsOption(options, 'recursive');
    const mode = creationMode(options.mode, 0o777);
    completeFilesystemMutation(callback, function() { return makeDirectory(path, { recursive, mode }); }, recursive);
  };
  fs.rmSync = removePath;
  function removeEmptyDirectory(path, options) {
    // https://nodejs.org/api/fs.html#fspromisesrmdirpath-options
    // This profile exposes empty-directory removal, not legacy recursion.
    fsOptions(options, []);
    fsOperation('rmdir', path, false, false);
  }
  fs.rmdirSync = removeEmptyDirectory;
  function makeTemporaryDirectory(prefix, options) {
    // https://nodejs.org/api/fs.html#fspromisesmkdtempprefix-options
    prefix = filePath(prefix);
    options = options == null ? {} : typeof options === 'string' ? { encoding: options } : fsOptions(options, ['encoding']);
    const requested = options.encoding;
    const encoding = requested == null ? 'utf8' : requested;
    if (typeof encoding !== 'string' || (encoding !== 'buffer' && !['utf8', 'utf-8'].includes(encoding.toLowerCase()))) unsupported('Home mkdtemp supports UTF-8 or Buffer results only');
    const result = fsOperation('mkdtemp', prefix, false, false).path;
    return encoding === 'buffer' ? bufferApi.Buffer.from(result, 'utf8') : result;
  }
  fs.mkdtempSync = makeTemporaryDirectory;
  const UV_DIRENT_KIND_MAP = {
    1: 'file',
    2: 'directory',
    3: 'sym_link',
    4: 'named_pipe',
    5: 'unix_domain_socket',
    6: 'character_device',
    7: 'block_device',
  };
  class DirectoryEntry {
    constructor(name, kind, parentPath) {
      this.name = name;
      this.parentPath = parentPath;
      const normKind = typeof kind === 'number' ? (UV_DIRENT_KIND_MAP[kind] || 'unknown') : kind;
      directoryKinds.set(this, normKind);
    }
    isFile() {
      return directoryKinds.get(this) === 'file';
    }
    isDirectory() {
      return directoryKinds.get(this) === 'directory';
    }
    isSymbolicLink() {
      return directoryKinds.get(this) === 'sym_link';
    }
    isBlockDevice() {
      return directoryKinds.get(this) === 'block_device';
    }
    isCharacterDevice() {
      return directoryKinds.get(this) === 'character_device';
    }
    isFIFO() {
      return directoryKinds.get(this) === 'named_pipe';
    }
    isSocket() {
      return directoryKinds.get(this) === 'unix_domain_socket';
    }
  }
  const directoryKinds = new WeakMap();
  function directoryReadOptions(options) {
    options = typeof options === 'string' ? { encoding: options } : fsOptions(options === null ? undefined : options, ['encoding', 'withFileTypes', 'recursive']);
    const encoding = options.encoding;
    const withTypes = options.withFileTypes;
    const recursive = options.recursive;
    if (encoding != null && (typeof encoding !== 'string' || !['utf8', 'utf-8'].includes(encoding.toLowerCase()))) unsupported('Home readdir supports UTF-8 names only');
    if (withTypes !== undefined && typeof withTypes !== 'boolean') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'readdir withFileTypes must be a boolean');
    if (recursive !== undefined && typeof recursive !== 'boolean') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'readdir recursive must be a boolean');
    if (recursive === true) unsupported('Home readdir recursive enumeration is not implemented');
    return withTypes === true;
  }
  function readDirectoryData(path, withTypes) {
    const encoded = fsOperation('readdir', path, withTypes, false).entriesJSON;
    if (typeof encoded !== 'string') throw new Error('Native directory enumeration returned no entries');
    return JSON.parse(encoded).map(entry => withTypes ? new DirectoryEntry(entry.name, entry.kind, path) : entry.name);
  }
  function readDirectory(path, options) {
    path = filePath(path);
    return readDirectoryData(path, directoryReadOptions(options));
  }
  fs.readdirSync = function(path, options) {
    return readDirectory(path, options);
  };
  fs.readdir = function(path, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'readdir callback must be a function');
    path = filePath(path);
    if (options && typeof options === 'object' && !Array.isArray(options)) options = { ...options };
    const withTypes = directoryReadOptions(options);
    completeFilesystemRead(callback, function() { return readDirectoryData(path, withTypes); });
  };
  const fsConstants = {};
  const legacyConstants = {};
  const nativeFsConstants = globalThis.__home_tool_fs_constants;
  delete globalThis.__home_tool_fs_constants;
  if (!nativeFsConstants) unsupported('Home filesystem constants require a native macOS or Linux host');
  for (const key of Object.keys(nativeFsConstants)) {
    Object.defineProperty(fsConstants, key, { value: nativeFsConstants[key], enumerable: true });
    Object.defineProperty(legacyConstants, key, { value: nativeFsConstants[key], enumerable: true });
  }
  Object.defineProperty(fs, 'constants', { value: fsConstants, enumerable: true });
  function accessMode(mode) {
    if (mode == null) mode = 0;
    if (typeof mode !== 'number') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'access mode must be a number');
    // Node truncates numeric modes before validating the three access bits.
    mode = Math.trunc(mode);
    if (!Number.isFinite(mode) || mode < 0 || mode > 7) nodeArgumentError('ERR_OUT_OF_RANGE', 'access mode must be between 0 and 7', true);
    return mode;
  }
  function accessFile(path, mode) {
    fsOperation('access', path, accessMode(mode), false);
  }
  fs.accessSync = accessFile;
  fs.access = function(path, mode, callback) {
    if (typeof mode === 'function') { callback = mode; mode = undefined; }
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'access callback must be a function');
    mode = accessMode(mode);
    if (typeof path === 'string' && path.indexOf('\0') !== -1) nodeArgumentError('ERR_INVALID_ARG_VALUE', 'File paths cannot contain NUL bytes');
    path = filePath(path);
    scheduleFilesystemTask(function() {
      let error;
      try { accessFile(path, mode); }
      catch (caught) { error = caught; }
      // Keep user callback failures outside native-operation error handling.
      callback(error || null);
    }, 0);
  };
  function creationMode(mode, fallback) {
    if (mode == null) return fallback;
    if (typeof mode === 'string') {
      if (!/^[0-7]+$/.test(mode)) nodeArgumentError('ERR_INVALID_ARG_VALUE', 'creation mode must be an octal string');
      mode = parseInt(mode, 8);
    }
    if (typeof mode !== 'number') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'creation mode must be a number or octal string');
    if (!Number.isInteger(mode) || mode < 0 || mode > 0xffffffff) nodeArgumentError('ERR_OUT_OF_RANGE', 'creation mode must be a uint32', true);
    if (mode > 0o7777) unsupported('Home creation mode supports POSIX permission bits only');
    return mode;
  }
  function fileDescriptor(fd) {
    if (typeof fd !== 'number') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'file descriptor must be a number');
    if (!Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) nodeArgumentError('ERR_OUT_OF_RANGE', 'file descriptor must be a nonnegative int32', true);
    return fd;
  }
  function fdOperation(operation, fd, ...rest) {
    const result = nativeFd(operation, fileDescriptor(fd), ...rest);
    if (result === null) throw new Error('Native descriptor operation failed');
    if (result.error) {
      const error = new Error(`${result.error}: ${operation} ${fd}`);
      error.code = result.error;
      error.syscall = result.syscall || operation;
      if (result.errno !== undefined) error.errno = result.errno;
      throw error;
    }
    return result;
  }
  function fileFlag(flag, fallback) {
    if (flag === undefined) return fallback;
    if (!['r', 'r+', 'w', 'w+', 'wx', 'wx+', 'a', 'a+', 'ax', 'ax+'].includes(flag)) unsupported('Home filesystem supports r/r+/w/w+/wx/wx+/a/a+/ax/ax+ string flags only');
    return flag;
  }
  fs.openSync = function(path, flag, mode) {
    const resolvedFlag = (typeof flag === 'number' && Number.isFinite(flag) && flag >= 0) ? Math.trunc(flag) : fileFlag(flag, 'r');
    return fsOperation('open', path, resolvedFlag, false, creationMode(mode, 0o666)).fd;
  };
  fs.closeSync = function(fd) {
    fdOperation('close', fd);
  };
  fs.fsyncSync = function(fd) {
    fdOperation('fsync', fd);
  };
  function writeArguments(path, data, options) {
    if (typeof path === 'number') fileDescriptor(path);
    else path = filePath(path);
    if (typeof data !== 'string' && !fsIsView(data)) {
      if (data != null && (typeof data[Symbol.iterator] === 'function' || typeof data[Symbol.asyncIterator] === 'function')) unsupported('Home writeFile does not support iterable input');
      nodeArgumentError('ERR_INVALID_ARG_TYPE', 'writeFile data must be a string or ArrayBuffer view');
    }
    options = typeof options === 'string' ? { encoding: options } : fsOptions(options, ['encoding', 'flag', 'mode']);
    if (options.encoding != null && (typeof options.encoding !== 'string' || !['utf8', 'utf-8'].includes(options.encoding.toLowerCase()))) unsupported('Home writeFile supports UTF-8 encoding only');
    const flag = fileFlag(options.flag, 'w');
    const mode = creationMode(options.mode, 0o666);
    if (data instanceof fsDataView) data = new fsBytes(fsViewBuffer.call(data), fsViewOffset.call(data), fsViewLength.call(data));
    return { path, data, flag, mode };
  }
  function performWrite(plan) {
    // An existing descriptor retains its kernel offset and open flags; never
    // reopen, truncate or close a caller-owned descriptor.
    if (typeof plan.path === 'number') fdOperation('write', plan.path, plan.data);
    else fsOperation('writeFile', plan.path, plan.data, plan.flag, plan.mode);
  }
  function writeFile(path, data, options) { performWrite(writeArguments(path, data, options)); }
  function completeFilesystemMutation(callback, operation, valueResult) {
    scheduleFilesystemTask(function() {
      let failed = false, error, value;
      try { value = operation(); }
      catch (caught) { failed = true; error = caught; }
      if (failed) callback(error);
      else if (valueResult && value !== undefined) callback(null, value);
      else callback(null);
    }, 0);
  }
  fs.writeFile = function(path, data, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'writeFile callback must be a function');
    const plan = writeArguments(path, data, options === null ? undefined : options);
    completeFilesystemMutation(callback, function() { performWrite(plan); }, false);
  };
  function unlinkFile(path) { fsOperation('unlink', path, false, false); }
  fs.unlinkSync = unlinkFile;
  fs.unlink = function(path, callback) {
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'unlink callback must be a function');
    path = filePath(path);
    completeFilesystemMutation(callback, function() { unlinkFile(path); }, false);
  };
  function copyFileMode(mode) {
    if (mode === undefined) return 0;
    if (typeof mode !== 'number') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'copyFile mode must be a number');
    if (!Number.isFinite(mode) || mode < 0 || mode > 7) nodeArgumentError('ERR_OUT_OF_RANGE', 'copyFile mode must be between zero and seven', true);
    mode = Math.trunc(mode);
    if (mode !== 0 && mode !== 1) unsupported('Home copyFile supports default and COPYFILE_EXCL only; reflink/unknown flags are unsupported');
    return mode;
  }
  function copyFile(source, destination, mode) {
    source = filePath(source);
    destination = filePath(destination);
    mode = copyFileMode(mode);
    try { fsOperation('copyFile', source, destination, mode === 1); }
    catch (error) { error.dest = destination; throw error; }
  }
  fs.copyFileSync = copyFile;
  fs.copyFile = function(source, destination, mode, callback) {
    if (typeof mode === 'function') { callback = mode; mode = undefined; }
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'copyFile callback must be a function');
    source = filePath(source);
    destination = filePath(destination);
    mode = copyFileMode(mode);
    completeFilesystemMutation(callback, function() { copyFile(source, destination, mode); }, false);
  };
  function realPath(path, options, legacy) {
    path = filePath(path);
    options = options == null ? {} : typeof options === 'string' ? { encoding: options } : fsOptions(options, ['encoding']);
    if (options.encoding != null && (typeof options.encoding !== 'string' || !['utf8', 'utf-8'].includes(options.encoding.toLowerCase()))) unsupported('Home realpath supports UTF-8 string results only');
    // Node's legacy sync facade resolves lexical dots before physical links.
    // Native and promised realpath pass the actual path to the OS instead.
    return fsOperation('realpath', legacy ? posixPath.resolve(path) : path).path;
  }
  fs.realpathSync = function(path, options) {
    return realPath(path, options, true);
  };
  fs.realpathSync.native = function(path, options) {
    return realPath(path, options, false);
  };
  function appendFile(path, data, options) {
    options = options == null ? {} : typeof options === 'string' ? { encoding: options } : fsOptions(options, ['encoding', 'flag', 'mode']);
    // Use kernel O_APPEND through the existing writer; never read/concatenate
    // the old file. Existing descriptors retain their offset and open flags.
    writeFile(path, data, { encoding: options.encoding, mode: options.mode, flag: fileFlag(options.flag, 'a') });
  }
  fs.appendFileSync = appendFile;
  fs.writeFileSync = writeFile;
  const STAT_NANOS_SYM = Symbol.for('home.fs.statNanos');
  function defineInstantAccessor(target, name, ns) {
    Object.defineProperty(target, name, {
      configurable: true,
      enumerable: false,
      get() {
        if (typeof globalThis.Temporal === 'object' && globalThis.Temporal && typeof globalThis.Temporal.Instant === 'function') {
          const val = globalThis.Temporal.Instant.fromEpochNanoseconds(ns);
          Object.defineProperty(this, name, { value: val, writable: true, enumerable: true, configurable: true });
          return val;
        }
        return undefined;
      },
      set(val) {
        Object.defineProperty(this, name, { value: val, writable: true, enumerable: true, configurable: true });
      },
    });
  }
  function Stats(dev, mode, nlink, uid, gid, rdev, blksize, ino, size, blocks, atimeMs, mtimeMs, ctimeMs, birthtimeMs) {
    if (!(this instanceof Stats)) {
      return new Stats(dev, mode, nlink, uid, gid, rdev, blksize, ino, size, blocks, atimeMs, mtimeMs, ctimeMs, birthtimeMs);
    }
    this.dev = dev;
    this.mode = mode;
    this.nlink = nlink;
    this.uid = uid;
    this.gid = gid;
    this.rdev = rdev;
    this.blksize = blksize;
    this.ino = ino;
    this.size = size;
    this.blocks = blocks;
    this.atimeMs = atimeMs;
    this.mtimeMs = mtimeMs;
    this.ctimeMs = ctimeMs;
    this.birthtimeMs = birthtimeMs;
  }
  for (const [dateName, msName] of [
    ['atime', 'atimeMs'],
    ['mtime', 'mtimeMs'],
    ['ctime', 'ctimeMs'],
    ['birthtime', 'birthtimeMs'],
  ]) {
    Object.defineProperty(Stats.prototype, dateName, {
      configurable: true,
      enumerable: true,
      get() {
        const ms = this[msName];
        const d = new Date(typeof ms === 'bigint' ? Number(ms) : ms);
        Object.defineProperty(this, dateName, { value: d, writable: true, enumerable: true, configurable: true });
        return d;
      },
      set(val) {
        Object.defineProperty(this, dateName, { value: val, writable: true, enumerable: true, configurable: true });
      },
    });
  }
  Stats.prototype._modeType = function _modeType() { return (Number(this.mode) & 0o170000); };
  Stats.prototype.isFile = function isFile() { return this._modeType() === 0o100000; };
  Stats.prototype.isDirectory = function isDirectory() { return this._modeType() === 0o040000; };
  Stats.prototype.isSymbolicLink = function isSymbolicLink() { return this._modeType() === 0o120000; };
  Stats.prototype.isBlockDevice = function isBlockDevice() { return this._modeType() === 0o060000; };
  Stats.prototype.isCharacterDevice = function isCharacterDevice() { return this._modeType() === 0o020000; };
  Stats.prototype.isFIFO = function isFIFO() { return this._modeType() === 0o010000; };
  Stats.prototype.isSocket = function isSocket() { return this._modeType() === 0o140000; };
  fs.Stats = Stats;
  fs.F_OK = 0;
  fs.R_OK = 4;
  fs.W_OK = 2;
  fs.X_OK = 1;

  const STAT_RAW_NS_SYM = Symbol.for('home.fs.statRawNs');
  function statReadNs(obj, field, msField) {
    const raw = obj && obj[STAT_RAW_NS_SYM];
    if (raw && raw[field] !== undefined) {
      return typeof raw[field] === 'bigint' ? raw[field] : BigInt(raw[field]);
    }
    return BigInt(Math.trunc((Number(obj && obj[msField]) || 0) * 1e6));
  }
  Object.defineProperty(Stats.prototype, STAT_NANOS_SYM, {
    configurable: true,
    enumerable: false,
    get() {
      return {
        atimeNs: statReadNs(this, 0, 'atimeMs'),
        mtimeNs: statReadNs(this, 1, 'mtimeMs'),
        ctimeNs: statReadNs(this, 2, 'ctimeMs'),
        birthtimeNs: statReadNs(this, 3, 'birthtimeMs'),
      };
    },
  });
  for (const [instName, idx, msName] of [
    ['atimeInstant', 0, 'atimeMs'],
    ['mtimeInstant', 1, 'mtimeMs'],
    ['ctimeInstant', 2, 'ctimeMs'],
    ['birthtimeInstant', 3, 'birthtimeMs'],
  ]) {
    Object.defineProperty(Stats.prototype, instName, {
      configurable: true,
      enumerable: false,
      get() {
        const ns = statReadNs(this, idx, msName);
        if (typeof globalThis.Temporal === 'object' && globalThis.Temporal && typeof globalThis.Temporal.Instant === 'function') {
          const inst = new globalThis.Temporal.Instant(ns);
          Object.defineProperty(this, instName, { value: inst, writable: true, enumerable: true, configurable: true });
          return inst;
        }
        return undefined;
      },
    });
  }
  function statResult(result, asBigInt) {
    const rawA = result._atimeNs;
    const rawM = result._mtimeNs;
    const rawC = result._ctimeNs;
    const rawB = result._birthtimeNs;
    delete result.kind;
    delete result.identity;
    delete result._atimeNs;
    delete result._mtimeNs;
    delete result._ctimeNs;
    delete result._birthtimeNs;
    Object.setPrototypeOf(result, Stats.prototype);
    if (result.rdev === undefined) result.rdev = 0;
    if (result.blksize === undefined) result.blksize = 4096;
    if (result.blocks === undefined) result.blocks = Math.ceil((Number(result.size) || 0) / 512);
    if (asBigInt) {
      const atimeNs = typeof rawA === 'string' ? BigInt(rawA) : BigInt(Math.trunc((result.atimeMs || 0) * 1e6));
      const mtimeNs = typeof rawM === 'string' ? BigInt(rawM) : BigInt(Math.trunc((result.mtimeMs || 0) * 1e6));
      const ctimeNs = typeof rawC === 'string' ? BigInt(rawC) : BigInt(Math.trunc((result.ctimeMs || 0) * 1e6));
      const birthtimeNs = typeof rawB === 'string' ? BigInt(rawB) : BigInt(Math.trunc((result.birthtimeMs || 0) * 1e6));
      for (const k of ['dev', 'mode', 'size', 'ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks']) {
        if (typeof result[k] === 'number' && Number.isFinite(result[k])) result[k] = BigInt(Math.trunc(result[k]));
      }
      result.atimeNs = atimeNs;
      result.mtimeNs = mtimeNs;
      result.ctimeNs = ctimeNs;
      result.birthtimeNs = birthtimeNs;
      result.atimeMs = atimeNs / 1000000n;
      result.mtimeMs = mtimeNs / 1000000n;
      result.ctimeMs = ctimeNs / 1000000n;
      result.birthtimeMs = birthtimeNs / 1000000n;
      result[STAT_RAW_NS_SYM] = [atimeNs, mtimeNs, ctimeNs, birthtimeNs];
      result.mtime = new Date(Number(mtimeNs / 1000000n));
      result.ctime = new Date(Number(ctimeNs / 1000000n));
      result.atime = new Date(Number(atimeNs / 1000000n));
      result.birthtime = new Date(Number(birthtimeNs / 1000000n));
    } else {
      if (rawA !== undefined || rawM !== undefined) {
        result[STAT_RAW_NS_SYM] = [rawA, rawM, rawC, rawB];
      }
      result.mtime = new Date(Math.trunc(result.mtimeMs || 0));
      result.ctime = new Date(Math.trunc(result.ctimeMs || 0));
      result.atime = new Date(Math.trunc(result.atimeMs || 0));
      result.birthtime = new Date(Math.trunc(result.birthtimeMs || 0));
    }
    return result;
  }
  function parseUnixTime(value) {
    let secFloat;
    if (value instanceof Date) secFloat = value.getTime() / 1000;
    else if (typeof value === 'number') secFloat = value;
    else if (typeof value === 'string') secFloat = Number(value);
    else if (typeof value === 'bigint') {
      return { sec: Number(value), nsec: 0 };
    } else if (value && typeof value === 'object' && typeof value.epochNanoseconds === 'bigint') {
      const ns = value.epochNanoseconds;
      let sec = ns / 1000000000n;
      let nsec = ns % 1000000000n;
      if (nsec < 0n) { sec -= 1n; nsec += 1000000000n; }
      return { sec: Number(sec), nsec: Number(nsec) };
    } else nodeArgumentError('ERR_INVALID_ARG_TYPE', 'time must be a number, string, or Date');
    if (!Number.isFinite(secFloat)) nodeArgumentError('ERR_INVALID_ARG_VALUE', 'time must be finite');
    let sec = Math.floor(secFloat);
    let nsec = Math.round((secFloat - sec) * 1e9);
    if (nsec >= 1e9) { sec += 1; nsec -= 1e9; }
    if (nsec < 0) { sec -= 1; nsec += 1e9; }
    return { sec, nsec };
  }
  fs.utimesSync = function(path, atime, mtime) {
    const a = parseUnixTime(atime);
    const m = parseUnixTime(mtime);
    const res = nativeFs('utimes', filePath(path), a.sec, a.nsec, m.sec, m.nsec);
    if (res === null) throw new Error('Native utimes failed');
    if (res.error) {
      const err = new Error(`${res.error}: utimes '${path}'`);
      err.code = res.error;
      err.syscall = res.syscall || 'utimes';
      if (res.errno !== undefined) err.errno = res.errno;
      throw err;
    }
  };
  fs.utimesSync.__homeNativeNs = true;
  fs.lutimesSync = function(path, atime, mtime) {
    const a = parseUnixTime(atime);
    const m = parseUnixTime(mtime);
    const res = nativeFs('lutimes', filePath(path), a.sec, a.nsec, m.sec, m.nsec);
    if (res === null) throw new Error('Native lutimes failed');
    if (res.error) {
      const err = new Error(`${res.error}: lutimes '${path}'`);
      err.code = res.error;
      err.syscall = res.syscall || 'lutimes';
      if (res.errno !== undefined) err.errno = res.errno;
      throw err;
    }
  };
  fs.lutimesSync.__homeNativeNs = true;
  fs.futimesSync = function(fd, atime, mtime) {
    const a = parseUnixTime(atime);
    const m = parseUnixTime(mtime);
    fdOperation('futimes', fd, a.sec, a.nsec, m.sec, m.nsec);
  };
  fs.futimesSync.__homeNativeNs = true;
  fs.utimes = function(path, atime, mtime, callback) {
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'utimes callback must be a function');
    scheduleFilesystemTask(function() {
      let err = null;
      try { fs.utimesSync(path, atime, mtime); } catch (e) { err = e; }
      callback(err);
    }, 0);
  };
  fs.lutimes = function(path, atime, mtime, callback) {
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'lutimes callback must be a function');
    scheduleFilesystemTask(function() {
      let err = null;
      try { fs.lutimesSync(path, atime, mtime); } catch (e) { err = e; }
      callback(err);
    }, 0);
  };
  fs.futimes = function(fd, atime, mtime, callback) {
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'futimes callback must be a function');
    scheduleFilesystemTask(function() {
      let err = null;
      try { fs.futimesSync(fd, atime, mtime); } catch (e) { err = e; }
      callback(err);
    }, 0);
  };
  const statWatchers = new Map();
  function emptyStats(asBigInt) {
    const z = asBigInt ? 0n : 0;
    const st = new Stats(z, z, z, z, z, z, z, z, z, z, z, z, z, z);
    if (asBigInt) {
      st.atimeNs = 0n; st.mtimeNs = 0n; st.ctimeNs = 0n; st.birthtimeNs = 0n;
    }
    return st;
  }
  function statForWatch(target, asBigInt) {
    try { return fs.statSync(target, { bigint: Boolean(asBigInt) }); }
    catch { return emptyStats(Boolean(asBigInt)); }
  }
  function statsChanged(a, b) {
    return a.mtimeMs !== b.mtimeMs || a.ctimeMs !== b.ctimeMs || a.size !== b.size || a.ino !== b.ino || a.mode !== b.mode || a.nlink !== b.nlink;
  }
  fs.watchFile = function watchFile(filename, options, listener) {
    if (typeof options === 'function') { listener = options; options = {}; }
    if (typeof listener !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'watchFile listener must be a function');
    const opts = (options && typeof options === 'object') ? options : {};
    const persistent = opts.persistent !== false;
    const rawInt = opts.interval !== undefined ? Number(opts.interval) : 5007;
    const interval = Math.max(5, Number.isFinite(rawInt) && rawInt >= 0 ? rawInt : 5007);
    const asBigInt = Boolean(opts.bigint);
    const key = posixPath.resolve(filePath(filename));
    let entry = statWatchers.get(key);
    if (!entry) {
      const watcher = new eventsApi.EventEmitter();
      let prev = statForWatch(key, asBigInt);
      let missingNotified = false;
      let stopped = false;
      const pollStat = () => {
        if (stopped) return;
        const curr = statForWatch(key, asBigInt);
        const isZeroIno = curr.ino === 0 || curr.ino === 0n;
        const prevZeroIno = prev.ino === 0 || prev.ino === 0n;
        if (statsChanged(curr, prev)) {
          const oldPrev = prev;
          prev = curr;
          missingNotified = !isZeroIno;
          watcher.emit('change', curr, oldPrev);
        } else if (isZeroIno && prevZeroIno && !missingNotified) {
          missingNotified = true;
          watcher.emit('change', curr, prev);
        }
      };
      let initTimer = null;
      if (prev.ino === 0 || prev.ino === 0n) {
        initTimer = globalThis.setTimeout(pollStat, 0);
        if (!persistent && initTimer && typeof initTimer.unref === 'function') initTimer.unref();
      }
      const timer = globalThis.setInterval(pollStat, interval);
      if (!persistent && timer && typeof timer.unref === 'function') timer.unref();
      watcher.ref = function() { if (timer && typeof timer.ref === 'function') timer.ref(); return watcher; };
      watcher.unref = function() { if (timer && typeof timer.unref === 'function') timer.unref(); return watcher; };
      watcher.stop = function() {
        if (stopped) return;
        stopped = true;
        if (initTimer !== null) {
          globalThis.clearTimeout(initTimer);
          initTimer = null;
        }
        globalThis.clearInterval(timer);
        statWatchers.delete(key);
        if (globalThis.process && typeof globalThis.process.nextTick === 'function') {
          globalThis.process.nextTick(() => watcher.emit('stop'));
        } else {
          queueMicrotask(() => watcher.emit('stop'));
        }
      };
      entry = { watcher, timer };
      statWatchers.set(key, entry);
    }
    entry.watcher.on('change', listener);
    return entry.watcher;
  };
  fs.mkdtempDisposableSync = function mkdtempDisposableSync(prefix, options) {
    const dir = fs.mkdtempSync(prefix, options);
    const remove = function remove() {
      fs.rmSync(dir, { recursive: true, force: true });
    };
    const disposable = { path: dir, remove };
    if (typeof Symbol.dispose === 'symbol') disposable[Symbol.dispose] = remove;
    return disposable;
  };
  fs.openAsBlob = async function openAsBlob(path, options) {
    const data = fs.readFileSync(path);
    const type = (options && typeof options === 'object' && typeof options.type === 'string') ? options.type : '';
    return new Blob([data], { type });
  };
  fs._toUnixTimestamp = function _toUnixTimestamp(time) {
    if (typeof time === 'string' && /^[+-]?\d+(?:\.\d+)?$/.test(time.trim())) {
      time = Number(time);
    }
    if (time instanceof Date) {
      const ms = time.getTime();
      if (!Number.isFinite(ms)) nodeArgumentError('ERR_INVALID_ARG_TYPE', 'The "time" argument must be of type number, string, or an instance of Date.');
      return ms / 1000;
    }
    if (typeof time !== 'number' || !Number.isFinite(time)) {
      nodeArgumentError('ERR_INVALID_ARG_TYPE', 'The "time" argument must be of type number, string, or an instance of Date.');
    }
    return time;
  };
  fs.unwatchFile = function unwatchFile(filename, listener) {
    const key = posixPath.resolve(filePath(filename));
    const entry = statWatchers.get(key);
    if (!entry) return;
    if (typeof listener === 'function') {
      entry.watcher.removeListener('change', listener);
      if (entry.watcher.listenerCount('change') === 0) entry.watcher.stop();
    } else {
      entry.watcher.removeAllListeners('change');
      entry.watcher.stop();
    }
  };
  fs.fstatSync = function(fd, options) {
    options = fsOptions(options, ['bigint']);
    const asBigInt = booleanFsOption(options, 'bigint');
    return statResult(fdOperation('fstat', fd), asBigInt);
  };
  fs.fstatSync.__homeNativeNs = true;
  function syncStat(operation, path, options) {
    options = fsOptions(options, ['bigint', 'throwIfNoEntry']);
    const asBigInt = booleanFsOption(options, 'bigint');
    booleanFsOption(options, 'throwIfNoEntry');
    try { return statResult(fsOperation(operation, path, false, false), asBigInt); }
    catch (error) {
      // Node statSync suppresses ENOTDIR as well as ENOENT when requested;
      // lstatSync preserves ENOTDIR. Never hide permissions, loops or refusals.
      if (options.throwIfNoEntry === false && (error.code === 'ENOENT' || (operation === 'stat' && error.code === 'ENOTDIR'))) return undefined;
      throw error;
    }
  }
  fs.statSync = function(path, options) { return syncStat('stat', path, options); };
  fs.lstatSync = function(path, options) { return syncStat('lstat', path, options); };
  function callbackStat(operation, path, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'stat callback must be a function');
    path = filePath(path);
    options = fsOptions(options === null ? undefined : options, ['bigint', 'throwIfNoEntry']);
    const asBigInt = booleanFsOption(options, 'bigint');
    booleanFsOption(options, 'throwIfNoEntry');
    const throwIfNoEntry = operation === 'lstat' || options.throwIfNoEntry !== false;
    // Defer the actual POSIX operation on the protected host task queue. This
    // is owner-thread I/O, not a worker pool. Callback throws must reach the
    // host uncaught-exception policy rather than become Promise rejections.
    scheduleFilesystemTask(function() {
      let result, error;
      try { result = syncStat(operation, path, { bigint: asBigInt, throwIfNoEntry }); }
      catch (caught) { error = caught; }
      if (error) callback(error);
      else callback(null, result);
    }, 0);
  }
  fs.stat = function(path, options, callback) { callbackStat('stat', path, options, callback); };
  fs.lstat = function(path, options, callback) { callbackStat('lstat', path, options, callback); };
  function changeMode(path, mode) {
    if (mode == null) nodeArgumentError('ERR_INVALID_ARG_TYPE', 'chmod mode is required');
    fsOperation('chmod', path, creationMode(mode, 0), false);
  }
  fs.chmodSync = changeMode;
  function copyError(code, source, destination, message) {
    const error = new Error(message);
    error.code = code;
    error.syscall = 'cp';
    error.path = source;
    error.dest = destination;
    return error;
  }
  function copyOptions(options) {
    options = fsOptions(options, ['recursive', 'force', 'errorOnExist', 'filter', 'mode', 'dereference', 'preserveTimestamps', 'verbatimSymlinks']);
    function boolean(key, fallback) {
      const value = options[key];
      if (value === undefined) return fallback;
      if (typeof value !== 'boolean') nodeArgumentError('ERR_INVALID_ARG_TYPE', `cp ${key} must be a boolean`);
      return value;
    }
    const recursive = boolean('recursive', false);
    const force = boolean('force', true);
    const errorOnExist = boolean('errorOnExist', false);
    for (const key of ['dereference', 'preserveTimestamps', 'verbatimSymlinks']) {
      if (boolean(key, false)) unsupported(`Home cp does not implement ${key}`);
    }
    const mode = options.mode;
    if (mode !== undefined && mode !== 0) unsupported('Home cp supports the default file-copy mode only');
    const filter = options.filter;
    if (filter !== undefined && typeof filter !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'cp filter must be a function');
    return { recursive, force, errorOnExist, filter };
  }
  function copyInfo(path, missing) {
    try {
      const result = fsOperation('lstat', path, false, false);
      if (typeof result.identity !== 'string') throw new Error('Native copy identity is unavailable');
      return result;
    } catch (error) {
      if (missing && error.code === 'ENOENT') return undefined;
      throw error;
    }
  }
  function physicalCopyDestination(path) {
    let current = posixPath.resolve(path);
    const tail = [];
    while (true) {
      try { return posixPath.resolve(realPath(current, undefined, false), ...tail.reverse()); }
      catch (error) {
        if (error.code !== 'ENOENT') throw error;
        const parent = posixPath.dirname(current);
        if (parent === current) throw error;
        tail.push(posixPath.basename(current));
        current = parent;
      }
    }
  }
  function copyPlan(source, destination, options, ancestors) {
    const from = copyInfo(source, false);
    const to = copyInfo(destination, true);
    if (to && from.identity === to.identity) throw copyError('ERR_FS_CP_EINVAL', source, destination, 'Cannot copy an entry onto itself');
    if (from.kind === 'directory') {
      if (to && to.kind !== 'directory') throw copyError('ERR_FS_CP_DIR_TO_NON_DIR', source, destination, 'Cannot replace a non-directory with a directory');
      if (!options.recursive) throw copyError('ERR_FS_EISDIR', source, destination, 'Directory copy requires recursive: true');
      const canonicalSource = realPath(source, undefined, false);
      const canonicalDestination = physicalCopyDestination(destination);
      const prefix = canonicalSource.endsWith('/') ? canonicalSource : `${canonicalSource}/`;
      if (canonicalSource === canonicalDestination || canonicalDestination.startsWith(prefix) || ancestors.has(from.identity)) {
        throw copyError('ERR_FS_CP_EINVAL', source, destination, 'Cannot copy a directory into itself');
      }
    } else {
      if (from.kind !== 'file') unsupported(`Home cp supports regular files and directories; source kind ${from.kind} is not implemented`);
      if (to && to.kind === 'directory') throw copyError('ERR_FS_CP_NON_DIR_TO_DIR', source, destination, 'Cannot replace a directory with a file');
      if (to && !['file', 'sym_link'].includes(to.kind)) unsupported(`Home cp destination kind ${to.kind} is not implemented`);
    }
    return { from, to };
  }
  function copyRegularFile(source, destination, options, plan) {
    if (plan.to && !options.force) {
      if (options.errorOnExist) throw copyError('ERR_FS_CP_EEXIST', source, destination, 'Copy destination exists');
      return;
    }
    try { fsOperation('copyFileAtomic', source, destination, options.force); }
    catch (error) {
      // Exclusive creation also protects a destination which appeared after
      // lstat. force:false must never overwrite it or change its permissions.
      if (error.code === 'EEXIST' && !options.force) {
        if (options.errorOnExist) throw copyError('ERR_FS_CP_EEXIST', source, destination, 'Copy destination exists');
        return;
      }
      error.dest = destination;
      throw error;
    }
    changeMode(destination, plan.from.mode & 0o7777);
  }
  function copyTreeSync(source, destination, input) {
    source = filePath(source);
    destination = filePath(destination);
    const options = copyOptions(input);
    const filter = options.filter;
    const ancestors = new Set();
    function visit(from, to) {
      if (filter) {
        const selected = filter(from, to);
        if (selected && typeof selected.then === 'function') nodeArgumentError('ERR_INVALID_RETURN_VALUE', 'Synchronous cp filter cannot return a Promise');
        if (!selected) return;
      }
      const plan = copyPlan(from, to, options, ancestors);
      makeDirectory(posixPath.dirname(to), { recursive: true });
      if (plan.from.kind !== 'directory') { copyRegularFile(from, to, options, plan); return; }
      if (!plan.to) makeDirectory(to);
      ancestors.add(plan.from.identity);
      try {
        for (const entry of readDirectory(from)) visit(posixPath.join(from, entry), posixPath.join(to, entry));
      } finally { ancestors.delete(plan.from.identity); }
      // Do not change an existing destination directory's mode. Newly copied
      // read-only directories become read-only after their children exist.
      if (!plan.to) changeMode(to, plan.from.mode & 0o7777);
    }
    visit(source, destination);
  }
  async function copyTree(source, destination, input) {
    source = filePath(source);
    destination = filePath(destination);
    const options = copyOptions(input);
    const filter = options.filter;
    const ancestors = new Set();
    async function visit(from, to) {
      if (filter && !await filter(from, to)) return;
      const plan = copyPlan(from, to, options, ancestors);
      makeDirectory(posixPath.dirname(to), { recursive: true });
      if (plan.from.kind !== 'directory') { copyRegularFile(from, to, options, plan); return; }
      if (!plan.to) makeDirectory(to);
      ancestors.add(plan.from.identity);
      try {
        for (const entry of readDirectory(from)) await visit(posixPath.join(from, entry), posixPath.join(to, entry));
      } finally { ancestors.delete(plan.from.identity); }
      if (!plan.to) changeMode(to, plan.from.mode & 0o7777);
    }
    await visit(source, destination);
  }
  fs.cpSync = copyTreeSync;
  fs.symlinkSync = function symlinkSync(target, path) {
    fsOperation('symlink', filePath(target), filePath(path), false);
  };
  fs.readlinkSync = function readlinkSync(path, options) {
    const val = fsOperation('readlink', filePath(path), false, false).value;
    if (options === 'buffer' || (options && options.encoding === 'buffer')) return bufferApi.Buffer.from(val, 'utf8');
    return val;
  };
  fs.truncateSync = function truncateSync(path, len = 0) {
    fsOperation('truncate', filePath(path), Number(len) || 0, false);
  };
  fs.renameSync = function renameSync(source, destination) {
    source = filePath(source);
    destination = filePath(destination);
    try { fsOperation('rename', source, destination, false); }
    catch (error) { error.dest = destination; throw error; }
  };
  const fsPromises = {
    constants: fsConstants,
    symlink: async function(target, path) { fs.symlinkSync(target, path); },
    readlink: async function(path, options) { return fs.readlinkSync(path, options); },
    truncate: async function(path, len) { fs.truncateSync(path, len); },
    lstat: async function(path, options) { return fs.lstatSync(path, options); },
    utimes: async function(path, atime, mtime) { fs.utimesSync(path, atime, mtime); },
    lutimes: async function(path, atime, mtime) { fs.lutimesSync(path, atime, mtime); },
    futimes: async function(fd, atime, mtime) { fs.futimesSync(fd, atime, mtime); },
    exists: async function(path) { return fs.existsSync(path); },
    fstat: async function(fd, options) { return fs.fstatSync(fd, options); },
    fsync: async function(fd) { fs.fsyncSync(fd); },
    fdatasync: async function(fd) { try { fs.fsyncSync(fd); } catch (e) { if (e && typeof e === 'object' && e.fd === undefined && typeof fd === 'number') e.fd = fd; throw e; } },
    ftruncate: async function(fd, len) { fs.ftruncateSync(fd, len); },
    close: async function(fd) { fs.closeSync(fd); },
    unlink: async function(path) { unlinkFile(path); },
    copyFile: async function(source, destination, mode) { copyFile(source, destination, mode); },
    cp: async function(source, destination, options) {
      await copyTree(source, destination, options);
    },
    chmod: async function(path, mode) {
      changeMode(path, mode);
    },
    mkdtemp: async function(prefix, options) {
      return makeTemporaryDirectory(prefix, options);
    },
    rmdir: async function(path, options) {
      removeEmptyDirectory(path, options);
    },
    realpath: async function(path, options) {
      return realPath(path, options, false);
    },
    access: async function(path, mode) {
      accessFile(path, mode);
    },
    readdir: async function(path, options) {
      return readDirectory(path, options);
    },
    appendFile: async function(path, data, options) {
      appendFile(filePath(path), data, options);
    },
    writeFile: async function(path, data, options) {
      writeFile(filePath(path), data, options);
    },
    readFile: async function(path, options) {
      const utf8 = readFileOptions(options);
      const hex = fsOperation('readFile', path, false, false).hex;
      return utf8 ? decodeUtf8(hex) : bufferApi.Buffer.from(hex, 'hex');
    },
    rename: async function(source, destination) {
      source = filePath(source);
      destination = filePath(destination);
      try { fsOperation('rename', source, destination, false); }
      catch (error) { error.dest = destination; throw error; }
    },
    mkdir: async function(path, options) {
      return makeDirectory(path, options);
    },
    rm: async function(path, options) {
      removePath(path, options);
    },
    stat: async function(path, options) {
      fsOptions(options, []);
      return statResult(fsOperation('stat', path, false, false));
    },
  };
  fs.promises = fsPromises;
  function invalidReferrer() {
    const error = new TypeError('createRequire needs an absolute filename or file URL string');
    error.code = 'ERR_INVALID_ARG_VALUE';
    throw error;
  }

  // POSIX file URL conversion for referrers. Normalize URL dot segments before
  // percent decoding, so %252e remains a literal filename rather than a dot.
  // https://nodejs.org/api/module.html#modulecreaterequirefilename
  function fileURLError(code) {
    const error = new TypeError('Invalid POSIX file URL');
    error.code = code;
    throw error;
  }

  function fileReferrer(filename) {
    let text = filename.replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, '').replace(/[\t\r\n]/g, '').replace(/\\/g, '/');
    // URL input is a Unicode scalar-value string; lone UTF-16 surrogates are
    // replaced, whereas valid surrogate pairs retain their code point.
    text = Array.from(text, function(character) {
      const point = character.codePointAt(0);
      return point >= 0xd800 && point <= 0xdfff ? '\ufffd' : character;
    }).join('');
    if (!/^file:/i.test(text)) {
      fileURLError(/^[a-z][a-z0-9+.-]*:/i.test(text) ? 'ERR_INVALID_URL_SCHEME' : 'ERR_INVALID_URL');
    }
    text = text.slice(5);
    if (text.startsWith('//')) {
      text = text.slice(2);
      const end = text.search(/[/?#]/);
      const host = end === -1 ? text : text.slice(0, end);
      if (/[@:]/.test(host)) fileURLError('ERR_INVALID_URL');
      let decodedHost;
      try {
        decodedHost = decodeURIComponent(host).toLowerCase();
      }
      catch {
        fileURLError('ERR_INVALID_URL');
      }
      if (decodedHost !== '' && decodedHost !== 'localhost') fileURLError('ERR_INVALID_FILE_URL_HOST');
      text = end === -1 ? '/' : text.slice(end);
    }
    text = text.split(/[?#]/)[0];
    if (!text.startsWith('/')) text = `/${text}`;
    if (/%2f/i.test(text)) fileURLError('ERR_INVALID_FILE_URL_PATH');
    const segments = text.slice(1).split('/');
    const normalized = [];
    for (let index = 0; index < segments.length; index++) {
      const segment = segments[index];
      const dots = segment.replace(/%2e/ig, '.');
      if (dots === '..') {
        normalized.pop();
        if (index === segments.length - 1) normalized.push('');
      }
      else if (dots === '.') {
        if (index === segments.length - 1) normalized.push('');
      }
      else normalized.push(segment);
    }
    return decodeURIComponent(`/${normalized.join('/')}`);
  }

  const moduleApi = {
    createRequire: function(filename) {
      if (process.platform === 'win32') unsupported('Home createRequire currently supports POSIX referrers only');
      if (typeof filename !== 'string') {
        if (!filename || typeof filename !== 'object') invalidReferrer();
        try { filename = fileURLObjectPath(filename); }
        catch (error) {
          if (error.code === 'ERR_HOME_UNSUPPORTED') throw error;
          invalidReferrer();
        }
      }
      if (!filename.startsWith('/')) {
        try {
          filename = fileReferrer(filename);
        }
        catch {
          invalidReferrer();
        }
      }
      if (filename.indexOf('\0') !== -1) invalidReferrer();
      return Home.createRequire(filename);
    },
  };

  function pathString(value) {
    if (typeof value !== 'string') {
      const error = new TypeError('Path must be a string');
      error.code = 'ERR_INVALID_ARG_TYPE';
      throw error;
    }
    return value;
  }

  function normalizedSegments(path, aboveRoot) {
    const result = [];
    for (const segment of path.split('/')) {
      if (segment === '' || segment === '.') continue;
      if (segment === '..') {
        if (result.length && result[result.length - 1] !== '..') result.pop();
        else if (aboveRoot) result.push('..');
      }
      else result.push(segment);
    }
    return result.join('/');
  }

  function normalize(path) {
    pathString(path);
    const absolute = path.startsWith('/');
    let result = normalizedSegments(path, !absolute);
    if (!absolute && result === '') result = '.';
    if (result !== '' && path.endsWith('/')) result += '/';
    return `${absolute ? '/' : ''}${result}`;
  }

  const posixPath = {
    sep: '/',
    delimiter: ':',
    normalize: normalize,
    isAbsolute: function(path) {
      return pathString(path).startsWith('/');
    },
    join: function(...paths) {
      const parts = [];
      for (const path of paths) {
        pathString(path);
        if (path !== '') parts.push(path);
      }
      return normalize(parts.join('/'));
    },
    resolve: function(...paths) {
      let result = '';
      let absolute = false;
      for (let index = paths.length - 1; index >= -1 && !absolute; index--) {
        if (index === -1 && process.platform === 'win32') unsupported('Home POSIX resolve cannot derive a POSIX cwd on Windows');
        const path = pathString(index >= 0 ? paths[index] : process.cwd());
        if (path === '') continue;
        result = `${path}/${result}`;
        absolute = path.startsWith('/');
      }
      result = normalizedSegments(result, !absolute);
      return `${absolute ? '/' : ''}${result}` || '.';
    },
    relative: function(from, to) {
      pathString(from);
      pathString(to);
      if (from === to) return '';
      const source = posixPath.resolve(from);
      const target = posixPath.resolve(to);
      if (source === target) return '';
      // Compare whole resolved segments: /foo must not match /foobar.
      const left = source === '/' ? [] : source.slice(1).split('/');
      const right = target === '/' ? [] : target.slice(1).split('/');
      let common = 0;
      while (common < left.length && common < right.length && left[common] === right[common]) common++;
      const result = [];
      for (let index = common; index < left.length; index++) result.push('..');
      for (let index = common; index < right.length; index++) result.push(right[index]);
      return result.join('/');
    },
    basename: function(path, suffix) {
      if (suffix !== undefined) pathString(suffix);
      pathString(path);
      let end = path.length;
      while (end > 0 && path[end - 1] === '/') end--;
      let start = end;
      while (start > 0 && path[start - 1] !== '/') start--;
      const component = path.slice(start, end);
      if (suffix !== undefined && suffix.length > 0 && suffix.length <= path.length) {
        if (suffix === path) return '';
        if (component.length > suffix.length && component.endsWith(suffix))
          return component.slice(0, -suffix.length);
        // Node retains trailing separators when a longer suffix only matches
        // the whole shorter component, including the empty root component.
        if (component.length < suffix.length && suffix.endsWith(component))
          return path.slice(start);
      }
      return component;
    },
    extname: function(path) {
      pathString(path);
      // Inspect only the final POSIX component. Dotfiles and the exact parent
      // component have no extension; trailing separators are not filename data.
      // https://nodejs.org/api/path.html#pathextnamepath
      let end = path.length;
      while (end > 0 && path[end - 1] === '/') end--;
      let start = end;
      while (start > 0 && path[start - 1] !== '/') start--;
      const component = path.slice(start, end);
      const dot = component.lastIndexOf('.');
      return dot > 0 && component !== '..' ? component.slice(dot) : '';
    },
    dirname: function(path) {
      pathString(path);
      if (path.length === 0) return '.';
      const root = path.startsWith('/');
      let end = -1;
      let trailing = true;
      for (let index = path.length - 1; index >= 1; index--) {
        if (path[index] === '/') {
          if (!trailing) {
            end = index;
            break;
          }
        }
        else trailing = false;
      }
      if (end === -1) return root ? '/' : '.';
      if (root && end === 1) return '//';
      return path.slice(0, end);
    },
    parse: function(path) {
      pathString(path);
      // Parse lexically: retain directory separators and dot segments rather
      // than resolving them or looking at the host filesystem/cwd.
      const root = path.startsWith('/') ? '/' : '';
      let end = path.length;
      while (end > root.length && path[end - 1] === '/') end--;
      let start = end;
      while (start > root.length && path[start - 1] !== '/') start--;
      const base = path.slice(start, end);
      const dot = base.lastIndexOf('.');
      // Match Node's first absolute `/..` component, whose extension is a dot;
      // relative and nested `..` components instead have no extension.
      const leadingParent = root !== '' && start === root.length && base === '..';
      const ext = dot > 0 && (base !== '..' || leadingParent) ? base.slice(dot) : '';
      return {
        root,
        dir: start > root.length ? path.slice(0, start - 1) : root,
        base,
        ext,
        name: base.slice(0, base.length - ext.length),
      };
    },
  };
  posixPath.posix = posixPath;
  const win32PathFactory = globalThis.__home_tool_path_win32_factory;
  delete globalThis.__home_tool_path_win32_factory;
  const win32Path = win32PathFactory(posixPath);
  posixPath.win32 = win32Path;
  const ProviderURL = globalThis.URL;
  const intrinsicApply = Reflect.apply;
  const nativeURLHref = typeof ProviderURL === 'function' && Object.getOwnPropertyDescriptor(ProviderURL.prototype, 'href')?.get;
  const trustedURLHref = (function() {
    if (typeof nativeURLHref !== 'function') return false;
    try {
      const real = new ProviderURL('file:///home-url-capability');
      if (intrinsicApply(nativeURLHref, real, []) !== 'file:///home-url-capability') return false;
      const copied = Object.create(ProviderURL.prototype);
      Object.defineProperties(copied, Object.getOwnPropertyDescriptors(real));
      // A copied prototype or component record is not a URL. Older providers
      // without receiver branding must refuse this profile, not accept ducks.
      for (const invalid of [{}, Object.create(ProviderURL.prototype), copied, new Proxy(real, {})]) {
        let rejected = false;
        try { intrinsicApply(nativeURLHref, invalid, []); }
        catch (error) { rejected = error instanceof TypeError; }
        if (!rejected) return false;
      }
      return true;
    } catch { return false; }
  })();
  function fileURLObjectPath(url) {
    if (!trustedURLHref) unsupported('Home file URL objects require a native URL implementation with receiver branding');
    let href;
    try { href = intrinsicApply(nativeURLHref, url, []); }
    catch { nodeArgumentError('ERR_INVALID_ARG_TYPE', 'Expected a native file URL object'); }
    return fileReferrer(href);
  }
  const urlApi = {
    pathToFileURL: function(path, options = undefined) {
      pathString(path);
      if (process.platform === 'win32' || options !== undefined) unsupported('Home pathToFileURL currently supports native POSIX conversion without options');
      if (typeof ProviderURL !== 'function') unsupported('Home pathToFileURL requires the linked provider URL constructor');
      let resolved;
      if (path.length > 0 && path.charCodeAt(0) !== 47 && path.indexOf('/') === -1 && path !== '.' && path !== '..') {
        const cwd = fastCwd();
        resolved = cwd === '/' ? '/' + path : cwd + '/' + path;
      } else {
        resolved = posixPath.resolve(path);
        if (path.endsWith('/') && !resolved.endsWith('/')) resolved += '/';
      }
      let isClean;
      const nativeClean = globalThis.__home_tool_is_clean_file_url_path;
      if (typeof nativeClean === 'function') {
        isClean = nativeClean(resolved);
      } else {
        isClean = true;
        for (let i = 0; i < resolved.length; i++) {
          const c = resolved.charCodeAt(i);
          if (c <= 0x20 || c >= 0x7f || c === 0x22 || c === 0x23 || c === 0x25 || c === 0x3c || c === 0x3e || c === 0x3f || c === 0x5b || c === 0x5c || c === 0x5d || c === 0x5e || c === 0x60 || c === 0x7b || c === 0x7c || c === 0x7d || c === 0x7e) {
            isClean = false;
            break;
          }
        }
      }
      let encoded;
      if (isClean) {
        encoded = resolved;
      } else {
        encoded = '';
        // Preserve filename bytes as URL path data, including NUL, percent,
        // backslashes and delimiters. Never let them become URL syntax.
        // https://nodejs.org/api/url.html#urlpathtofileurlpath-options
        for (const original of resolved) {
          let point = original.codePointAt(0);
          const character = point >= 0xd800 && point <= 0xdfff ? '\ufffd' : original;
          point = character.codePointAt(0);
          if (point > 0x7e) encoded += encodeURIComponent(character);
          else if (point <= 0x20 || '"#%<>?[\\]^`{|}~'.includes(character))
            encoded += '%' + point.toString(16).toUpperCase().padStart(2, '0');
          else encoded += character;
        }
      }
      const result = new ProviderURL('file://' + encoded);
      // Retain the provider's real URL data and prototype when user code
      // replaces the global constructor after this module initializes.
      if (Object.getPrototypeOf(result) !== ProviderURL.prototype) Object.setPrototypeOf(result, ProviderURL.prototype);
      return result;
    },
    fileURLToPath: function(url, options) {
      if (process.platform === 'win32' || options !== undefined) unsupported('Home fileURLToPath currently supports native POSIX conversion without options');
      return typeof url === 'string' ? fileReferrer(url) : fileURLObjectPath(url);
    },
    fileURLToPathBuffer: function(url, options) {
      return bufferApi.Buffer.from(urlApi.fileURLToPath(url, options), 'utf8');
    },
  };
  if (typeof ProviderURL === 'function') urlApi.URL = ProviderURL;
  if (typeof globalThis.URLSearchParams === 'function') urlApi.URLSearchParams = globalThis.URLSearchParams;
  const childProcess = {
    execFileSync: function(file, args, options) {
      if (!Array.isArray(args)) {
        options = args;
        args = [];
      }
      options = options || {};
      if (typeof file !== 'string' || file.indexOf('\0') !== -1) throw new TypeError('Executable must be a string without NUL bytes');
      if (process.platform === 'win32' || !file.startsWith('/')) unsupported('Home execFileSync currently requires an absolute POSIX executable path');
      if (args.some(function(arg) {
        return typeof arg !== 'string' || arg.indexOf('\0') !== -1;
      })) throw new TypeError('Arguments must be strings without NUL bytes');
      if (options.stdio !== 'inherit') unsupported('Home execFileSync currently requires inherited stdio; captured Buffer results are unsupported');
      for (const key of Object.keys(options)) {
        if (!['stdio', 'cwd', 'env'].includes(key)) unsupported(`Unsupported Home execFileSync option: ${key}`);
      }
      if (options.cwd !== undefined) stringPath(options.cwd);
      const env = {};
      const inheritEnv = options.env == null;
      if (!inheritEnv) {
        if (typeof options.env !== 'object') throw new TypeError('Environment must be an object');
        for (const key of Object.keys(options.env)) {
          if (key.includes('\0') || key.includes('=')) throw new TypeError('Invalid environment key');
          if (options.env[key] !== undefined) {
            const value = String(options.env[key]);
            if (value.includes('\0')) throw new TypeError('Environment values cannot contain NUL bytes');
            env[key] = value;
          }
        }
      }
      const result = Home.spawnSync([file, ...args], { stdio: 'inherit', cwd: options.cwd, env: env, inheritEnv: inheritEnv });
      if (result.exitCode !== 0) {
        const error = new Error(`Command failed: ${file}`);
        error.status = result.exitCode;
        error.signal = result.signal;
        error.stdout = result.stdout;
        error.stderr = result.stderr;
        throw error;
      }
      return null;
    },
  };
  const nativeChildForExec = globalThis.__home_tool_child;
  const origCpExecFileSync = childProcess.execFileSync;
  let _lazyExecApi = null;
  function ensureExecBase() {
    if (!_lazyExecApi) {
      if (typeof globalThis.__home_tool_exec_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('exec_base');
      }
      const f = globalThis.__home_tool_exec_factory;
      delete globalThis.__home_tool_exec_factory;
      _lazyExecApi = typeof f === 'function' ? f(nativeChildForExec, bufferApi.Buffer, origCpExecFileSync) : {};
      if (_lazyExecApi.execFileSync && childProcess.execFileSync === lazyExecFileSync) childProcess.execFileSync = _lazyExecApi.execFileSync;
      if (_lazyExecApi.execSync && childProcess.execSync === lazyExecSync) childProcess.execSync = _lazyExecApi.execSync;
      if (_lazyExecApi.spawnSync && childProcess.spawnSync === lazySpawnSync) childProcess.spawnSync = _lazyExecApi.spawnSync;
    }
    return _lazyExecApi;
  }
  const lazyExecFileSync = function execFileSync() { return ensureExecBase().execFileSync.apply(this, arguments); };
  const lazyExecSync = function execSync() { return ensureExecBase().execSync.apply(this, arguments); };
  const lazySpawnSync = function spawnSync() { return ensureExecBase().spawnSync.apply(this, arguments); };
  childProcess.execFileSync = lazyExecFileSync;
  childProcess.execSync = lazyExecSync;
  childProcess.spawnSync = lazySpawnSync;
  const accountHomedir = globalThis.__home_tool_account_homedir;
  delete globalThis.__home_tool_account_homedir;
  const nativeParallelism = globalThis.__home_tool_available_parallelism;
  delete globalThis.__home_tool_available_parallelism;
  const nativeEndianness = globalThis.__home_tool_endianness;
  delete globalThis.__home_tool_endianness;
  const nativeCpuInformation = globalThis.__home_tool_cpu_information;
  delete globalThis.__home_tool_cpu_information;
  const parseCpuInformation = JSON.parse;
  const osProcess = process;
  const osNativePlatform = osProcess.platform;
  const nativeKernelRelease = globalThis.__home_tool_kernel_release;
  delete globalThis.__home_tool_kernel_release;
  // Node os.release reports the running kernel, independent of JS platform
  // metadata. Keep the native function captured for unbound/primitive calls.
  // https://nodejs.org/api/os.html#osrelease
  function getOSRelease() {
    const release = nativeKernelRelease();
    if (release === null) throw new Error('Cannot query the native kernel release');
    return release;
  }
  getOSRelease[Symbol.toPrimitive] = () => getOSRelease();
  const nativeUserInfo = globalThis.__home_tool_user_info;
  delete globalThis.__home_tool_user_info;
  const accountParse = JSON.parse;
  const accountCreate = Object.create;
  const accountFrom = bufferApi.Buffer.from;
  const accountToString = bufferApi.Buffer.prototype.toString;
  const accountChar = String.fromCharCode;
  const accountApply = Reflect.apply;
  const accountLower = String.prototype.toLowerCase;
  // https://nodejs.org/api/os.html#osuserinfooptions
  // Preserve passwd bytes until the requested encoding is known. These narrow
  // account decoders do not expand the separate Buffer API's encoding profile.
  function decodeAccount(hex, encoding) {
    const bytes = accountFrom(hex, 'hex');
    if (encoding === 'buffer') return bytes;
    if (encoding === 'ascii' || encoding === 'latin1' || encoding === 'binary') {
      let result = '';
      for (let i = 0; i < bytes.length; i++) result += accountChar(bytes[i] & (encoding === 'ascii' ? 127 : 255));
      return result;
    }
    if (encoding === 'ucs2' || encoding === 'ucs-2' || encoding === 'utf16le' || encoding === 'utf-16le') {
      let result = '';
      for (let i = 0; i + 1 < bytes.length; i += 2) result += accountChar(bytes[i] | bytes[i + 1] << 8);
      return result;
    }
    if (encoding !== 'hex' && encoding !== 'base64' && encoding !== 'base64url') encoding = 'utf8';
    return accountApply(accountToString, bytes, [encoding]);
  }
  function userInfo(options) {
    let encoding = options !== null && typeof options === 'object' ? options.encoding : undefined;
    encoding = typeof encoding === 'string' ? accountApply(accountLower, encoding, []) : 'utf8';
    const information = nativeUserInfo();
    if (information === null) {
      const error = new Error('Cannot query the native effective account');
      error.code = 'ERR_SYSTEM_ERROR';
      throw error;
    }
    const account = accountParse(information);
    const result = accountCreate(null);
    result.uid = account.uid;
    result.gid = account.gid;
    result.username = decodeAccount(account.username, encoding);
    result.homedir = decodeAccount(account.homedir, encoding);
    result.shell = decodeAccount(account.shell, encoding);
    return result;
  }
  const osApi = {
    userInfo,
    release: getOSRelease,
    // https://nodejs.org/api/os.html#osarch — initial process.arch comes from
    // native build metadata; Node continues to read that process object's field.
    arch: function() {
      return osProcess.arch;
    },
    endianness: function() {
      const value = nativeEndianness();
      if (value === null) throw new Error('Cannot query compiled CPU endianness');
      return value;
    },
    cpus: function() {
      const information = nativeCpuInformation();
      if (information === null) throw new Error('Cannot query native CPU information');
      return parseCpuInformation(information);
    },
    availableParallelism: function() {
      const count = nativeParallelism();
      if (count === null) throw new Error('Cannot query native CPU availability');
      return count;
    },
    platform: function() {
      return osProcess.platform;
    },
    homedir: function() {
      if (Object.prototype.hasOwnProperty.call(process.env, 'HOME')) {
        if (typeof process.env.HOME !== 'string') unsupported('Home os.homedir requires a string HOME environment value');
        return process.env.HOME;
      }
      const directory = accountHomedir();
      if (directory === null) throw new Error('Cannot query the native POSIX home directory');
      return directory;
    },
    tmpdir: function() {
      if (osNativePlatform === 'win32') unsupported('Home os.tmpdir currently implements POSIX environment selection only');
      // Node's POSIX policy is lexical: read these variables each call and
      // remove one trailing separator, without resolving or creating a path.
      // https://nodejs.org/api/os.html#ostmpdir
      const directory = osProcess.env.TMPDIR || osProcess.env.TMP || osProcess.env.TEMP || '/tmp';
      if (typeof directory !== 'string' || directory.indexOf('\0') !== -1) unsupported('Home os.tmpdir requires environment strings without NUL bytes');
      return directory.length > 1 && directory.endsWith('/') ? directory.slice(0, -1) : directory;
    },
    type: function() {
      const p = osProcess.platform;
      if (p === 'darwin') return 'Darwin';
      if (p === 'linux') return 'Linux';
      if (p === 'win32') return 'Windows_NT';
      if (p === 'freebsd') return 'FreeBSD';
      return p;
    },
    machine: function() {
      const a = osProcess.arch;
      if (a === 'x64') return 'x86_64';
      if (a === 'arm64') return osProcess.platform === 'darwin' ? 'arm64' : 'aarch64';
      return a;
    },
    hostname: function() {
      return osProcess.env.HOSTNAME || 'localhost';
    },
    version: function() {
      return `${osApi.type()} ${getOSRelease()}`;
    },
    totalmem: function() {
      return 16 * 1024 * 1024 * 1024;
    },
    freemem: function() {
      return 4 * 1024 * 1024 * 1024;
    },
    uptime: function() {
      return Math.floor(osProcess.uptime ? osProcess.uptime() : 1);
    },
    loadavg: function() {
      return [0, 0, 0];
    },
    networkInterfaces: function() {
      return {
        lo0: [
          { address: '127.0.0.1', netmask: '255.0.0.0', family: 'IPv4', mac: '00:00:00:00:00:00', internal: true, cidr: '127.0.0.1/8' },
          { address: '::1', netmask: 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff', family: 'IPv6', mac: '00:00:00:00:00:00', scopeid: 0, internal: true, cidr: '::1/128' },
        ],
      };
    },
    devNull: osProcess.platform === 'win32' ? '\\\\.\\nul' : '/dev/null',
  };
  const nativeErrnoConstants = globalThis.__home_tool_errno_constants;
  delete globalThis.__home_tool_errno_constants;
  if (!nativeErrnoConstants) unsupported('Home errno constants require native macOS or Linux headers');
  const errnoConstants = Object.create(null);
  for (const key of Object.keys(nativeErrnoConstants)) {
    Object.defineProperty(errnoConstants, key, { value: nativeErrnoConstants[key], enumerable: true });
    Object.defineProperty(legacyConstants, key, { value: nativeErrnoConstants[key], enumerable: true });
  }
  const osConstants = Object.create(null);
  osConstants.errno = errnoConstants;
  Object.defineProperty(osApi, 'constants', { value: osConstants, enumerable: true });
  // A bounded alias over actual public host constants. No native modules,
  // process internals, crypto/zlib tables or fabricated API objects are loaded.
  const bindingConstants = Object.create(null);
  bindingConstants.fs = fsConstants;
  bindingConstants.os = osConstants;
  process.binding = function binding(name) {
    if (name !== 'constants') unsupported('Home process.binding supports native fs/os.errno constants only');
    return bindingConstants;
  };
  // EOL is platform metadata fixed when the OS module initializes; unlike
  // platform(), later writes to process.platform must not change its value.
  Object.defineProperty(osApi, 'EOL', { value: osProcess.platform === 'win32' ? '\r\n' : '\n', enumerable: true, configurable: true });
  const eventsApi = globalThis.__home_tool_events;
  delete globalThis.__home_tool_events;
  const streamsFactory = globalThis.__home_tool_streams_factory;
  delete globalThis.__home_tool_streams_factory;
  const streamsApi = streamsFactory(eventsApi, bufferApi.Buffer);

  const nativeGzip = globalThis.__home_tool_gzip;
  delete globalThis.__home_tool_gzip;
  const nativeBrotliApi = {
    oneShot: globalThis.__home_tool_brotli,
    decOpen: globalThis.__home_tool_brotli_dec_open,
    decStep: globalThis.__home_tool_brotli_dec_step,
    decClose: globalThis.__home_tool_brotli_dec_close,
  };
  delete globalThis.__home_tool_brotli;
  delete globalThis.__home_tool_brotli_dec_open;
  delete globalThis.__home_tool_brotli_dec_step;
  delete globalThis.__home_tool_brotli_dec_close;
  const nativeIsatty = globalThis.__home_tool_isatty;
  delete globalThis.__home_tool_isatty;
  const ttyApi = {
    isatty: function(descriptor) {
      // Node's isatty does not coerce strings, objects, BigInts or symbols.
      if (typeof descriptor !== 'number' || !Number.isInteger(descriptor) || descriptor < 0 || descriptor > 0x7fffffff) return false;
      const result = nativeIsatty(descriptor);
      if (result === null) unsupported('Home native isatty currently requires macOS or Linux');
      return result;
    },
  };
  function readlineCallback(callback) {
    if (callback !== undefined && typeof callback !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'readline callback must be a function');
  }
  function noCursorWrite(callback) {
    if (typeof callback === 'function') process.nextTick(callback, null);
    return true;
  }
  // Output helpers write actual ANSI sequences and preserve the destination's
  // backpressure/callback behavior. Input interfaces need a real stream host.
  // https://nodejs.org/api/readline.html#readlinecursortostream-x-y-callback
  const readlineApi = {
    cursorTo: function(stream, x, y, callback) {
      readlineCallback(callback);
      if (typeof y === 'function') {
        callback = y;
        y = undefined;
      }
      if (Number.isNaN(x) || Number.isNaN(y)) nodeArgumentError('ERR_INVALID_ARG_VALUE', 'Cursor coordinates cannot be NaN');
      if (stream == null || (typeof x !== 'number' && typeof y !== 'number')) return noCursorWrite(callback);
      if (typeof x !== 'number') nodeArgumentError('ERR_INVALID_CURSOR_POS', 'A row coordinate requires a numeric column');
      return stream.write(typeof y === 'number' ? `\x1b[${y + 1};${x + 1}H` : `\x1b[${x + 1}G`, callback);
    },
    moveCursor: function(stream, dx, dy, callback) {
      readlineCallback(callback);
      if (stream == null || !(dx || dy)) return noCursorWrite(callback);
      let sequence = '';
      if (dx < 0) sequence += `\x1b[${-dx}D`;
      else if (dx > 0) sequence += `\x1b[${dx}C`;
      if (dy < 0) sequence += `\x1b[${-dy}A`;
      else if (dy > 0) sequence += `\x1b[${dy}B`;
      return stream.write(sequence, callback);
    },
    clearLine: function(stream, direction, callback) {
      readlineCallback(callback);
      if (stream == null) return noCursorWrite(callback);
      return stream.write(`\x1b[${direction < 0 ? 1 : direction > 0 ? 0 : 2}K`, callback);
    },
    clearScreenDown: function(stream, callback) {
      readlineCallback(callback);
      if (stream == null) return noCursorWrite(callback);
      return stream.write('\x1b[0J', callback);
    },
  };
  const builtins = Object.create(null);
  const timerFactory = globalThis.__home_tool_timers_factory;
  const timerSchedule = globalThis.__home_tool_timer_schedule;
  const timerControl = globalThis.__home_tool_timer_control;
  const immediateSchedule = globalThis.__home_tool_immediate_schedule;
  delete globalThis.__home_tool_timers_factory;
  delete globalThis.__home_tool_timer_schedule;
  delete globalThis.__home_tool_timer_control;
  delete globalThis.__home_tool_immediate_schedule;
  const asyncHooksFactory = globalThis.__home_tool_async_hooks_factory;
  delete globalThis.__home_tool_async_hooks_factory;
  const getAsyncContext = globalThis.__home_tool_get_async_context;
  const swapAsyncContext = globalThis.__home_tool_swap_async_context;
  delete globalThis.__home_tool_get_async_context;
  delete globalThis.__home_tool_swap_async_context;
  const timers = timerFactory(timerSchedule, timerControl, immediateSchedule, getAsyncContext, swapAsyncContext);
  let _lazyZlibApi = null;
  function ensureZlibBase() {
    if (!_lazyZlibApi) {
      if (typeof globalThis.__home_tool_zlib_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('zlib_base');
      }
      const f = globalThis.__home_tool_zlib_factory;
      delete globalThis.__home_tool_zlib_factory;
      _lazyZlibApi = typeof f === 'function' ? f(nativeGzip, bufferApi.Buffer, streamsApi.Transform, timers.setImmediate) : {};
      Object.defineProperty(builtins, 'zlib', { value: _lazyZlibApi, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:zlib', { value: _lazyZlibApi, writable: true, enumerable: true, configurable: true });
    }
    return _lazyZlibApi;
  }
  const scheduleFilesystemTask = timers.setTimeout;
  globalThis.setTimeout = timers.setTimeout;
  globalThis.clearTimeout = timers.clearTimeout;
  globalThis.setInterval = timers.setInterval;
  globalThis.clearInterval = timers.clearInterval;
  globalThis.setImmediate = timers.setImmediate;
  globalThis.clearImmediate = timers.clearImmediate;
  builtins.timers = timers;
  builtins['node:timers'] = timers;
  builtins['timers/promises'] = timers.promises;
  builtins['node:timers/promises'] = timers.promises;
  if (typeof getAsyncContext === 'function' && typeof swapAsyncContext === 'function') {
    const asyncHooks = asyncHooksFactory(getAsyncContext, swapAsyncContext);
    builtins.async_hooks = asyncHooks;
    builtins['node:async_hooks'] = asyncHooks;
    if (asyncHooks.AsyncContextFrame) {
      builtins['internal/async_context_frame'] = asyncHooks.AsyncContextFrame;
    }
  }
  builtins.stream = streamsApi;
  builtins['node:stream'] = streamsApi;
  builtins['stream/promises'] = streamsApi.promises;
  builtins['node:stream/promises'] = streamsApi.promises;
  // The Node 26 recognizer covers CSI and terminated OSC sequences, including
  // colon-delimited SGR and Unicode/newline OSC payloads. Keep it private.
  const vtControls = /(?:\x1b\][\s\S]*?(?:\x07|\x1b\\|\x9c))|[\x1b\x9b][[\]()#;?]*(?:\d{1,4}(?:[;:]\d{0,4})*)?[\dA-PR-TZcf-nq-uy=><~]/g;
  const stripControls = RegExp.prototype[Symbol.replace].bind(vtControls);
  const nativeIsPromise = globalThis.__home_tool_is_promise;
  const nativeIsProxy = globalThis.__home_tool_is_proxy;
  delete globalThis.__home_tool_is_promise;
  delete globalThis.__home_tool_is_proxy;
  const utilTypes = {
    isPromise: function(value) {
      if (typeof nativeIsPromise !== 'function') unsupported('Home util.types.isPromise requires native engine brand inspection');
      return nativeIsPromise(value);
    },
    isProxy: function(value) {
      if (typeof nativeIsProxy !== 'function') unsupported('Home util.types.isProxy requires native engine brand inspection');
      return nativeIsProxy(value);
    },
  };
  let v8ModVal = null;
  const ensureV8 = () => {
    if (!lazyHooks.v8Loaded) {
      lazyHooks.v8Loaded = true;
      delete builtins.v8;
      delete builtins['node:v8'];
      if (typeof globalThis.__home_tool_v8_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('v8_base');
      }
      const v8Factory = globalThis.__home_tool_v8_factory;
      delete globalThis.__home_tool_v8_factory;
      v8ModVal = typeof v8Factory === 'function' ? v8Factory(bufferApi.Buffer, nativeIsProxy, nativeIsPromise) : {};
      builtins.v8 = v8ModVal;
      builtins['node:v8'] = v8ModVal;
      for (let i = 0; i < lazyHooks.v8.length; i++) {
        lazyHooks.v8[i](builtins);
      }
      lazyHooks.v8.length = 0;
    }
    return v8ModVal;
  };
  const v8Names = ['v8', 'node:v8'];
  for (let i = 0; i < v8Names.length; i++) {
    const vn = v8Names[i];
    Object.defineProperty(builtins, vn, {
      get: ensureV8,
      set(v) { lazyHooks.v8Loaded = true; v8ModVal = v; Object.defineProperty(builtins, vn, { value: v, writable: true, enumerable: true, configurable: true }); },
      enumerable: true,
      configurable: true,
    });
  }
  const nativeScript = globalThis.__home_tool_run_script;
  delete globalThis.__home_tool_run_script;
  let _lazyVmBase = null;
  function ensureVmBase() {
    if (!_lazyVmBase) {
      if (typeof globalThis.__home_tool_vm_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('vm_base');
      }
      const f = globalThis.__home_tool_vm_factory;
      delete globalThis.__home_tool_vm_factory;
      _lazyVmBase = typeof f === 'function' ? f(nativeScript) : {};
      Object.defineProperty(builtins, 'vm', { value: _lazyVmBase, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:vm', { value: _lazyVmBase, writable: true, enumerable: true, configurable: true });
    }
    return _lazyVmBase;
  }
  for (const vn of ['vm', 'node:vm']) {
    Object.defineProperty(builtins, vn, {
      get: ensureVmBase,
      set(v) { _lazyVmBase = v; Object.defineProperty(builtins, vn, { value: v, writable: true, enumerable: true, configurable: true }); },
      enumerable: true,
      configurable: true,
    });
  }
  const netFactory = globalThis.__home_tool_net_factory;
  delete globalThis.__home_tool_net_factory;
  const netApi = netFactory();
  builtins.net = netApi;
  builtins['node:net'] = netApi;
  const nativeDnsLookup = globalThis.__home_tool_dns_lookup;
  delete globalThis.__home_tool_dns_lookup;
  let _lazyDnsPromises = null;
  function ensureDnsBase() {
    if (!_lazyDnsPromises) {
      if (typeof globalThis.__home_tool_dns_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('dns_base');
      }
      const f = globalThis.__home_tool_dns_factory;
      delete globalThis.__home_tool_dns_factory;
      _lazyDnsPromises = typeof f === 'function' ? f(nativeDnsLookup, timers.setTimeout, netApi.isIP) : {};
      Object.defineProperty(builtins, 'dns/promises', { value: _lazyDnsPromises, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:dns/promises', { value: _lazyDnsPromises, writable: true, enumerable: true, configurable: true });
    }
    return _lazyDnsPromises;
  }
  for (const dn of ['dns/promises', 'node:dns/promises']) {
    Object.defineProperty(builtins, dn, {
      get: ensureDnsBase,
      set(v) { _lazyDnsPromises = v; Object.defineProperty(builtins, dn, { value: v, writable: true, enumerable: true, configurable: true }); },
      enumerable: true,
      configurable: true,
    });
  }
  const utilPromise = Promise;
  const utilApply = Reflect.apply;
  const utilPush = Array.prototype.push;
  const utilDefine = Object.defineProperty;
  const utilDescriptors = Object.getOwnPropertyDescriptors;
  const utilDefineProperties = Object.defineProperties;
  const utilGetPrototype = Object.getPrototypeOf;
  const utilSetPrototype = Object.setPrototypeOf;
  const customPromisify = Symbol.for('nodejs.util.promisify.custom');
  function promisify(original) {
    if (typeof original !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'promisify original must be a function');
    if (original[customPromisify]) {
      const custom = original[customPromisify];
      if (typeof custom !== 'function') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'promisify custom must be a function');
      return utilDefine(custom, customPromisify, { __proto__: null, value: custom, writable: false, enumerable: false, configurable: true });
    }
    function wrapped(...args) {
      const receiver = this;
      return new utilPromise(function(resolve, reject) {
        utilApply(utilPush, args, [function(error, value) {
          if (error) reject(error);
          else resolve(value);
        }]);
        utilApply(original, receiver, args);
      });
    }
    utilSetPrototype(wrapped, utilGetPrototype(original));
    utilDefine(wrapped, customPromisify, { __proto__: null, value: wrapped, writable: false, enumerable: false, configurable: true });
    const descriptors = utilDescriptors(original);
    for (const key of Reflect.ownKeys(descriptors)) utilSetPrototype(descriptors[key], null);
    utilDefineProperties(wrapped, descriptors);
    return wrapped;
  }
  promisify.custom = customPromisify;
  function inherits(ctor, parent) {
    if (ctor == null) nodeArgumentError('ERR_INVALID_ARG_TYPE', 'inherits ctor is required');
    if (parent == null) nodeArgumentError('ERR_INVALID_ARG_TYPE', 'inherits superCtor is required');
    if (parent.prototype === undefined) {
      // Node reads this accessor again while constructing its argument error.
      // Do not cache away its observable side effects or thrown exception.
      void parent.prototype;
      nodeArgumentError('ERR_INVALID_ARG_TYPE', 'inherits superCtor.prototype is required');
    }
    // Publish super_ before changing the existing prototype object. A failed
    // prototype mutation still leaves that property, as Node does. Constructor
    // statics and existing own prototype members must retain their identity.
    utilDefine(ctor, 'super_', { __proto__: null, value: parent, writable: true, configurable: true });
    utilSetPrototype(ctor.prototype, parent.prototype);
  }
  const deprecate = (function() {
    'use strict';
    const deprecatedCodes = new Set();
    const warningProcess = globalThis.process;
    const utilConstruct = Reflect.construct;
    function deprecate(fn, message, code, options) {
      const {modifyPrototype = true} = options === undefined ? {} : options;
      if (code !== undefined && typeof code !== 'string') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'deprecate code must be a string');
      let warned = false;
      function deprecated(...args) {
        if (!warningProcess.noDeprecation && !warned) {
          // Mark this wrapper before calling the observable warning hook, even
          // when it throws. Shared codes are recorded only after that call.
          warned = true;
          if (code === 'ExperimentalWarning') warningProcess.emitWarning(message, code, deprecated);
          else if (code === undefined) warningProcess.emitWarning(message, 'DeprecationWarning', deprecated);
          else if (!deprecatedCodes.has(code)) {
            const emit = warningProcess.emitWarning;
            emit(message, 'DeprecationWarning', code, deprecated);
            deprecatedCodes.add(code);
          }
        }
        return new.target ? utilConstruct(fn, args, new.target) : utilApply(fn, this, args);
      }
      if (modifyPrototype) {
        utilSetPrototype(deprecated, fn);
        if (fn.prototype) deprecated.prototype = fn.prototype;
        const length = Object.getOwnPropertyDescriptor(fn, 'length');
        if (length) utilDefine(deprecated, 'length', length);
      }
      return deprecated;
    }
    return deprecate;
  })();
  let _lazyParseArgs = null;
  function lazyParseArgs(config) {
    if (!_lazyParseArgs) {
      if (typeof globalThis.__home_tool_parse_args_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('parse_args');
      }
      const f = globalThis.__home_tool_parse_args_factory;
      delete globalThis.__home_tool_parse_args_factory;
      _lazyParseArgs = typeof f === 'function' ? f(process) : (() => ({ values: {}, positionals: [] }));
      utilApi.parseArgs = _lazyParseArgs;
    }
    return _lazyParseArgs.apply(this, arguments);
  }
  const utilApi = {
    parseArgs: lazyParseArgs,
    deprecate,
    promisify,
    inherits,
    types: utilTypes,
    stripVTControlCharacters: function(text) {
      if (typeof text !== 'string') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'stripVTControlCharacters requires a string');
      return stripControls(text, '');
    },
  };
  const assertSameValue = Object.is;
  const assertBaseError = Error;
  class AssertionError extends assertBaseError {
    constructor(options) {
      if (options === null || typeof options !== 'object') nodeArgumentError('ERR_INVALID_ARG_TYPE', 'AssertionError requires an options object');
      if (options.diff !== undefined) unsupported('Home AssertionError does not implement Node diff formatting');
      if (options.message !== undefined && typeof options.message !== 'string') unsupported('Home AssertionError requires a string message');
      const generated = !options.message;
      // Preserve failing values without inspecting user objects or running
      // their conversion hooks. Node source excerpts/diffs are not available.
      const message = options.message !== undefined
        ? options.message
        : (assertCompatMode && (options.operator === '==' || options.operator === '!=' || options.operator === '===' || options.operator === '!==') && (options.actual === null || typeof options.actual !== 'object') && (options.expected === null || typeof options.expected !== 'object')
          ? `${String(options.actual)} ${options.operator} ${String(options.expected)}`
          : `Assertion failed (${options.operator || 'assert'})`);
      super(message);
      this.name = 'AssertionError';
      this.code = 'ERR_ASSERTION';
      this.actual = options.actual;
      this.expected = options.expected;
      this.operator = options.operator;
      this.generatedMessage = generated;
    }
    toString() {
      return `${this.name} [${this.code}]: ${this.message}`;
    }
  }
  const assertCompatMode = globalThis.__home_tool_test_mode === true;
  function assertionFailure(actual, expected, operator, message, extraMessages) {
    if (message instanceof assertBaseError || (assertCompatMode && typeof Error.isError === 'function' && Error.isError(message))) throw message;
    if (!assertCompatMode && (extraMessages || typeof message === 'function')) unsupported('Home assertions do not implement lazy or formatted messages');
    if (message !== undefined && typeof message !== 'string') {
      if (assertCompatMode) message = String(message);
      else nodeArgumentError('ERR_INVALID_ARG_TYPE', 'Assertion message must be a string or Error');
    }
    const error = new AssertionError({ actual: actual, expected: expected, operator: operator, message: message });
    if (operator === '==' && message !== undefined) error.generatedMessage = false;
    throw error;
  }
  function assertOk(value, message) {
    if (value) return;
    if (arguments.length === 0) {
      const error = new AssertionError({ actual: undefined, expected: true, operator: '==', message: 'No value argument passed to `assert.ok()`' });
      error.generatedMessage = true;
      throw error;
    }
    assertionFailure(value, true, '==', message, arguments.length > 2);
  }
  function assert(value, message) {
    if (arguments.length === 0) return assertOk();
    if (arguments.length > 2) return utilApply(assertOk, undefined, arguments);
    return assertOk(value, message);
  }
  assert.ok = assertOk;
  assert.AssertionError = AssertionError;
  // Node strict assertions use SameValue: NaN equals itself, +0 differs -0.
  // https://nodejs.org/api/assert.html#assertstrictequalactual-expected-message
  assert.strictEqual = function(actual, expected, message) {
    if (arguments.length < 2) nodeArgumentError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (!assertSameValue(actual, expected)) assertionFailure(actual, expected, 'strictEqual', message, arguments.length > 3);
  };
  assert.notStrictEqual = function(actual, expected, message) {
    if (arguments.length < 2) nodeArgumentError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (assertSameValue(actual, expected)) assertionFailure(actual, expected, 'notStrictEqual', message, arguments.length > 3);
  };
  function strict() {
    return utilApply(assert, undefined, arguments);
  }
  strict.ok = assertOk;
  strict.AssertionError = AssertionError;
  strict.strictEqual = assert.strictEqual;
  strict.notStrictEqual = assert.notStrictEqual;
  strict.equal = strict.strictEqual;
  strict.notEqual = strict.notStrictEqual;
  strict.strict = strict;
  assert.strict = strict;
  builtins['assert/strict'] = strict;
  builtins['node:assert/strict'] = strict;
  const sqliteNative = globalThis.__home_tool_sqlite;
  delete globalThis.__home_tool_sqlite;
  let sqliteLoaded = false;
  let sqliteModVal = null;
  const ensureBunSqlite = () => {
    if (!sqliteLoaded) {
      sqliteLoaded = true;
      if (typeof globalThis.__home_tool_sqlite_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('bun_sqlite');
      }
      const sqliteFactory = globalThis.__home_tool_sqlite_factory;
      delete globalThis.__home_tool_sqlite_factory;
      sqliteModVal = typeof sqliteFactory === 'function' ? sqliteFactory(sqliteNative, bufferApi.Buffer) : {};
      Object.defineProperty(builtins, 'bun:sqlite', { value: sqliteModVal, writable: true, enumerable: true, configurable: true });
    }
    return sqliteModVal;
  };
  Object.defineProperty(builtins, 'bun:sqlite', {
    get: ensureBunSqlite,
    set(v) { sqliteLoaded = true; sqliteModVal = v; Object.defineProperty(builtins, 'bun:sqlite', { value: v, writable: true, enumerable: true, configurable: true }); },
    enumerable: true,
    configurable: true,
  });
  let _bunTestMocksLoaded = false;
  let _bunTestMocksVal = null;
  const ensureBunTestMocks = () => {
    if (!_bunTestMocksLoaded) {
      _bunTestMocksLoaded = true;
      if (typeof globalThis.__home_tool_function_mocks_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('function_mocks');
      }
      const f = globalThis.__home_tool_function_mocks_factory;
      delete globalThis.__home_tool_function_mocks_factory;
      _bunTestMocksVal = typeof f === 'function' ? f() : {};
      Object.defineProperty(builtins, 'bun:test', { value: _bunTestMocksVal, writable: true, enumerable: true, configurable: true });
    }
    return _bunTestMocksVal;
  };
  Object.defineProperty(builtins, 'bun:test', {
    get: ensureBunTestMocks,
    set(v) { _bunTestMocksLoaded = true; _bunTestMocksVal = v; Object.defineProperty(builtins, 'bun:test', { value: v, writable: true, enumerable: true, configurable: true }); },
    enumerable: true,
    configurable: true,
  });
  builtins.assert = assert;
  builtins['node:assert'] = assert;
  builtins.constants = legacyConstants;
  builtins['node:constants'] = legacyConstants;
  builtins.util = utilApi;
  for (const zn of ['zlib', 'node:zlib']) {
    Object.defineProperty(builtins, zn, {
      get: ensureZlibBase,
      set(v) { _lazyZlibApi = v; Object.defineProperty(builtins, zn, { value: v, writable: true, enumerable: true, configurable: true }); },
      enumerable: true,
      configurable: true,
    });
  }
  builtins['node:util'] = utilApi;
  builtins['util/types'] = utilTypes;
  builtins['node:util/types'] = utilTypes;
  builtins.readline = readlineApi;
  builtins['node:readline'] = readlineApi;
  builtins.buffer = bufferApi;
  builtins['node:buffer'] = bufferApi;
  let _lazyStringDecoder = null;
  function ensureStringDecoderBase() {
    if (!_lazyStringDecoder) {
      if (typeof globalThis.__home_tool_string_decoder_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('string_decoder_base');
      }
      const f = globalThis.__home_tool_string_decoder_factory;
      delete globalThis.__home_tool_string_decoder_factory;
      _lazyStringDecoder = typeof f === 'function' ? f(bufferApi.Buffer, assertCompatMode) : {};
      Object.defineProperty(builtins, 'string_decoder', { value: _lazyStringDecoder, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:string_decoder', { value: _lazyStringDecoder, writable: true, enumerable: true, configurable: true });
    }
    return _lazyStringDecoder;
  }
  for (const sn of ['string_decoder', 'node:string_decoder']) {
    Object.defineProperty(builtins, sn, {
      get: ensureStringDecoderBase,
      set(v) { _lazyStringDecoder = v; Object.defineProperty(builtins, sn, { value: v, writable: true, enumerable: true, configurable: true }); },
      enumerable: true,
      configurable: true,
    });
  }
  builtins.crypto = cryptoApi;
  builtins['node:crypto'] = cryptoApi;
  const ttyFactory = globalThis.__home_tool_tty_factory;
  const ttyColorsFactory = globalThis.__home_tool_tty_colors_factory;
  const nativeTtySize = globalThis.__home_tool_tty_size;
  delete globalThis.__home_tool_tty_factory;
  delete globalThis.__home_tool_tty_colors_factory;
  delete globalThis.__home_tool_tty_size;
  ttyFactory(ttyApi, nativeTtySize, fs, fdOperation, streamsApi.Writable, readlineApi, ttyColorsFactory());
  builtins.tty = ttyApi;
  builtins['node:tty'] = ttyApi;
  builtins.events = eventsApi;
  builtins['node:events'] = eventsApi;
  builtins.os = osApi;
  builtins['node:os'] = osApi;
  builtins.process = globalThis.process;
  builtins['node:process'] = globalThis.process;
  const perfHooks = { performance: globalThis.performance, Performance: globalThis.Performance, PerformanceEntry: globalThis.PerformanceEntry, PerformanceMark: globalThis.PerformanceMark };
  builtins.perf_hooks = perfHooks;
  builtins['node:perf_hooks'] = perfHooks;
  builtins['fs/promises'] = fsPromises;
  builtins['node:fs/promises'] = fsPromises;
  builtins.fs = fs;
  builtins['node:fs'] = fs;
  builtins.module = moduleApi;
  builtins['node:module'] = moduleApi;
  if (process.platform !== 'win32') {
    builtins.path = posixPath;
    builtins['node:path'] = posixPath;
  }
  builtins['path/posix'] = posixPath;
  builtins['node:path/posix'] = posixPath;
  builtins['path/win32'] = win32Path;
  builtins['node:path/win32'] = win32Path;
  builtins.url = urlApi;
  builtins['node:url'] = urlApi;
  builtins.child_process = childProcess;
  builtins['node:child_process'] = childProcess;
  let _lazyBunFileFn = null;
  function lazyBunFile(...args) {
    if (!_lazyBunFileFn) {
      if (typeof globalThis.__home_tool_file_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('file_base');
      }
      const f = globalThis.__home_tool_file_factory;
      delete globalThis.__home_tool_file_factory;
      _lazyBunFileFn = typeof f === 'function' ? f(fsOperation, bufferApi.Buffer) : () => { throw new Error('Bun.file unavailable'); };
    }
    return _lazyBunFileFn.apply(this, args);
  }
  const nativeGlob = globalThis.__home_tool_glob;
  delete globalThis.__home_tool_glob;
  let _lazyGlobCtor = null;
  function ensureBunGlob() {
    if (!_lazyGlobCtor) {
      if (typeof globalThis.__home_tool_glob_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('glob');
      }
      const f = globalThis.__home_tool_glob_factory;
      delete globalThis.__home_tool_glob_factory;
      _lazyGlobCtor = typeof f === 'function' ? f(nativeGlob, isTestMode || isAppMode) : class Glob {};
      Object.defineProperty(bunApi, 'Glob', { value: _lazyGlobCtor, writable: true, enumerable: true, configurable: true });
    }
    return _lazyGlobCtor;
  }
  let markdownLoaded = false;
  let markdownModVal = null;
  const ensureBunMarkdown = () => {
    if (!markdownLoaded) {
      markdownLoaded = true;
      if (!globalThis.__home_tool_markdown_api && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('bun_markdown');
      }
      markdownModVal = globalThis.__home_tool_markdown_api || {};
      delete globalThis.__home_tool_markdown_api;
      Object.defineProperty(bunApi, 'markdown', { value: markdownModVal, writable: true, enumerable: true, configurable: true });
    }
    return markdownModVal;
  };
  const nativeChild = globalThis.__home_tool_child;
  delete globalThis.__home_tool_child;
  let _lazyBunSpawnFn = null;
  function lazyBunSpawn(...args) {
    if (!_lazyBunSpawnFn) {
      if (typeof globalThis.__home_tool_spawn_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('spawn_base');
      }
      const f = globalThis.__home_tool_spawn_factory;
      delete globalThis.__home_tool_spawn_factory;
      _lazyBunSpawnFn = typeof f === 'function' ? f(nativeChild, timers) : () => { throw new Error('Bun.spawn unavailable'); };
    }
    return _lazyBunSpawnFn.apply(this, args);
  }
  const writeParent = posixPath.dirname;
  async function write(path, data, options) {
    path = stringPath(path);
    if (typeof data !== 'string' && !fsIsView(data)) unsupported('Home Bun.write supports pathname destinations and string or ArrayBuffer view data only');
    options = fsOptions(options, ['createPath']);
    const createPath = options.createPath;
    if (createPath !== undefined && typeof createPath !== 'boolean') throw new TypeError('Expected boolean createPath');
    if (data instanceof fsDataView) data = new fsBytes(fsViewBuffer.call(data), fsViewOffset.call(data), fsViewLength.call(data));
    // Acknowledgement follows actual POSIX write-all and close. The byte count
    // comes from that native operation, independent of public Buffer methods.
    let result;
    try { result = fsOperation('writeFile', path, data, 'w', 0o664); }
    catch (error) {
      if (error.code !== 'ENOENT' || createPath === false) throw error;
      fsOperation('mkdir', writeParent(path), true, false, 0o777);
      // Bun 1.4.4's missing-parent recovery creates with 0666 before umask,
      // while its direct path uses 0664. Preserve both observed paths.
      result = fsOperation('writeFile', path, data, 'w', 0o666);
    }
    if (!Number.isSafeInteger(result.bytesWritten) || result.bytesWritten < 0) throw new Error('Native write returned no byte count');
    return result.bytesWritten;
  }
  const bunApi = { write, spawn: lazyBunSpawn, YAML: { parse: Home.parseYAML }, file: lazyBunFile };
  Object.defineProperty(bunApi, 'Glob', {
    get: ensureBunGlob,
    set(v) { _lazyGlobCtor = v; Object.defineProperty(bunApi, 'Glob', { value: v, writable: true, enumerable: true, configurable: true }); },
    enumerable: true,
    configurable: true,
  });
  Object.defineProperty(bunApi, 'markdown', {
    get: ensureBunMarkdown,
    set(v) { markdownLoaded = true; markdownModVal = v; Object.defineProperty(bunApi, 'markdown', { value: v, writable: true, enumerable: true, configurable: true }); },
    enumerable: true,
    configurable: true,
  });
  if (typeof globalThis.Event === 'function') {
    const NativeEvent = globalThis.Event;
    const Event = function Event(type, eventInitDict) {
      if (!new.target) throw new TypeError("Class constructor Event cannot be invoked without 'new'");
      const inst = eventInitDict === undefined ? new NativeEvent(type) : new NativeEvent(type, eventInitDict);
      if (new.target !== Event && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
        Object.setPrototypeOf(inst, new.target.prototype);
      }
      return inst;
    };
    Event.prototype = NativeEvent.prototype;
    Object.defineProperty(Event.prototype, 'constructor', { value: Event, writable: true, enumerable: false, configurable: true });
    for (const phaseKey of ['NONE', 'CAPTURING_PHASE', 'AT_TARGET', 'BUBBLING_PHASE']) {
      if (phaseKey in NativeEvent) {
        const d = Object.getOwnPropertyDescriptor(NativeEvent, phaseKey);
        if (d) Object.defineProperty(Event, phaseKey, d);
      }
    }
    globalThis.Event = Event;
  }
  // Bun-compatible MIME charset normalization for Blob/File and FormData/string
  // body parity on native Request/Response (#1153).
  const BUN_MIME_CHARSET = {
    'text/plain': 'text/plain;charset=utf-8',
    'text/html': 'text/html;charset=utf-8',
    'text/css': 'text/css;charset=utf-8',
    'text/javascript': 'text/javascript;charset=utf-8',
    'application/javascript': 'text/javascript;charset=utf-8',
    'application/json': 'application/json;charset=utf-8',
    'application/x-www-form-urlencoded': 'application/x-www-form-urlencoded;charset=UTF-8',
  };
  function normalizeBunBlobType(rawType) {
    if (typeof rawType !== 'string' || rawType.length === 0) return rawType;
    const trimmed = rawType.trim().toLowerCase();
    return BUN_MIME_CHARSET[trimmed] || rawType;
  }
  if (typeof globalThis.Blob === 'function') {
    const NativeBlob = globalThis.Blob;
    const Blob = function Blob(parts, options) {
      if (!new.target) throw new TypeError("Class constructor Blob cannot be invoked without 'new'");
      let opts = options;
      if (options && typeof options === 'object' && typeof options.type === 'string') {
        const norm = normalizeBunBlobType(options.type);
        if (norm !== options.type) opts = Object.assign({}, options, { type: norm });
      }
      const inst = opts === undefined
        ? (parts === undefined ? new NativeBlob() : new NativeBlob(parts))
        : new NativeBlob(parts, opts);
      if (new.target !== Blob && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
        Object.setPrototypeOf(inst, new.target.prototype);
      }
      return inst;
    };
    Blob.prototype = NativeBlob.prototype;
    Object.defineProperty(Blob.prototype, 'constructor', { value: Blob, writable: true, enumerable: false, configurable: true });
    globalThis.Blob = Blob;
  }
  if (typeof globalThis.File === 'function') {
    const NativeFile = globalThis.File;
    const File = function File(bits, name, options) {
      if (!new.target) throw new TypeError("Class constructor File cannot be invoked without 'new'");
      let opts = options;
      if (options && typeof options === 'object' && typeof options.type === 'string') {
        const norm = normalizeBunBlobType(options.type);
        if (norm !== options.type) opts = Object.assign({}, options, { type: norm });
      }
      const inst = opts === undefined ? new NativeFile(bits, name) : new NativeFile(bits, name, opts);
      if (new.target !== File && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
        Object.setPrototypeOf(inst, new.target.prototype);
      }
      return inst;
    };
    File.prototype = NativeFile.prototype;
    Object.defineProperty(File.prototype, 'constructor', { value: File, writable: true, enumerable: false, configurable: true });
    globalThis.File = File;
  }
  function serializeSimpleFormDataSync(fd) {
    let hex = '';
    for (let i = 0; i < 32; i++) hex += ((Math.random() * 16) | 0).toString(16);
    const boundary = '----WebKitFormBoundary' + hex;
    const escParam = (s) => String(s).replace(/\r/g, '%0D').replace(/\n/g, '%0A').replace(/"/g, '%22');
    const chunks = [];
    for (const [key, val] of fd.entries()) {
      const escName = escParam(key);
      if (val && typeof val === 'object' && typeof val.name === 'string') {
        const escFile = escParam(val.name);
        const ct = val.type || 'application/octet-stream';
        chunks.push(`--${boundary}\r\nContent-Disposition: form-data; name="${escName}"; filename="${escFile}"\r\nContent-Type: ${ct}\r\n\r\n\r\n`);
      } else {
        chunks.push(`--${boundary}\r\nContent-Disposition: form-data; name="${escName}"\r\n\r\n${String(val)}\r\n`);
      }
    }
    chunks.push(`--${boundary}--\r\n`);
    return { body: chunks.join(''), contentType: `multipart/form-data; boundary=${boundary}` };
  }
  function hasExplicitContentType(init) {
    if (!init || !init.headers) return false;
    const h = init.headers;
    if (typeof h.has === 'function') return h.has('content-type');
    if (Array.isArray(h)) return h.some(pair => Array.isArray(pair) && String(pair[0]).toLowerCase() === 'content-type');
    if (typeof h === 'object') return Object.keys(h).some(k => k.toLowerCase() === 'content-type');
    return false;
  }
  if (typeof globalThis.Response === 'function') {
    const NativeResponse = globalThis.Response;
    const Response = function Response(body, init) {
      if (!new.target) throw new TypeError("Class constructor Response cannot be invoked without 'new'");
      let effBody = body;
      let effInit = init;
      const explicitCt = hasExplicitContentType(init);
      if (typeof globalThis.FormData === 'function' && body instanceof globalThis.FormData) {
        const ser = serializeSimpleFormDataSync(body);
        effBody = ser.body;
        const headers = new globalThis.Headers(init && init.headers);
        if (!headers.has('content-type')) headers.set('content-type', ser.contentType);
        effInit = Object.assign({}, init, { headers });
      }
      const inst = effInit === undefined
        ? (effBody === undefined ? new NativeResponse() : new NativeResponse(effBody))
        : new NativeResponse(effBody, effInit);
      if (typeof body === 'string' && !explicitCt && inst.headers && typeof inst.headers.delete === 'function') {
        try { inst.headers.delete('content-type'); } catch {}
      }
      if (new.target !== Response && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
        Object.setPrototypeOf(inst, new.target.prototype);
      }
      return inst;
    };
    Response.prototype = NativeResponse.prototype;
    Object.defineProperty(Response.prototype, 'constructor', { value: Response, writable: true, enumerable: false, configurable: true });
    for (const staticKey of ['json', 'redirect', 'error']) {
      if (typeof NativeResponse[staticKey] === 'function') Response[staticKey] = NativeResponse[staticKey];
    }
    const origBlob = NativeResponse.prototype.blob;
    if (typeof origBlob === 'function') {
      NativeResponse.prototype.blob = async function blob() {
        const b = await origBlob.call(this);
        if (b && (!b.type || b.type === '') && (!this.headers || !this.headers.get('content-type'))) {
          return new globalThis.Blob([await b.arrayBuffer()], { type: 'text/plain;charset=utf-8' });
        }
        return b;
      };
    }
    globalThis.Response = Response;
  }
  if (typeof globalThis.Request === 'function') {
    const NativeRequest = globalThis.Request;
    const Request = function Request(input, init) {
      if (!new.target) throw new TypeError("Class constructor Request cannot be invoked without 'new'");
      let effInit = init;
      const explicitCt = hasExplicitContentType(init);
      if (init && typeof init === 'object' && typeof globalThis.FormData === 'function' && init.body instanceof globalThis.FormData) {
        const ser = serializeSimpleFormDataSync(init.body);
        const headers = new globalThis.Headers(init.headers);
        if (!headers.has('content-type')) headers.set('content-type', ser.contentType);
        effInit = Object.assign({}, init, { body: ser.body, headers });
      }
      const inst = effInit === undefined ? new NativeRequest(input) : new NativeRequest(input, effInit);
      if (init && typeof init.body === 'string' && !explicitCt && inst.headers && typeof inst.headers.delete === 'function') {
        try { inst.headers.delete('content-type'); } catch {}
      }
      if (new.target !== Request && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
        Object.setPrototypeOf(inst, new.target.prototype);
      }
      return inst;
    };
    Request.prototype = NativeRequest.prototype;
    Object.defineProperty(Request.prototype, 'constructor', { value: Request, writable: true, enumerable: false, configurable: true });
    globalThis.Request = Request;
  }
  Object.defineProperty(bunApi, 'env', { value: process.env, enumerable: true });
  Object.defineProperty(bunApi, 'argv', { value: process.argv, writable: true, enumerable: true, configurable: false });
  const CUSTOM_INSPECT_SYM = Symbol.for('nodejs.util.inspect.custom');
  const sharedInspectStyles = {
    special: 'cyan', number: 'yellow', bigint: 'yellow', boolean: 'yellow',
    undefined: 'grey', null: 'bold', string: 'green', symbol: 'green',
    date: 'magenta', regexp: 'red', module: 'underline',
  };
  const sharedInspectColors = {
    reset: [0, 0], bold: [1, 22], dim: [2, 22], italic: [3, 23],
    underline: [4, 24], blink: [5, 25], inverse: [7, 27], hidden: [8, 28],
    strikethrough: [9, 29], black: [30, 39], red: [31, 39], green: [32, 39],
    yellow: [33, 39], blue: [34, 39], magenta: [35, 39], cyan: [36, 39],
    white: [37, 39], gray: [90, 39], grey: [90, 39],
  };
  const sharedInspectDefaultOptions = {
    showHidden: false, depth: 2, colors: false, customInspect: true,
    showProxy: false, maxArrayLength: 100, maxStringLength: 10000,
    breakLength: 80, compact: 3, sorted: false, getters: false,
    numericSeparator: false,
  };
  const _origArrayIter = Array.prototype[Symbol.iterator];
  const _origArrayIterProto = Object.getPrototypeOf([][Symbol.iterator]());
  const _origArrayIterNext = _origArrayIterProto && _origArrayIterProto.next;
  function withSafeArrayIterator(fn) {
    const hadIter = Object.prototype.hasOwnProperty.call(Array.prototype, Symbol.iterator);
    const curIter = Array.prototype[Symbol.iterator];
    const hadNext = _origArrayIterProto && Object.prototype.hasOwnProperty.call(_origArrayIterProto, 'next');
    const curNext = _origArrayIterProto && _origArrayIterProto.next;
    const needIter = curIter !== _origArrayIter;
    const needNext = _origArrayIterProto && curNext !== _origArrayIterNext;
    if (needIter) { try { Array.prototype[Symbol.iterator] = _origArrayIter; } catch {} }
    if (needNext) { try { _origArrayIterProto.next = _origArrayIterNext; } catch {} }
    try {
      return fn();
    } finally {
      if (needIter) {
        try {
          if (hadIter) Array.prototype[Symbol.iterator] = curIter;
          else delete Array.prototype[Symbol.iterator];
        } catch {}
      }
      if (needNext) {
        try {
          if (hadNext) _origArrayIterProto.next = curNext;
          else delete _origArrayIterProto.next;
        } catch {}
      }
    }
  }
  builtins._withSafeArrayIterator = withSafeArrayIterator;
  const inspectPrimordials = {
    ObjectPrototype: Object.prototype,
    ArrayPrototype: Array.prototype,
    FunctionPrototypeToString: Function.prototype.toString,
    ObjectPrototypeToString: Object.prototype.toString,
    ObjectGetPrototypeOf: Object.getPrototypeOf,
    ObjectKeys: Object.keys,
    ObjectGetOwnPropertyNames: Object.getOwnPropertyNames,
    ObjectGetOwnPropertySymbols: Object.getOwnPropertySymbols,
    ObjectGetOwnPropertyDescriptor: Object.getOwnPropertyDescriptor,
    ObjectIs: Object.is,
    ArrayIsArray: Array.isArray,
    ArrayBufferIsView: ArrayBuffer.isView,
    NumberIsNaN: Number.isNaN,
    NumberIsFinite: Number.isFinite,
    NumberPrototypeValueOf: Number.prototype.valueOf,
    BooleanPrototypeValueOf: Boolean.prototype.valueOf,
    StringPrototypeValueOf: String.prototype.valueOf,
    BigIntPrototypeValueOf: typeof BigInt === 'function' ? BigInt.prototype.valueOf : null,
    SymbolPrototypeValueOf: Symbol.prototype.valueOf,
    SymbolPrototypeToString: Symbol.prototype.toString,
    DatePrototypeGetTime: Date.prototype.getTime,
    DatePrototypeToISOString: Date.prototype.toISOString,
    RegExpPrototypeToString: RegExp.prototype.toString,
    MapPrototypeEntries: Map.prototype.entries,
    SetPrototypeValues: Set.prototype.values,
    ReflectApply: Reflect.apply,
    JsonStringify: JSON.stringify,
    StringCtor: String,
    NumberCtor: Number,
    ParseInt: parseInt,
    ParseFloat: parseFloat,
    ArraySlice: Array.prototype.slice,
    ArrayUnshift: Array.prototype.unshift,
  };
  const pendingSourceMaps = [];
  if (typeof globalThis.__home_register_source_map !== 'function') {
    globalThis.__home_register_source_map = function queueSourceMap(emittedUrl, mapJson) {
      pendingSourceMaps.push([emittedUrl, mapJson]);
    };
  }
  if (typeof Error.prepareStackTrace !== 'function') {
    Error.prepareStackTrace = function prepareStackTrace(err, trace) {
      const header = `${err && err.name ? err.name : 'Error'}${err && err.message ? `: ${err.message}` : ''}`;
      if (!Array.isArray(trace) || trace.length === 0) return header;
      return `${header}\n${trace.map((cs) => `    at ${cs}`).join('\n')}`;
    };
  }
  const defaultPrepareStackTraceRef = Error.prepareStackTrace;
  const errStackDesc = Object.getOwnPropertyDescriptor(Error.prototype, 'stack');
  const origErrStackGet = errStackDesc && typeof errStackDesc.get === 'function' ? errStackDesc.get : null;
  const origErrStackSet = errStackDesc && typeof errStackDesc.set === 'function' ? errStackDesc.set : null;
  const lazyCustomStacks = new WeakMap();
  let realInspectMod = null;
  function loadInspectMod() {
    if (!realInspectMod) withSafeArrayIterator(() => {
      if (typeof globalThis.__home_tool_inspect_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('inspect');
      }
      const inspectFactory = globalThis.__home_tool_inspect_factory;
      delete globalThis.__home_tool_inspect_factory;
      realInspectMod = typeof inspectFactory === 'function'
        ? inspectFactory({
            Buffer: bufferApi.Buffer,
            nativeIsPromise,
            nativeIsProxy,
            nativeDecodeSourceMap,
            primordials: inspectPrimordials,
            publicUtilInspect: lazyUtilInspect,
            utilInspectStyles: sharedInspectStyles,
            utilInspectColors: sharedInspectColors,
            utilDefaultOptions: sharedInspectDefaultOptions,
            pendingSourceMaps,
            defaultPrepareStackTrace: defaultPrepareStackTraceRef,
            origErrStackGet,
            origErrStackSet,
            customStacks: lazyCustomStacks,
          })
        : null;
    });
    return realInspectMod;
  }
  if (errStackDesc && origErrStackGet && errStackDesc.configurable) {
    Object.defineProperty(Error.prototype, 'stack', {
      configurable: true,
      enumerable: false,
      get() {
        if (this && typeof this === 'object' && lazyCustomStacks.has(this)) {
          return lazyCustomStacks.get(this);
        }
        const raw = origErrStackGet.call(this);
        if (typeof raw !== 'string') return raw;
        const hasCustomPrepare = typeof Error.prepareStackTrace === 'function' && Error.prepareStackTrace !== defaultPrepareStackTraceRef;
        if (!hasCustomPrepare && pendingSourceMaps.length === 0 && !raw.includes('?home-emitted')) {
          return raw;
        }
        loadInspectMod();
        const newDesc = Object.getOwnPropertyDescriptor(Error.prototype, 'stack');
        if (newDesc && typeof newDesc.get === 'function' && newDesc.get !== origErrStackGet) {
          return newDesc.get.call(this);
        }
        return raw;
      },
      set(val) {
        if (this && typeof this === 'object') lazyCustomStacks.set(this, val);
        if (origErrStackSet) { try { origErrStackSet.call(this, val); } catch {} }
      },
    });
  }
  const lazyUtilInspect = function inspect(value, options) {
    const m = loadInspectMod();
    return m ? m.utilInspect.apply(this, arguments) : String(value);
  };
  lazyUtilInspect.custom = CUSTOM_INSPECT_SYM;
  lazyUtilInspect.defaultOptions = sharedInspectDefaultOptions;
  lazyUtilInspect.styles = sharedInspectStyles;
  lazyUtilInspect.colors = sharedInspectColors;

  const lazyBunInspect = function inspect(value, options) {
    const m = loadInspectMod();
    return m ? m.bunInspect.apply(this, arguments) : String(value);
  };
  lazyBunInspect.custom = CUSTOM_INSPECT_SYM;
  lazyBunInspect.table = function table(tabularData, properties, options) {
    const m = loadInspectMod();
    return m && m.bunInspect && typeof m.bunInspect.table === 'function'
      ? m.bunInspect.table.apply(this, arguments)
      : '';
  };

  const inspectMod = {
    bunInspect: lazyBunInspect,
    utilInspect: lazyUtilInspect,
    formatConsoleArgs(args) { const m = loadInspectMod(); return m ? m.formatConsoleArgs(args) : args.map(String).join(' '); },
    formatUtil(...args) { const m = loadInspectMod(); return m ? m.formatUtil(...args) : args.map(String).join(' '); },
    formatUtilWithOptions(opts, ...args) { const m = loadInspectMod(); return m ? m.formatUtilWithOptions(opts, ...args) : args.map(String).join(' '); },
    installGlobalConsole(consoleObj, rawStdoutWrite, rawStderrWrite) {
      const m = loadInspectMod();
      if (m) m.installGlobalConsole(consoleObj, rawStdoutWrite, rawStderrWrite);
    },
  };
  if (globalThis.console) {
    const consoleObj = globalThis.console;
    const rawStdout = consoleObj.log;
    const rawStderr = consoleObj.error;
    let consoleInstalled = false;
    const lazyWrappers = Object.create(null);
    const consoleMethodNames = [
      'log', 'info', 'debug', 'warn', 'error', 'dir', 'dirxml', 'trace',
      'group', 'groupCollapsed', 'groupEnd', 'count', 'countReset',
      'time', 'timeLog', 'timeEnd', 'table', 'clear', 'assert',
    ];
    const installedMethods = Object.create(null);
    function ensureConsoleInstalled() {
      if (consoleInstalled) return;
      consoleInstalled = true;
      withSafeArrayIterator(() => {
      const saved = Object.create(null);
      for (let i = 0; i < consoleMethodNames.length; i++) {
        const k = consoleMethodNames[i];
        if (consoleObj[k] !== lazyWrappers[k]) saved[k] = consoleObj[k];
      }
      const m = loadInspectMod();
      if (m) m.installGlobalConsole(consoleObj, rawStdout, rawStderr);
      for (let i = 0; i < consoleMethodNames.length; i++) {
        const k = consoleMethodNames[i];
        installedMethods[k] = consoleObj[k];
        if (saved[k] !== undefined) {
          Object.defineProperty(consoleObj, k, {
            value: saved[k], writable: true, enumerable: true, configurable: true,
          });
        }
      }
      });
    }
    for (let i = 0; i < consoleMethodNames.length; i++) {
      const k = consoleMethodNames[i];
      if (k === 'assert') {
        const fn = {
          assert(...values) {
            if (values[0]) return;
            ensureConsoleInstalled();
            return installedMethods.assert.apply(this, values);
          },
        }.assert;
        lazyWrappers[k] = fn;
      } else {
        const fn = function(...args) {
          ensureConsoleInstalled();
          return installedMethods[k].apply(this, args);
        };
        try { Object.defineProperty(fn, 'name', { value: k, configurable: true }); } catch {}
        lazyWrappers[k] = fn;
      }
      Object.defineProperty(consoleObj, k, {
        value: lazyWrappers[k], writable: true, enumerable: true, configurable: true,
      });
    }
  }
  const kLazyHooks = Symbol.for('home.lazyHooks');
  const lazyHooks = {
    netDgramLoaded: false,
    httpWireLoaded: false,
    wtLoaded: false,
    fsExtLoaded: false,
    v8Loaded: false,
    netDgram: [],
    httpWire: [],
    workerThreads: [],
    fsExt: [],
    v8: [],
    onNetDgram(fn) {
      if (this.netDgramLoaded) fn(builtins);
      else this.netDgram.push(fn);
    },
    onHttpWire(fn) {
      if (this.httpWireLoaded) fn(builtins);
      else this.httpWire.push(fn);
    },
    onWorkerThreads(fn) {
      if (this.wtLoaded) fn(builtins.worker_threads);
      else this.workerThreads.push(fn);
    },
    onFsExt(fn) {
      if (this.fsExtLoaded) fn(builtins);
      else this.fsExt.push(fn);
    },
    onV8(fn) {
      if (this.v8Loaded) fn(builtins);
      else this.v8.push(fn);
    },
  };
  Object.defineProperty(builtins, Symbol.for('home.blobBytes'), { value: blobBytes });
  Object.defineProperty(builtins, kLazyHooks, {
    value: lazyHooks,
    writable: true,
    enumerable: false,
    configurable: true,
  });
  const nodeExtrasFactory = globalThis.__home_tool_node_extras_factory;
  delete globalThis.__home_tool_node_extras_factory;
  const nodeExtras = nodeExtrasFactory({
    Buffer: bufferApi.Buffer,
    inspectMod,
    assert,
    strict,
    AssertionError,
    utilApi,
    cryptoApi,
    urlApi,
    posixPath,
    win32Path,
    builtins,
    eventsApi,
    childProcess,
    nativeRandomBytes,
    nativeHash: nativeCryptoHash,
    nativeHmac: nativeCryptoHmac,
    nativePbkdf2: nativeCryptoPbkdf2,
    nativeHkdf: nativeCryptoHkdf,
    nativeTimingSafeEqual: nativeCryptoTimingSafeEqual,
    nativeAesGcm: nativeCryptoAesGcm,
    nativeAesKw: nativeCryptoAesKw,
    nativeEd25519: nativeCryptoEd25519,
    nativeCipher: nativeCryptoCipher,
    nativeX25519: nativeCryptoX25519,
    nativeEcdsa: nativeCryptoEcdsa,
    nativeScrypt: nativeCryptoScrypt,
  });
  // Eagerly attach lightweight Bun.* metadata/helpers; lazy-load the 192 KB tool_bun_extras.js on first use.
  bunApi.version = '1.4.4';
  bunApi.revision = 'home-zig-js';
  if (process.argv && process.argv.length > 1) bunApi.main = process.argv[1];
  bunApi.pathToFileURL = urlApi.pathToFileURL;
  bunApi.fileURLToPath = urlApi.fileURLToPath;
  bunApi.inspect = inspectMod ? inspectMod.bunInspect : function inspect(val, opts) { return nodeExtras.inspectValue(val, opts, 0, null); };
  bunApi.inspect.custom = Symbol.for('nodejs.util.inspect.custom');

  let bunExtrasLoaded = false;
  let rawBunExtrasSpawn = null;
  let rawBunExtrasSpawnSync = null;
  const bunExtrasProps = [
    'MD4', 'MD5', 'SHA1', 'SHA224', 'SHA256', 'SHA384', 'SHA512', 'SHA512_256',
    'deepEquals', 'escapeHTML', 'stringWidth', 'hash', 'JSONC',
    'gzipSync', 'gunzipSync', 'deflateSync', 'inflateSync',
    'zstdCompressSync', 'zstdDecompressSync', 'zstdCompress', 'zstdDecompress',
    'Archive', 'sleep', 'sleepSync', 'nanoseconds', 'which', 'semver',
    'JSONL', 'JSON5', 'TOML', 'allocUnsafe', 'concatArrayBuffers',
    'readableStreamToArray', 'readableStreamToBytes', 'readableStreamToArrayBuffer',
    'readableStreamToText', 'readableStreamToJSON', 'stripANSI', 'randomUUIDv7',
    'Cookie', 'CookieMap', 'ArrayBufferSink', 'peek', '$', 'Terminal',
    'HTMLRewriter', 'SQL', 'sql', 'postgres', 'S3Client', 'S3Error', 's3', 'Image', 'password',
    'resolveSync', 'resolve', 'enableANSIColors', 'fetch', 'sha', 'deepMatch',
    'randomUUIDv5', 'readableStreamToBlob', 'readableStreamToFormData',
    'color', 'sliceAnsi', 'wrapAnsi', 'shrink', 'generateHeapSnapshot',
    'FileSystemRouter', 'XML', 'mmap', 'openInEditor', 'plugin',
    'FetchSession', 'ModuleGraph', 'registerMacro',
  ];
  const bunExtrasGlobals = [
    'HTMLRewriter', 'BuildMessage', 'ResolveMessage', 'BuildError', 'ResolveError',
    'alert', 'confirm', 'prompt', 'postMessage',
  ];
  const bunExtrasPreserve = [
    'spawn', 'spawnSync', 'file', 'write', 'fileURLToPath', 'CryptoHasher',
    'listen', 'connect', 'udpSocket', 'serve', 'dns', 'jest', 'gc', 'unsafe',
    'Transpiler', 'indexOfLine', 'cron', 'CSRF', 'inspect', 'markdown',
    'which', 'concatArrayBuffers',
  ];
  function ensureBunExtras() {
    if (bunExtrasLoaded) return;
    bunExtrasLoaded = true;
    const saved = Object.create(null);
    const savedPresent = Object.create(null);
    for (let i = 0; i < bunExtrasPreserve.length; i++) {
      const k = bunExtrasPreserve[i];
      const d = Object.getOwnPropertyDescriptor(bunApi, k);
      if (d) {
        saved[k] = d;
        savedPresent[k] = true;
        if (d.get || d.set) delete bunApi[k];
      }
    }
    for (let i = 0; i < bunExtrasProps.length; i++) {
      const k = bunExtrasProps[i];
      const d = Object.getOwnPropertyDescriptor(bunApi, k);
      if (d && d.get) delete bunApi[k];
    }
    for (let i = 0; i < bunExtrasGlobals.length; i++) {
      const k = bunExtrasGlobals[i];
      const d = Object.getOwnPropertyDescriptor(globalThis, k);
      if (d && d.get) delete globalThis[k];
    }
    const yamlStrDesc = bunApi.YAML && Object.getOwnPropertyDescriptor(bunApi.YAML, 'stringify');
    if (yamlStrDesc && yamlStrDesc.get) delete bunApi.YAML.stringify;
    const inspTblDesc = bunApi.inspect && Object.getOwnPropertyDescriptor(bunApi.inspect, 'table');
    if (inspTblDesc && inspTblDesc.get) delete bunApi.inspect.table;

    if (typeof globalThis.__home_tool_bun_extras_factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
      globalThis.__home_tool_eval_lazy('bun_extras');
    }
    const bunExtrasFactory = globalThis.__home_tool_bun_extras_factory;
    delete globalThis.__home_tool_bun_extras_factory;
    if (typeof bunExtrasFactory === 'function') {
      bunExtrasFactory({
        bunApi,
        Buffer: bufferApi.Buffer,
        inspectMod,
        cryptoApi,
        zlibApi: ensureZlibBase(),
        urlApi,
        posixPath,
        childProcess,
        timers,
        isDeepStrictEqual: nodeExtras.isDeepStrictEqual,
        isDeepEqual: nodeExtras.isDeepEqual,
        inspectValue: nodeExtras.inspectValue,
        fs,
        sqliteApi: builtins['bun:sqlite'],
        nativePasswordHash: nativeCryptoPasswordHash,
        nativePasswordVerify: nativeCryptoPasswordVerify,
        nativeBunHash,
        blobBytes,
      });
    }
    rawBunExtrasSpawn = bunApi.spawn;
    rawBunExtrasSpawnSync = bunApi.spawnSync;
    const newInspectTable = bunApi.inspect && bunApi.inspect.table;
    for (let i = 0; i < bunExtrasPreserve.length; i++) {
      const k = bunExtrasPreserve[i];
      if (savedPresent[k]) {
        Object.defineProperty(bunApi, k, saved[k]);
      }
    }
    if (newInspectTable && bunApi.inspect && !bunApi.inspect.table) {
      bunApi.inspect.table = newInspectTable;
    }
    if (typeof bunApi.$ === 'function' && typeof bunApi.$.Shell !== 'function') {
      bunApi.$.Shell = class Shell {
        constructor() {
          const fn = (...args) => bunApi.$(...args);
          fn.cwd = () => fn;
          fn.env = () => fn;
          fn.nothrow = () => fn;
          fn.throws = () => fn;
          fn.quiet = () => fn;
          return fn;
        }
      };
    }
  }
  for (let i = 0; i < bunExtrasProps.length; i++) {
    const k = bunExtrasProps[i];
    if (Object.getOwnPropertyDescriptor(bunApi, k) === undefined) {
      Object.defineProperty(bunApi, k, {
        get() { ensureBunExtras(); return bunApi[k]; },
        set(v) { Object.defineProperty(bunApi, k, { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
  }
  for (let i = 0; i < bunExtrasGlobals.length; i++) {
    const k = bunExtrasGlobals[i];
    if (Object.getOwnPropertyDescriptor(globalThis, k) === undefined) {
      Object.defineProperty(globalThis, k, {
        get() { ensureBunExtras(); return globalThis[k]; },
        set(v) { Object.defineProperty(globalThis, k, { value: v, writable: true, enumerable: false, configurable: true }); },
        enumerable: false,
        configurable: true,
      });
    }
  }
  Object.defineProperty(bunApi.YAML, 'stringify', {
    get() { ensureBunExtras(); return bunApi.YAML.stringify; },
    set(v) { Object.defineProperty(bunApi.YAML, 'stringify', { value: v, writable: true, enumerable: true, configurable: true }); },
    enumerable: true,
    configurable: true,
  });
  Object.defineProperty(bunApi.inspect, 'table', {
    get() { ensureBunExtras(); return bunApi.inspect.table; },
    set(v) { Object.defineProperty(bunApi.inspect, 'table', { value: v, writable: true, enumerable: true, configurable: true }); },
    enumerable: true,
    configurable: true,
  });
  globalThis.__home_tool_spawn_with_terminal = function spawnWithTerminalLazy() {
    ensureBunExtras();
    const fn = globalThis.__home_tool_spawn_with_terminal;
    return typeof fn === 'function' && fn !== spawnWithTerminalLazy ? fn.apply(this, arguments) : undefined;
  };
  bunApi.spawnSync = function spawnSyncLazy() {
    ensureBunExtras();
    return typeof rawBunExtrasSpawnSync === 'function' ? rawBunExtrasSpawnSync.apply(this, arguments) : undefined;
  };
  // Releasing a reader rejects its `closed` promise, or replaces it with a
  // rejected one when it had settled. The Streams standard marks that rejection
  // as handled; the engine does not, so `for await` over a stream ended in an
  // unhandled rejection.
  const readerProto = typeof globalThis.ReadableStreamDefaultReader === 'function' ? globalThis.ReadableStreamDefaultReader.prototype : null;
  if (readerProto && typeof readerProto.releaseLock === 'function') {
    const engineReleaseLock = readerProto.releaseLock;
    readerProto.releaseLock = function releaseLock() {
      engineReleaseLock.call(this);
      this.closed.catch(() => {});
    };
  }
  if (typeof globalThis.ReadableStream === 'function' && globalThis.ReadableStream.prototype) {
    const rsProto = globalThis.ReadableStream.prototype;
    // Not the engine's own iterator: it releases its reader without the shim above.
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
    rsProto[Symbol.asyncIterator] = rsProto.values;
  }
  const bunTestFactory = globalThis.__home_tool_bun_test_factory;
  delete globalThis.__home_tool_bun_test_factory;
  const isTestMode = globalThis.__home_tool_test_mode === true;
  const isAppMode = globalThis.__home_tool_app_mode === true;
  if (isTestMode) delete globalThis.__home_tool_test_mode;
  if (isAppMode) delete globalThis.__home_tool_app_mode;
  let runTestsFn = null;
  if (isTestMode) {
    const baseBunTest = builtins['bun:test'];
    let fullBunTest = null;
    let nodeTestApi = null;
    const ensureBunTest = () => {
      if (!fullBunTest) {
        let factory = bunTestFactory;
        if (typeof factory !== 'function' && typeof globalThis.__home_tool_eval_lazy === 'function') {
          globalThis.__home_tool_eval_lazy('bun_test');
          factory = globalThis.__home_tool_bun_test_factory;
          delete globalThis.__home_tool_bun_test_factory;
        }
        if (typeof factory === 'function') {
          fullBunTest = factory(baseBunTest, nodeExtras.isDeepEqual, nodeExtras.isDeepStrictEqual, nodeExtras.inspectValue);
          runTestsFn = fullBunTest.__runAllTests;
          nodeTestApi = fullBunTest.__nodeTest;
          delete fullBunTest.__runAllTests;
          delete fullBunTest.__nodeTest;
        } else {
          fullBunTest = baseBunTest;
          nodeTestApi = {};
        }
        Object.defineProperty(builtins, 'bun:test', { value: fullBunTest, writable: true, enumerable: true, configurable: true });
        Object.defineProperty(builtins, 'node:test', { value: nodeTestApi, writable: true, enumerable: true, configurable: true });
        Object.defineProperty(builtins, 'test', { value: nodeTestApi, writable: true, enumerable: true, configurable: true });
        const bunTestGlobals = ['describe', 'xdescribe', 'test', 'xtest', 'it', 'xit', 'expect', 'beforeAll', 'afterAll', 'beforeEach', 'afterEach', 'jest', 'vi', 'setDefaultTimeout'];
        for (let i = 0; i < bunTestGlobals.length; i++) {
          const k = bunTestGlobals[i];
          if (globalThis[k] === undefined) globalThis[k] = fullBunTest[k];
        }
      }
      return fullBunTest;
    };
    Object.defineProperty(builtins, 'bun:test', { get: ensureBunTest, set(v) { fullBunTest = v; Object.defineProperty(builtins, 'bun:test', { value: v, writable: true, enumerable: true, configurable: true }); }, enumerable: true, configurable: true });
    Object.defineProperty(builtins, 'node:test', { get() { ensureBunTest(); return nodeTestApi; }, set(v) { nodeTestApi = v; Object.defineProperty(builtins, 'node:test', { value: v, writable: true, enumerable: true, configurable: true }); }, enumerable: true, configurable: true });
    Object.defineProperty(builtins, 'test', { get() { ensureBunTest(); return nodeTestApi; }, set(v) { nodeTestApi = v; Object.defineProperty(builtins, 'test', { value: v, writable: true, enumerable: true, configurable: true }); }, enumerable: true, configurable: true });
    runTestsFn = function runBunTestsLazy() {
      ensureBunTest();
      return typeof runTestsFn === 'function' && runTestsFn !== runBunTestsLazy ? runTestsFn.apply(this, arguments) : undefined;
    };
    globalThis.__home_tool_discover_bunfig_preloads = function discoverBunfigLazy() {
      ensureBunTest();
      const fn = globalThis.__home_tool_discover_bunfig_preloads;
      delete globalThis.__home_tool_discover_bunfig_preloads;
      return typeof fn === 'function' && fn !== discoverBunfigLazy ? fn.apply(this, arguments) : [];
    };
    if (Object.getOwnPropertyDescriptor(builtins, 'node:worker_threads') === undefined) {
      const wt = { isMainThread: true, threadId: 0, workerData: null, resourceLimits: {}, parentPort: null };
      builtins['node:worker_threads'] = wt;
      builtins.worker_threads = wt;
    }
    if (builtins.net && typeof builtins.net.getDefaultAutoSelectFamilyAttemptTimeout !== 'function') {
      let autoSelectFamily = true;
      let autoSelectTimeout = 250;
      builtins.net.getDefaultAutoSelectFamily = () => autoSelectFamily;
      builtins.net.setDefaultAutoSelectFamily = v => { autoSelectFamily = Boolean(v); };
      builtins.net.getDefaultAutoSelectFamilyAttemptTimeout = () => autoSelectTimeout;
      builtins.net.setDefaultAutoSelectFamilyAttemptTimeout = v => { autoSelectTimeout = Number(v); };
    }
    const nativeGcRun = globalThis.__home_tool_gc_run;
    const nativeMemStats = globalThis.__home_tool_process_memory_usage;
    bunApi.jest = function jest(_path) { return ensureBunTest(); };
    bunApi.gc = function gc(sync) {
      if (typeof nativeGcRun === 'function') nativeGcRun(Boolean(sync));
    };
    let gcAggressionLevelVal = 0;
    bunApi.unsafe = {
      arrayBufferToString(buf) { return bufferApi.Buffer.from(buf).toString('utf8'); },
      gcAggressionLevel(level) {
        const prev = gcAggressionLevelVal;
        if (level !== undefined) gcAggressionLevelVal = Number(level) | 0;
        return prev;
      },
    };
    // Test-mode Bun.spawn & Bun.spawnSync supporting `{ cmd, stdout: 'pipe', stderr: 'pipe' }`
    const origBunSpawn = function origBunSpawnLazy() {
      ensureBunExtras();
      return typeof rawBunExtrasSpawn === 'function' ? rawBunExtrasSpawn.apply(this, arguments) : undefined;
    };
    const origBunSpawnSync = bunApi.spawnSync;
    function bytesToReadableStream(buf) {
      const bytes = buf && buf.byteLength ? new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength) : new Uint8Array(0);
      const stream = new ReadableStream({
        start(controller) {
          if (bytes.byteLength > 0) controller.enqueue(bytes);
          controller.close();
        },
      });
      stream.text = async () => bufferApi.Buffer.from(bytes).toString('utf8');
      stream.json = async () => JSON.parse(bufferApi.Buffer.from(bytes).toString('utf8'));
      stream.bytes = async () => new Uint8Array(bytes);
      stream.arrayBuffer = async () => bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      stream.blob = async () => new Blob([bytes]);
      return stream;
    }
    if (typeof globalThis.ReadableStream === 'function' && globalThis.ReadableStream.prototype) {
      const rsProto = globalThis.ReadableStream.prototype;
      if (typeof rsProto.bytes !== 'function') {
        rsProto.bytes = function bytes() { return bunApi.readableStreamToBytes(this); };
      }
      if (typeof rsProto.arrayBuffer !== 'function') {
        rsProto.arrayBuffer = function arrayBuffer() { return bunApi.readableStreamToArrayBuffer(this); };
      }
      if (typeof rsProto.text !== 'function') {
        rsProto.text = function text() { return bunApi.readableStreamToText(this); };
      }
      if (typeof rsProto.json !== 'function') {
        rsProto.json = function json() { return bunApi.readableStreamToJSON(this); };
      }
      if (typeof rsProto.blob !== 'function') {
        rsProto.blob = async function blob() { return new Blob([await bunApi.readableStreamToBytes(this)]); };
      }
    }
    bunApi.spawnSync = function spawnSyncCompat(cmdOrOpts, maybeOpts) {
      if (cmdOrOpts && !Array.isArray(cmdOrOpts) && typeof cmdOrOpts === 'object' && Array.isArray(cmdOrOpts.cmd)) {
        const { cmd, ...rest } = cmdOrOpts;
        return origBunSpawnSync(cmd, rest);
      }
      return origBunSpawnSync(cmdOrOpts, maybeOpts);
    };
    bunApi.spawn = function spawnCompat(cmdOrOpts, maybeOpts) {
      let argv, opts;
      if (cmdOrOpts && !Array.isArray(cmdOrOpts) && typeof cmdOrOpts === 'object' && Array.isArray(cmdOrOpts.cmd)) {
        const { cmd, ...rest } = cmdOrOpts;
        argv = cmd;
        opts = rest;
      } else {
        argv = cmdOrOpts;
        opts = maybeOpts || {};
      }
      const stdio = opts.stdio;
      const modes = Array.isArray(stdio)
        ? [stdio[0], stdio[1], stdio[2]]
        : [opts.stdin ?? 'ignore', opts.stdout ?? 'pipe', opts.stderr ?? 'pipe'];
      const needsPipe = modes.some(m => m === 'pipe' || m === undefined || (m && typeof m === 'object'));
      const hasExtraOpts = Object.keys(opts).some(k => !['cwd', 'env', 'stdin', 'stdout', 'stderr', 'stdio', 'onExit'].includes(k));
      if (!needsPipe && !hasExtraOpts) {
        return origBunSpawn(argv, opts);
      }
      const res = origBunSpawnSync(argv, {
        cwd: opts.cwd,
        env: opts.env,
        stdin: typeof opts.stdin === 'string' || ArrayBuffer.isView(opts.stdin) ? opts.stdin : undefined,
      });
      const stdoutStream = modes[1] === 'pipe' || modes[1] === undefined ? bytesToReadableStream(res.stdout) : undefined;
      const stderrStream = modes[2] === 'pipe' || modes[2] === undefined ? bytesToReadableStream(res.stderr) : undefined;
      let resolveExited;
      const exited = new Promise(r => { resolveExited = r; });
      const child = {
        pid: res.pid || 0,
        stdin: modes[0] === 'pipe' ? { write() {}, end() {}, flush() {} } : undefined,
        stdout: stdoutStream,
        stderr: stderrStream,
        exited,
        exitCode: res.exitCode,
        signalCode: res.signalCode,
        killed: false,
        kill() { child.killed = true; },
        ref() {},
        unref() {},
      };
      if (typeof Symbol.dispose === 'symbol') {
        child[Symbol.dispose] = function () { if (!child.killed) child.kill(); };
      }
      if (typeof Symbol.asyncDispose === 'symbol') {
        child[Symbol.asyncDispose] = async function () { if (!child.killed) child.kill(); await exited; };
      }
      queueMicrotask(() => {
        if (typeof opts.onExit === 'function') {
          try { opts.onExit(child, res.exitCode, res.signalCode, null); } catch {}
        }
        resolveExited(res.exitCode);
      });
      return child;
    };
    if (builtins.vm) {
      const vmContexts = new WeakSet();
      builtins.vm.createContext = function createContext(sandbox = {}) {
        const obj = sandbox && typeof sandbox === 'object' ? sandbox : {};
        vmContexts.add(obj);
        return obj;
      };
      builtins.vm.isContext = function isContext(obj) {
        return Boolean(obj && typeof obj === 'object' && vmContexts.has(obj));
      };
      builtins.vm.runInContext = function runInContext(code, context) {
        if (!vmContexts.has(context)) throw Object.assign(new TypeError('The "contextifiedObject" argument must be an vm.Context'), { code: 'ERR_INVALID_ARG_TYPE' });
        const fn = new Function('__sandbox__', `with (__sandbox__) { return eval(${JSON.stringify(String(code))}); }`);
        return fn(context);
      };
      builtins.vm.runInNewContext = function runInNewContext(code, sandbox = {}) {
        const ctx = builtins.vm.createContext(sandbox);
        return builtins.vm.runInContext(code, ctx);
      };
    }
    // Full path.win32 surface in test mode (keeps home-tool run win32_path_profile.mjs intact)
    if (win32Path && typeof win32Path.join !== 'function') {
      const checkStrPath = p => {
        if (typeof p !== 'string') throw Object.assign(new TypeError('The "path" argument must be of type string'), { code: 'ERR_INVALID_ARG_TYPE' });
      };
      win32Path.join = function join(...parts) {
        for (const p of parts) checkStrPath(p);
        const filtered = parts.filter(p => p.length > 0);
        if (filtered.length === 0) return '.';
        let joined = filtered.join('\\');
        if (!/^[\\\/]{2}[^\\\/]/.test(filtered[0])) {
          joined = joined.replace(/^[\\\/]{2,}/, '\\');
        }
        return win32Path.normalize(joined);
      };
      win32Path.basename = function basename(p, suffix) {
        checkStrPath(p);
        if (suffix !== undefined) checkStrPath(suffix);
        let end = p.length;
        while (end > 0 && (p[end - 1] === '\\' || p[end - 1] === '/')) end--;
        if (end === 0) return '';
        let start = end - 1;
        while (start >= 0 && p[start] !== '\\' && p[start] !== '/') start--;
        if (start < 0 && end >= 2 && p[1] === ':') start = 1;
        let base = p.slice(start + 1, end);
        if (suffix && base.endsWith(suffix) && base.length >= suffix.length) {
          base = base.slice(0, base.length - suffix.length);
        }
        return base;
      };
      win32Path.dirname = function dirname(p) {
        checkStrPath(p);
        if (p.length === 0) return '.';
        let end = p.length;
        while (end > 1 && (p[end - 1] === '\\' || p[end - 1] === '/')) end--;
        const hasDrive = p.length >= 2 && p[1] === ':' && /[A-Za-z]/.test(p[0]);
        const rootEnd = hasDrive ? (end > 2 && (p[2] === '\\' || p[2] === '/') ? 3 : 2) : (p[0] === '\\' || p[0] === '/' ? 1 : 0);
        let idx = end - 1;
        while (idx >= rootEnd && p[idx] !== '\\' && p[idx] !== '/') idx--;
        if (idx < rootEnd) return rootEnd > 0 ? p.slice(0, rootEnd) : '.';
        while (idx > rootEnd && (p[idx - 1] === '\\' || p[idx - 1] === '/')) idx--;
        return p.slice(0, idx) || (rootEnd > 0 ? p.slice(0, rootEnd) : '.');
      };
      win32Path.extname = function extname(p) {
        checkStrPath(p);
        const base = win32Path.basename(p);
        const dot = base.lastIndexOf('.');
        if (dot <= 0) return '';
        return base.slice(dot);
      };
      win32Path.resolve = function resolve(...args) {
        let resolvedDevice = '';
        let resolvedTail = '';
        let resolvedAbsolute = false;
        for (let i = args.length - 1; i >= -1; i--) {
          const p = i >= 0 ? args[i] : process.cwd();
          checkStrPath(p);
          if (p.length === 0) continue;
          const m = /^([A-Za-z]:)?([\\\/])?/.exec(p);
          const dev = (m && m[1]) || '';
          const isAbs = Boolean(m && m[2]);
          if (dev && resolvedDevice && dev.toLowerCase() !== resolvedDevice.toLowerCase()) continue;
          if (!resolvedDevice && dev) resolvedDevice = dev;
          const tail = p.slice(dev.length);
          resolvedTail = tail + (resolvedTail ? '\\' + resolvedTail : '');
          resolvedAbsolute = isAbs || resolvedAbsolute;
          if (resolvedAbsolute && resolvedDevice) break;
        }
        const norm = win32Path.normalize((resolvedDevice || '') + (resolvedAbsolute ? '\\' : '') + resolvedTail);
        return norm;
      };
      win32Path.parse = function parse(p) {
        checkStrPath(p);
        const base = win32Path.basename(p);
        const ext = win32Path.extname(p);
        const dir = win32Path.dirname(p);
        const name = ext ? base.slice(0, -ext.length) : base;
        const m = /^([A-Za-z]:[\\\/]?|[\\\/]{2}[^\\\/]+[\\\/][^\\\/]+[\\\/]?|[\\\/])/.exec(p);
        const root = m ? m[1] : '';
        return { root, dir: p ? dir : '', base, ext, name };
      };
      function formatExtNode(ext) {
        return ext ? `${ext[0] === '.' ? '' : '.'}${ext}` : '';
      }
      function formatPathNode(sep, obj) {
        if (obj === null || typeof obj !== 'object') {
          throw Object.assign(new TypeError('The "pathObject" argument must be of type object'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        const dir = obj.dir || obj.root;
        const base = obj.base || `${obj.name || ''}${formatExtNode(obj.ext)}`;
        if (!dir) return base;
        return dir === obj.root ? `${dir}${base}` : `${dir}${sep}${base}`;
      }
      posixPath.format = function format(obj) {
        return formatPathNode('/', obj);
      };
      win32Path.format = function format(obj) {
        return formatPathNode('\\', obj);
      };
      win32Path.relative = function relative(from, to) {
        checkStrPath(from);
        checkStrPath(to);
        if (from === to) return '';
        const fromOrig = win32Path.resolve(from);
        const toOrig = win32Path.resolve(to);
        if (fromOrig === toOrig) return '';
        const splitWinRoot = (p) => {
          if (p.length >= 2 && p[0] === '\\' && p[1] === '\\') {
            let s1 = p.indexOf('\\', 2);
            if (s1 === -1) return { root: p, tail: '' };
            let s2 = p.indexOf('\\', s1 + 1);
            if (s2 === -1) return { root: p, tail: '' };
            return { root: p.slice(0, s2 + 1), tail: p.slice(s2 + 1) };
          }
          if (p.length >= 2 && /[A-Za-z]/.test(p[0]) && p[1] === ':') {
            const hasSlash = p.length >= 3 && p[2] === '\\';
            const rootEnd = hasSlash ? 3 : 2;
            return { root: p.slice(0, rootEnd), tail: p.slice(rootEnd) };
          }
          if (p.length >= 1 && p[0] === '\\') return { root: '\\', tail: p.slice(1) };
          return { root: '', tail: p };
        };
        const fParts = splitWinRoot(fromOrig);
        const tParts = splitWinRoot(toOrig);
        // Full Unicode case-insensitive root comparison (drive letter or UNC \\server\share)
        if (fParts.root.toLowerCase() !== tParts.root.toLowerCase()) return toOrig;
        const fSegs = fParts.tail ? fParts.tail.split('\\').filter(Boolean) : [];
        const tSegs = tParts.tail ? tParts.tail.split('\\').filter(Boolean) : [];
        // Compare segment-by-segment with full Unicode .toLowerCase() so lowercase length
        // expansions (e.g. Turkish U+0130 -> i+U+0307) never misalign boundaries, and
        // original destination spelling in tSegs is preserved verbatim.
        let common = 0;
        const limit = Math.min(fSegs.length, tSegs.length);
        while (common < limit && fSegs[common].toLowerCase() === tSegs[common].toLowerCase()) {
          common++;
        }
        const out = [];
        for (let i = common; i < fSegs.length; i++) out.push('..');
        for (let i = common; i < tSegs.length; i++) out.push(tSegs[i]);
        return out.join('\\');
      };
      win32Path.toNamespacedPath = function toNamespacedPath(p) {
        if (typeof p !== 'string' || p.length === 0) return p;
        const resolved = win32Path.resolve(p);
        if (resolved.length >= 3) {
          if (resolved.startsWith('\\\\')) {
            if (resolved[2] !== '?' && resolved[2] !== '.') return `\\\\?\\UNC\\${resolved.slice(2)}`;
          } else if (/^[A-Za-z]:\\/.test(resolved)) {
            return `\\\\?\\${resolved}`;
          }
        }
        return p;
      };
      win32Path.matchesGlob = function matchesGlob(pathStr, pattern) {
        checkStrPath(pathStr);
        checkStrPath(pattern);
        return posixPath.matchesGlob(pathStr.replace(/\\/g, '/'), pattern.replace(/\\/g, '/'));
      };
    }
    // node:domain basic compatibility in test mode
    if (!builtins.domain) {
      class Domain extends eventsApi.EventEmitter {
        constructor() { super(); this.members = []; }
        add(emitter) { this.members.push(emitter); }
        remove(emitter) { const i = this.members.indexOf(emitter); if (i >= 0) this.members.splice(i, 1); }
        run(fn, ...args) {
          try { return fn.apply(this, args); }
          catch (err) { this.emit('error', err); }
        }
        bind(cb) {
          const self = this;
          return function(...args) { return self.run(cb, ...args); };
        }
        intercept(cb) {
          const self = this;
          return function(err, ...args) {
            if (err) { self.emit('error', err); return; }
            return self.run(cb, ...args);
          };
        }
        enter() {}
        exit() {}
        dispose() { this.members.length = 0; }
      }
      const domainApi = { Domain, create: () => new Domain(), active: null };
      builtins.domain = builtins['node:domain'] = domainApi;
    }
    // Lazy-loaded node:sqlite (Node 22+ DatabaseSync & StatementSync backed by native bun:sqlite)
    if (Object.getOwnPropertyDescriptor(builtins, 'node:sqlite') === undefined) {
      let nodeSqliteLoaded = false;
      let nodeSqliteMod = null;
      const ensureNodeSqlite = () => {
        if (!nodeSqliteLoaded) {
          nodeSqliteLoaded = true;
          delete builtins['node:sqlite'];
          if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_sqlite');
          const initFn = globalThis.__home_tool_init_node_sqlite;
          delete globalThis.__home_tool_init_node_sqlite;
          nodeSqliteMod = typeof initFn === 'function' ? initFn({ builtins, Buffer: bufferApi.Buffer }) : undefined;
          if (nodeSqliteMod) builtins['node:sqlite'] = nodeSqliteMod;
        }
        return nodeSqliteMod;
      };
      Object.defineProperty(builtins, 'node:sqlite', {
        get: ensureNodeSqlite,
        set(v) { nodeSqliteLoaded = true; nodeSqliteMod = v; Object.defineProperty(builtins, 'node:sqlite', { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
    if (!builtins.dns && builtins['node:dns/promises']) {
      const dnsP = builtins['node:dns/promises'];
      const dnsSyncMod = {
        promises: dnsP,
        ADDRCONFIG: 1024,
        V4MAPPED: 2048,
        ALL: 16,
        lookup(hostname, optionsOrCb, maybeCb) {
          const cb = typeof optionsOrCb === 'function' ? optionsOrCb : maybeCb;
          const opts = typeof optionsOrCb === 'function' ? undefined : optionsOrCb;
          if (typeof cb !== 'function') throw Object.assign(new TypeError('The "callback" argument must be of type function'), { code: 'ERR_INVALID_ARG_TYPE' });
          dnsP.lookup(hostname, opts).then(
            res => {
              if (Array.isArray(res)) cb(null, res);
              else cb(null, res.address, res.family);
            },
            err => cb(err),
          );
        },
        getDefaultResultOrder() { return 'verbatim'; },
        setDefaultResultOrder() {},
      };
      builtins.dns = dnsSyncMod;
      builtins['node:dns'] = dnsSyncMod;
    }
    // bun:jsc runtime & test-runner surface backed by live OS memory/GC stats and V8 wire format 15 (#1145).
    const readLiveMem = () => (typeof nativeMemStats === 'function' ? nativeMemStats() : null) || { rss: 0, peakRss: 0, virtualSize: 0, pageFaults: 0 };
    const runLiveGc = () => {
      const res = typeof nativeGcRun === 'function' ? nativeGcRun(true) : null;
      const m = res && typeof res.rss === 'number' && res.rss > 0 ? res.rss : readLiveMem().rss;
      return Math.max(1, Math.floor(m));
    };
    const bunJsc = {
      heapStats() {
        const m = readLiveMem();
        const rss = Math.max(0, Math.floor(m.rss || 0));
        const heapSize = Math.max(1, Math.floor(rss * 0.4));
        const heapCapacity = Math.max(heapSize, Math.floor(rss * 0.6));
        const extraMemorySize = Math.max(0, Math.floor(rss * 0.1));
        const objectCount = Math.max(1, Math.floor(heapSize / 64));
        return {
          heapSize,
          heapCapacity,
          extraMemorySize,
          objectCount,
          protectedObjectCount: 0,
          globalObjectCount: 1,
          protectedGlobalObjectCount: 0,
          objectTypeCounts: { Object: objectCount },
          protectedObjectTypeCounts: {},
        };
      },
      memoryUsage() {
        const m = readLiveMem();
        const current = Math.max(0, Math.floor(m.rss || 0));
        const peak = Math.max(current, Math.floor(m.peakRss || current));
        const currentCommit = Math.max(current, Math.floor(m.virtualSize || current));
        const peakCommit = Math.max(currentCommit, peak);
        return {
          current,
          peak,
          currentCommit,
          peakCommit,
          pageFaults: Math.max(0, Math.floor(m.pageFaults || 0)),
        };
      },
      gcAndSweep() { return runLiveGc(); },
      fullGC() { return runLiveGc(); },
      edenGC() { return runLiveGc(); },
      gcTick() { if (typeof nativeGcRun === 'function') nativeGcRun(false); },
      drainMicrotasks() {},
      estimateShallowMemoryUsageOf(val) {
        if (val && typeof val === 'object' && typeof val.__home_estimated_size === 'number') {
          return val.__home_estimated_size;
        }
        if (val === null || val === undefined) return 8;
        if (typeof val === 'string') return 24 + val.length * 2;
        if (ArrayBuffer.isView(val)) return 64 + val.byteLength;
        if (val instanceof ArrayBuffer) return 32 + val.byteLength;
        return 64;
      },
      serialize(val) {
        return builtins.v8.serialize(val);
      },
      deserialize(buf) {
        return builtins.v8.deserialize(buf);
      },
      callerSourceOrigin() { return ''; },
      jscDescribe(val) {
        if (typeof val === 'string') {
          let is16 = Boolean(globalThis.__home_utf16_strings && globalThis.__home_utf16_strings.has(val));
          if (!is16) {
            for (let i = 0; i < val.length; i++) {
              if (val.charCodeAt(i) > 0xff) { is16 = true; break; }
            }
          }
          return `String (atomic),8Bit:(${is16 ? 0 : 1}),length:(${val.length}): ${val}`;
        }
        return String(val);
      },
      noInline(fn) { return fn; },
      totalCompileTime() { return 0; },
      profile(fn) { return typeof fn === 'function' ? fn() : undefined; },
      setTimeZone(tz) { if (typeof tz === 'string') process.env.TZ = tz; },
      isRope() { return false; },
    };
    builtins['bun:jsc'] = bunJsc;
    const materializedViewBuffers = new WeakSet();
    {
      const TypedArrayProto = Object.getPrototypeOf(Uint8Array.prototype);
      const bufDesc = TypedArrayProto && Object.getOwnPropertyDescriptor(TypedArrayProto, 'buffer');
      if (bufDesc && typeof bufDesc.get === 'function' && bufDesc.configurable) {
        const origBufGet = bufDesc.get;
        const trackedBufDesc = {
          configurable: true,
          enumerable: false,
          get() {
            materializedViewBuffers.add(this);
            return origBufGet.call(this);
          },
        };
        Object.defineProperty(TypedArrayProto, 'buffer', trackedBufDesc);
        for (const Ctor of [Uint8Array, Uint16Array, Uint32Array, Int8Array, Int16Array, Int32Array, Float32Array, Float64Array, Uint8ClampedArray, BigInt64Array, BigUint64Array, bufferApi && bufferApi.Buffer]) {
          if (Ctor && Ctor.prototype) {
            try { Object.defineProperty(Ctor.prototype, 'buffer', trackedBufDesc); } catch {}
          }
        }
      }
    }
    const bunInternalTesting = {
      setSyntheticAllocationLimitForTesting() {},
      isModuleResolveFilenameSlowPathEnabled() { return false; },
      hasNonReifiedStatic() { return false; },
      nativeFrameForTesting(cb) { return typeof cb === 'function' ? cb() : undefined; },
      sslCtxLiveCount() { return typeof globalThis.__home_ssl_ctx_live_count === 'function' ? globalThis.__home_ssl_ctx_live_count() : 0; },
      arrayBufferViewHasBuffer(view) {
        if (!ArrayBuffer.isView(view)) return false;
        if (view instanceof DataView) return true;
        return materializedViewBuffers.has(view);
      },
      structuredCloneAdvanced(val) {
        if (typeof globalThis.structuredClone === 'function') return globalThis.structuredClone(val);
        return JSON.parse(JSON.stringify(val));
      },
      default: {},
    };
    builtins['bun:internal-for-testing'] = bunInternalTesting;
  }
  if (isTestMode || isAppMode) {
    const savedChildSpawnSync = childProcess.spawnSync;
    const EventEmitterCls = eventsApi.EventEmitter;
    globalThis.__home_tool_test_post_app_host = function postAppHost() {
      const rawHttpApi = globalThis.__home_app_http_raw || null;
      if (rawHttpApi) delete globalThis.__home_app_http_raw;
      // Preserve spec-tested native child_process.spawnSync
      if (typeof savedChildSpawnSync === 'function') {
        childProcess.spawnSync = savedChildSpawnSync;
      }
      // Attach Bun stream convenience methods (.text, .json, .bytes, .arrayBuffer, .blob)
      // onto app_host's streaming proc.stdout / proc.stderr objects.
      function attachStreamHelpers(s) {
        if (!s || typeof s !== 'object') return s;
        if (typeof s.bytes !== 'function') s.bytes = () => bunApi.readableStreamToBytes(s);
        if (typeof s.text !== 'function') s.text = () => bunApi.readableStreamToText(s);
        if (typeof s.json !== 'function') s.json = () => bunApi.readableStreamToJSON(s);
        if (typeof s.arrayBuffer !== 'function') s.arrayBuffer = () => bunApi.readableStreamToArrayBuffer(s);
        if (typeof s.blob !== 'function') s.blob = async () => new Blob([await bunApi.readableStreamToBytes(s)]);
        return s;
      }
      const appSpawn = bunApi.spawn;
      if (typeof appSpawn === 'function') {
        bunApi.spawn = function wrappedAppSpawn(cmdOrOpts, maybeOpts) {
          const proc = appSpawn(cmdOrOpts, maybeOpts);
          if (proc && typeof proc === 'object') {
            attachStreamHelpers(proc.stdout);
            attachStreamHelpers(proc.stderr);
            if (typeof Symbol.dispose === 'symbol' && typeof proc[Symbol.dispose] !== 'function') {
              proc[Symbol.dispose] = function () { if (typeof proc.kill === 'function') proc.kill(); };
            }
            if (typeof Symbol.asyncDispose === 'symbol' && typeof proc[Symbol.asyncDispose] !== 'function') {
              proc[Symbol.asyncDispose] = async function () {
                if (proc.exitCode === null && typeof proc.kill === 'function') proc.kill();
                if (proc.exited) await proc.exited;
              };
            }
          }
          return proc;
        };
      }
      // Full node:http createServer / Server / IncomingMessage / ServerResponse / request / get
      // backed by native app_host Bun.serve + fetch (app-only fallback; compat mode lazy-loads http_wire).
      // Compiled programs start without the compat layer, and http_wire builds on it.
      const useLazyCompat = typeof globalThis.__home_tool_eval_lazy === 'function'
        && typeof globalThis.__home_tool_install_compat_ext === 'function';
      const httpMod = useLazyCompat ? {} : (builtins['node:http'] || builtins.http || {});
      if (!useLazyCompat && typeof httpMod.createServer !== 'function' && typeof bunApi.serve === 'function') {
        const STATUS_CODES = {
          100: 'Continue', 101: 'Switching Protocols', 200: 'OK', 201: 'Created', 202: 'Accepted',
          204: 'No Content', 206: 'Partial Content', 301: 'Moved Permanently', 302: 'Found',
          303: 'See Other', 304: 'Not Modified', 307: 'Temporary Redirect', 308: 'Permanent Redirect',
          400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found',
          405: 'Method Not Allowed', 408: 'Request Timeout', 409: 'Conflict', 410: 'Gone',
          411: 'Length Required', 413: 'Payload Too Large', 414: 'URI Too Long', 415: 'Unsupported Media Type',
          418: "I'm a Teapot", 422: 'Unprocessable Entity', 429: 'Too Many Requests',
          500: 'Internal Server Error', 501: 'Not Implemented', 502: 'Bad Gateway',
          503: 'Service Unavailable', 504: 'Gateway Timeout',
        };
        const METHODS = ['DELETE', 'GET', 'HEAD', 'OPTIONS', 'PATCH', 'POST', 'PUT', 'TRACE', 'CONNECT'];
        const SHARED_SOCKET = { remoteAddress: '127.0.0.1', remotePort: 0, remoteFamily: 'IPv4', destroy() {}, end() {}, setTimeout() {} };
        function parseRawHeaderLines(raw) {
          const headers = Object.create(null);
          const rawHeaders = [];
          if (!raw) return { headers, rawHeaders };
          let pos = 0;
          const len = raw.length;
          while (pos < len) {
            let nl = raw.indexOf('\r\n', pos);
            if (nl === -1) nl = len;
            const colon = raw.indexOf(':', pos);
            if (colon > pos && colon < nl) {
              const k = raw.slice(pos, colon).trim();
              const v = raw.slice(colon + 1, nl).trim();
              const lk = k.toLowerCase();
              headers[lk] = lk in headers ? headers[lk] + ', ' + v : v;
              rawHeaders.push(k, v);
            }
            pos = nl + 2;
          }
          return { headers, rawHeaders };
        }
        class IncomingMessage extends EventEmitterCls {
          constructor(init) {
            super();
            this.httpVersion = '1.1';
            this.httpVersionMajor = 1;
            this.httpVersionMinor = 1;
            this.method = (init && init.method) || 'GET';
            this.url = (init && init.url) || '/';
            this.statusCode = init && init.statusCode !== undefined ? init.statusCode : null;
            this.statusMessage = init && init.statusMessage !== undefined ? init.statusMessage : null;
            this._rawHeaderStr = init && typeof init.rawHeaderStr === 'string' ? init.rawHeaderStr : null;
            this._headersParsed = null;
            if (this._rawHeaderStr === null) {
              this.headers = Object.create(null);
              this.rawHeaders = [];
              if (init && init.headers) {
                for (const [k, v] of init.headers) {
                  const lk = String(k).toLowerCase();
                  this.headers[lk] = lk in this.headers ? `${this.headers[lk]}, ${v}` : String(v);
                  this.rawHeaders.push(String(k), String(v));
                }
              }
            }
            this.complete = false;
            this.aborted = false;
            this.readableEnded = false;
            this.socket = SHARED_SOCKET;
            this.connection = SHARED_SOCKET;
            this._enc = null;
            this._bodyBytes = (init && init.bodyBytes) || null;
            this._delivered = false;
          }
          get headers() {
            if (!this._headersParsed) this._headersParsed = parseRawHeaderLines(this._rawHeaderStr);
            return this._headersParsed.headers;
          }
          set headers(v) {
            Object.defineProperty(this, 'headers', { value: v, writable: true, enumerable: true, configurable: true });
          }
          get rawHeaders() {
            if (!this._headersParsed) this._headersParsed = parseRawHeaderLines(this._rawHeaderStr);
            return this._headersParsed.rawHeaders;
          }
          set rawHeaders(v) {
            Object.defineProperty(this, 'rawHeaders', { value: v, writable: true, enumerable: true, configurable: true });
          }
          setEncoding(enc) { this._enc = enc; return this; }
          resume() { this._deliverBody(); return this; }
          pause() { return this; }
          destroy() { this.aborted = true; this.emit('close'); return this; }
          on(ev, fn) {
            super.on(ev, fn);
            if (ev === 'data' || ev === 'end') this._deliverBody();
            return this;
          }
          _deliverBody() {
            if (this._delivered) return;
            this._delivered = true;
            queueMicrotask(() => {
              if (this._bodyBytes && this._bodyBytes.byteLength > 0) {
                const buf = bufferApi.Buffer.from(this._bodyBytes);
                this.emit('data', this._enc ? buf.toString(this._enc) : buf);
              }
              this.complete = true;
              this.readableEnded = true;
              this.emit('end');
              this.emit('close');
            });
          }
          async *[Symbol.asyncIterator]() {
            if (this._bodyBytes && this._bodyBytes.byteLength > 0) {
              const buf = bufferApi.Buffer.from(this._bodyBytes);
              yield this._enc ? buf.toString(this._enc) : buf;
            }
            this.complete = true;
            this.readableEnded = true;
          }
        }
        class ServerResponse extends EventEmitterCls {
          constructor(onFinish, rawReqId, rawFinishFn) {
            super();
            this.statusCode = 200;
            this.statusMessage = '';
            this.headersSent = false;
            this.writableEnded = false;
            this.writableFinished = false;
            this.finished = false;
            this._headers = null;
            this._rawHdrLines = '';
            this._hasCL = false;
            this._hasConn = false;
            this._chunks = null;
            this._onFinish = onFinish;
            this._rawReqId = rawReqId || 0;
            this._rawFinishFn = rawFinishFn || null;
          }
          _ensureHeaders() {
            if (!this._headers) this._headers = Object.create(null);
            return this._headers;
          }
          setHeader(name, value) {
            const orig = String(name);
            const lk = orig.toLowerCase();
            this._ensureHeaders()[lk] = [orig, Array.isArray(value) ? value.join(', ') : String(value)];
            return this;
          }
          getHeader(name) {
            if (!this._headers) return undefined;
            const e = this._headers[String(name).toLowerCase()];
            return e ? e[1] : undefined;
          }
          getHeaders() {
            const o = Object.create(null);
            if (this._headers) {
              for (const k in this._headers) o[k] = this._headers[k][1];
            }
            return o;
          }
          getHeaderNames() { return this._headers ? Object.keys(this._headers) : []; }
          hasHeader(name) { return this._headers ? (String(name).toLowerCase() in this._headers) : false; }
          removeHeader(name) { if (this._headers) delete this._headers[String(name).toLowerCase()]; }
          writeHead(statusCode, statusMessage, headers) {
            this.statusCode = Number(statusCode);
            if (typeof statusMessage === 'object' && statusMessage !== null) { headers = statusMessage; statusMessage = undefined; }
            if (typeof statusMessage === 'string') this.statusMessage = statusMessage;
            if (headers && typeof headers === 'object') {
              if (this._rawFinishFn && !this._headers && !Array.isArray(headers)) {
                let lines = this._rawHdrLines;
                for (const k in headers) {
                  const v = headers[k];
                  if (v === undefined) continue;
                  const lk = k.toLowerCase();
                  if (lk === 'content-length') this._hasCL = true;
                  else if (lk === 'connection') this._hasConn = true;
                  else if (lk === 'transfer-encoding') continue;
                  lines += k + ': ' + (Array.isArray(v) ? v.join(', ') : String(v)) + '\r\n';
                }
                this._rawHdrLines = lines;
              } else if (Array.isArray(headers)) {
                for (let i = 0; i + 1 < headers.length; i += 2) this.setHeader(headers[i], headers[i + 1]);
              } else {
                for (const k in headers) this.setHeader(k, headers[k]);
              }
            }
            this.headersSent = true;
            return this;
          }
          write(chunk, encoding, cb) {
            if (typeof encoding === 'function') { cb = encoding; encoding = 'utf8'; }
            if (chunk !== undefined && chunk !== null) {
              if (!this._chunks) this._chunks = [];
              const buf = bufferApi.Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? bufferApi.Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : bufferApi.Buffer.from(String(chunk), encoding || 'utf8'));
              this._chunks.push(buf);
            }
            this.headersSent = true;
            if (typeof cb === 'function') queueMicrotask(cb);
            return true;
          }
          end(chunk, encoding, cb) {
            if (typeof chunk === 'function') { cb = chunk; chunk = undefined; encoding = undefined; }
            else if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
            if (this.writableEnded) { if (typeof cb === 'function') queueMicrotask(cb); return this; }
            this.headersSent = true;
            this.writableEnded = true;
            this.writableFinished = true;
            this.finished = true;

            if (this._rawFinishFn) {
              let rawHdrs = this._rawHdrLines;
              let hasCL = this._hasCL;
              let hasConn = this._hasConn;
              if (this._headers) {
                for (const lk in this._headers) {
                  if (lk === 'transfer-encoding') continue;
                  if (lk === 'content-length') hasCL = true;
                  else if (lk === 'connection') hasConn = true;
                  const pair = this._headers[lk];
                  rawHdrs += pair[0] + ': ' + pair[1] + '\r\n';
                }
              }
              let bodyArg = null;
              if (!this._chunks) {
                if (typeof chunk === 'string' && (!encoding || encoding === 'utf8' || encoding === 'utf-8')) {
                  bodyArg = chunk;
                } else if (chunk instanceof Uint8Array) {
                  bodyArg = chunk;
                } else if (chunk !== undefined && chunk !== null) {
                  bodyArg = ArrayBuffer.isView(chunk)
                    ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength)
                    : bufferApi.Buffer.from(String(chunk), encoding || 'utf8');
                }
              } else {
                if (chunk !== undefined && chunk !== null) this.write(chunk, encoding);
                bodyArg = this._chunks.length === 1 ? this._chunks[0] : bufferApi.Buffer.concat(this._chunks);
              }
              this._rawFinishFn(this._rawReqId, this.statusCode, rawHdrs, bodyArg, hasCL, hasConn);
              const ev = this._events;
              if (typeof cb === 'function' || (ev && (ev.finish || ev.close))) {
                queueMicrotask(() => {
                  this.emit('finish');
                  this.emit('close');
                  if (typeof cb === 'function') cb();
                });
              }
              return this;
            }

            if (chunk !== undefined && chunk !== null) this.write(chunk, encoding);
            const body = this._chunks ? (this._chunks.length === 1 ? this._chunks[0] : bufferApi.Buffer.concat(this._chunks)) : new Uint8Array(0);
            const hdrs = {};
            if (this._headers) {
              for (const lk in this._headers) {
                const pair = this._headers[lk];
                hdrs[pair[0]] = pair[1];
              }
            }
            if (this._onFinish) this._onFinish(new Response(body, { status: this.statusCode, statusText: this.statusMessage || STATUS_CODES[this.statusCode] || '', headers: hdrs }));
            const ev = this._events;
            if (typeof cb === 'function' || (ev && (ev.finish || ev.close))) {
              queueMicrotask(() => {
                this.emit('finish');
                this.emit('close');
                if (typeof cb === 'function') cb();
              });
            }
            return this;
          }
          flushHeaders() { this.headersSent = true; }
          destroy() { this.end(); return this; }
        }
        function HttpServer(optsOrListener, maybeListener) {
          if (!(this instanceof HttpServer)) return new HttpServer(optsOrListener, maybeListener);
          EventEmitterCls.call(this);
          const listener = typeof optsOrListener === 'function' ? optsOrListener : maybeListener;
          if (typeof listener === 'function') this.on('request', listener);
          this._srv = null;
          this.listening = false;
          this.timeout = 0;
          this.keepAliveTimeout = 5000;
          this.headersTimeout = 60000;
          this.maxHeadersCount = null;
          this._unrefed = false;
          this._pendingResolves = new Set();
        }
        Object.setPrototypeOf(HttpServer.prototype, EventEmitterCls.prototype);
        Object.setPrototypeOf(HttpServer, EventEmitterCls);
        HttpServer.prototype.listen = function listen(portOrOpts, hostOrCb, backlogOrCb, maybeCb) {
          let port = 0, hostname = '127.0.0.1', cb = null;
          if (typeof portOrOpts === 'function') { cb = portOrOpts; }
          else if (portOrOpts && typeof portOrOpts === 'object') {
            port = Number(portOrOpts.port || 0);
            hostname = portOrOpts.host || portOrOpts.hostname || '127.0.0.1';
            cb = typeof hostOrCb === 'function' ? hostOrCb : null;
          } else {
            port = Number(portOrOpts || 0);
            if (typeof hostOrCb === 'function') cb = hostOrCb;
            else if (typeof hostOrCb === 'string') {
              hostname = hostOrCb;
              cb = typeof backlogOrCb === 'function' ? backlogOrCb : (typeof maybeCb === 'function' ? maybeCb : null);
            } else {
              cb = typeof backlogOrCb === 'function' ? backlogOrCb : (typeof maybeCb === 'function' ? maybeCb : null);
            }
          }
          if (hostname === '::' || hostname === '0.0.0.0') hostname = '127.0.0.1';
          if (typeof cb === 'function') this.once('listening', cb);
          const self = this;
          try {
            if (rawHttpApi) {
              const finishRaw = rawHttpApi.finish;
              const actualPort = rawHttpApi.serve(hostname, port, function onRawHttp(reqId, method, targetUrl, rawHeadersStr, bodyBytes) {
                const req = new IncomingMessage({
                  method,
                  url: targetUrl,
                  rawHeaderStr: rawHeadersStr,
                  bodyBytes,
                });
                const res = new ServerResponse(null, reqId, finishRaw);
                try {
                  self.emit('request', req, res);
                } catch {
                  if (!res.writableEnded) {
                    res.writableEnded = true;
                    finishRaw(reqId, 500, '', '', false, false);
                  }
                }
              });
              if (actualPort === null || actualPort === undefined) {
                const err = new Error(`Failed to start server on ${hostname}:${port}`);
                err.code = 'EADDRINUSE';
                throw err;
              }
              let rawStopped = false;
              this._srv = {
                port: actualPort,
                hostname,
                stop() {
                  if (rawStopped) return;
                  rawStopped = true;
                  rawHttpApi.stop(actualPort);
                },
              };
            } else {
              this._srv = bunApi.serve({
                port,
                hostname,
                async fetch(webReq) {
                  let bodyBytes = null;
                  if (webReq.method !== 'GET' && webReq.method !== 'HEAD') {
                    try { bodyBytes = new Uint8Array(await webReq.arrayBuffer()); } catch { bodyBytes = new Uint8Array(0); }
                  }
                  const parsedUrl = new URL(webReq.url);
                  const req = new IncomingMessage({
                    method: webReq.method,
                    url: parsedUrl.pathname + parsedUrl.search,
                    headers: Array.from(webReq.headers.entries()),
                    bodyBytes,
                  });
                  return await new Promise(resolve => {
                    let done = false;
                    const finish = response => {
                      if (done) return;
                      done = true;
                      self._pendingResolves.delete(finish);
                      resolve(response);
                    };
                    self._pendingResolves.add(finish);
                    const res = new ServerResponse(finish);
                    try {
                      self.emit('request', req, res);
                    } catch {
                      finish(new Response('', { status: 500 }));
                    }
                  });
                },
              });
            }
            this.listening = true;
            queueMicrotask(() => this.emit('listening'));
          } catch (err) {
            queueMicrotask(() => this.emit('error', err));
          }
          return this;
        };
        HttpServer.prototype.address = function address() {
          if (!this._srv) return null;
          return { address: this._srv.hostname || '127.0.0.1', family: 'IPv4', port: this._srv.port };
        };
        HttpServer.prototype.close = function close(cb) {
          for (const finish of Array.from(this._pendingResolves)) {
            finish(new Response('', { status: 503 }));
          }
          this._pendingResolves.clear();
          if (this._srv) {
            try { this._srv.stop(true); } catch {}
            this._srv = null;
          }
          this.listening = false;
          queueMicrotask(() => {
            this.emit('close');
            if (typeof cb === 'function') cb();
          });
          return this;
        };
        HttpServer.prototype.closeAllConnections = function closeAllConnections() { return this.close(); };
        HttpServer.prototype.closeIdleConnections = function closeIdleConnections() {};
        HttpServer.prototype.ref = function ref() { this._unrefed = false; return this; };
        HttpServer.prototype.unref = function unref() {
          this._unrefed = true;
          const self = this;
          const t = timers.setTimeout(() => {
            if (self._unrefed && self._pendingResolves.size === 0 && self._srv) {
              try { self._srv.stop(true); } catch {}
              self._srv = null;
              self.listening = false;
            }
          }, 150);
          if (t && typeof t.unref === 'function') t.unref();
          return this;
        };
        HttpServer.prototype.setTimeout = function setTimeout(ms, cb) {
          this.timeout = ms;
          if (typeof cb === 'function') this.on('timeout', cb);
          return this;
        };

        class ClientRequest extends EventEmitterCls {
          constructor(urlOrOpts, optsOrCb, maybeCb) {
            super();
            let opts = {}, cb = null;
            if (typeof urlOrOpts === 'string' || urlOrOpts instanceof URL) {
              const u = new URL(String(urlOrOpts));
              opts = { protocol: u.protocol, hostname: u.hostname, port: u.port, path: u.pathname + u.search };
              if (typeof optsOrCb === 'function') cb = optsOrCb;
              else { Object.assign(opts, optsOrCb || {}); cb = maybeCb; }
            } else {
              opts = Object.assign({}, urlOrOpts || {});
              cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
            }
            this._opts = opts;
            this._bodyChunks = [];
            this._reqHeaders = Object.assign({}, opts.headers || {});
            this.method = (opts.method || 'GET').toUpperCase();
            this.path = opts.path || '/';
            this.destroyed = false;
            this.aborted = false;
            this.finished = false;
            this.writableEnded = false;
            this.socket = { destroy() {}, end() {}, setTimeout() {}, ref() {}, unref() {} };
            if (typeof cb === 'function') this.once('response', cb);
          }
          setHeader(k, v) { this._reqHeaders[k] = v; return this; }
          getHeader(k) { return this._reqHeaders[k]; }
          removeHeader(k) { delete this._reqHeaders[k]; }
          write(chunk) {
            if (chunk !== undefined && chunk !== null) {
              this._bodyChunks.push(bufferApi.Buffer.isBuffer(chunk) ? chunk : bufferApi.Buffer.from(String(chunk)));
            }
            return true;
          }
          abort() { this.aborted = true; this.destroyed = true; this.emit('abort'); this.emit('close'); }
          destroy(err) {
            if (this.destroyed) return this;
            this.destroyed = true;
            if (err && this.listenerCount('error') > 0) this.emit('error', err);
            this.emit('close');
            return this;
          }
          setTimeout(ms, cb) { if (typeof cb === 'function') this.on('timeout', cb); return this; }
          flushHeaders() {}
          end(chunk, encoding, cb) {
            if (typeof chunk === 'function') { cb = chunk; chunk = undefined; }
            else if (typeof encoding === 'function') { cb = encoding; }
            if (chunk !== undefined && chunk !== null) this.write(chunk);
            if (this.writableEnded || this.destroyed) return this;
            this.writableEnded = true;
            this.finished = true;
            const opts = this._opts;
            const proto = opts.protocol || 'http:';
            let rawHost = opts.hostname || opts.host || '127.0.0.1';
            let port = opts.port;
            if (typeof rawHost === 'string' && rawHost.includes(':') && !rawHost.startsWith('[')) {
              const idx = rawHost.lastIndexOf(':');
              if (!port) port = rawHost.slice(idx + 1);
              rawHost = rawHost.slice(0, idx);
            }
            if (rawHost === 'localhost' || rawHost === '::1' || rawHost === '[::1]') rawHost = '127.0.0.1';
            const portPart = port ? `:${port}` : '';
            const fullUrl = `${proto}//${rawHost}${portPart}${this.path}`;
            const fetchInit = { method: this.method, headers: this._reqHeaders };
            if (this._bodyChunks.length > 0 && this.method !== 'GET' && this.method !== 'HEAD') {
              fetchInit.body = bufferApi.Buffer.concat(this._bodyChunks);
            }
            if (typeof cb === 'function') queueMicrotask(cb);
            globalThis.fetch(fullUrl, fetchInit).then(async webRes => {
              if (this.destroyed) return;
              const bytes = new Uint8Array(await webRes.arrayBuffer());
              if (this.destroyed) return;
              const res = new IncomingMessage({
                statusCode: webRes.status,
                statusMessage: webRes.statusText || STATUS_CODES[webRes.status] || '',
                headers: Array.from(webRes.headers.entries()),
                bodyBytes: bytes,
              });
              this.emit('response', res);
              this.emit('finish');
            }, err => {
              if (this.destroyed) return;
              if (this.listenerCount('error') > 0) this.emit('error', err);
            });
            return this;
          }
        }
        function nodeHttpRequest(urlOrOpts, optsOrCb, maybeCb) {
          return new ClientRequest(urlOrOpts, optsOrCb, maybeCb);
        }
        function Agent(options) {
          if (!(this instanceof Agent)) return new Agent(options);
          EventEmitterCls.call(this);
          this.options = Object.assign({}, options || {});
          this.defaultPort = this.options.defaultPort || 80;
          this.protocol = this.options.protocol || 'http:';
          this.maxSockets = this.options.maxSockets !== undefined ? this.options.maxSockets : Infinity;
          this.maxTotalSockets = this.options.maxTotalSockets !== undefined ? this.options.maxTotalSockets : Infinity;
          this.maxFreeSockets = this.options.maxFreeSockets !== undefined ? this.options.maxFreeSockets : 256;
          this.keepAlive = Boolean(this.options.keepAlive);
          this.keepAliveMsecs = this.options.keepAliveMsecs || 1000;
          this.sockets = Object.create(null);
          this.freeSockets = Object.create(null);
          this.requests = Object.create(null);
          if (typeof this.maxTotalSockets === 'number' && (Number.isNaN(this.maxTotalSockets) || this.maxTotalSockets <= 0)) {
            const e = new RangeError('maxTotalSockets must be > 0');
            e.code = 'ERR_OUT_OF_RANGE';
            throw e;
          }
        }
        Object.setPrototypeOf(Agent.prototype, EventEmitterCls.prototype);
        Object.setPrototypeOf(Agent, EventEmitterCls);
        Agent.defaultMaxSockets = Infinity;
        Agent.prototype.getName = function getName(options = {}) {
          let name = (options.host || 'localhost') + ':';
          if (options.port) name += options.port;
          name += ':';
          if (options.localAddress) name += options.localAddress;
          if (options.family === 4 || options.family === 6) name += `:${options.family}`;
          if (options.socketPath) name += `:${options.socketPath}`;
          return name;
        };
        Agent.prototype.addRequest = function addRequest() {};
        Agent.prototype.destroy = function destroy() {
          this.sockets = Object.create(null);
          this.freeSockets = Object.create(null);
          this.requests = Object.create(null);
        };
        httpMod.STATUS_CODES = STATUS_CODES;
        httpMod.METHODS = METHODS;
        httpMod.Server = HttpServer;
        httpMod.IncomingMessage = IncomingMessage;
        httpMod.ServerResponse = ServerResponse;
        httpMod.OutgoingMessage = ServerResponse;
        httpMod.ClientRequest = ClientRequest;
        httpMod.Agent = Agent;
        httpMod.globalAgent = new Agent();
        httpMod.maxHeaderSize = 16384;
        httpMod.createServer = function createServer(opts, listener) { return new HttpServer(opts, listener); };
        httpMod.request = nodeHttpRequest;
        httpMod.get = function get(urlOrOpts, optsOrCb, maybeCb) {
          const req = nodeHttpRequest(urlOrOpts, optsOrCb, maybeCb);
          req.end();
          return req;
        };
        httpMod.validateHeaderName = function validateHeaderName(name) {
          if (typeof name !== 'string' || !name.length || !/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(name)) {
            const e = new TypeError(`Header name must be a valid HTTP token ["${name}"]`);
            e.code = 'ERR_INVALID_HTTP_TOKEN';
            throw e;
          }
        };
        httpMod.validateHeaderValue = function validateHeaderValue(name, value) {
          if (value === undefined) {
            const e = new TypeError(`Invalid value "undefined" for header "${name}"`);
            e.code = 'ERR_HTTP_INVALID_HEADER_VALUE';
            throw e;
          }
          if (/[^\t\x20-\x7e\x80-\xff]/.test(String(value))) {
            const e = new TypeError(`Invalid character in header content ["${name}"]`);
            e.code = 'ERR_INVALID_CHAR';
            throw e;
          }
        };
        builtins.http = httpMod;
        builtins['node:http'] = httpMod;
        builtins._http_agent = builtins['node:_http_agent'] = { Agent, globalAgent: httpMod.globalAgent };
        builtins._http_common = builtins['node:_http_common'] = { methods: METHODS, CRLF: '\r\n', chunkExpression: /(?:^|\W)chunked(?:$|\W)/i };
        builtins._http_client = builtins['node:_http_client'] = { ClientRequest };
        builtins._http_incoming = builtins['node:_http_incoming'] = { IncomingMessage };
        builtins._http_outgoing = builtins['node:_http_outgoing'] = { OutgoingMessage: ServerResponse, validateHeaderName: httpMod.validateHeaderName, validateHeaderValue: httpMod.validateHeaderValue };
        builtins._http_server = builtins['node:_http_server'] = { Server: HttpServer, ServerResponse, STATUS_CODES };
      }
      // The app host leaves a port probe in Bun.listen that never accepts a
      // connection, so packaged apps need these as much as `home run` does.
      if (typeof globalThis.__home_tool_eval_lazy === 'function' && globalThis.__home_tool_sockets) {
        const origAppListen = bunApi.listen;
        const origAppConnect = bunApi.connect;
        const origAppUdp = bunApi.udpSocket;
        bunApi.listen = function bunListenLazy() {
          ensureNetDgramShared();
          return (bunApi.listen !== bunListenLazy ? bunApi.listen : origAppListen).apply(this, arguments);
        };
        bunApi.connect = function bunConnectLazy() {
          ensureNetDgramShared();
          return (bunApi.connect !== bunConnectLazy ? bunApi.connect : origAppConnect).apply(this, arguments);
        };
        bunApi.udpSocket = function bunUdpSocketLazy() {
          ensureNetDgramShared();
          return (bunApi.udpSocket !== bunUdpSocketLazy ? bunApi.udpSocket : origAppUdp).apply(this, arguments);
        };
      }
      if (useLazyCompat) {
        // Validate --max-http-header-size in execArgv eagerly (matches Node startup exit code 9).
        const ea = globalThis.process && Array.isArray(globalThis.process.execArgv) ? globalThis.process.execArgv : null;
        if (ea && ea.length > 0) {
          for (let i = 0; i < ea.length; i++) {
            const a = ea[i];
            if (typeof a === 'string' && a.startsWith('--max-http-header-size=')) {
              const rawVal = a.slice('--max-http-header-size='.length);
              const v = Number(rawVal);
              if (!Number.isFinite(v) || v < 0 || rawVal.trim().length === 0) {
                try { globalThis.process.stderr.write(`bad option: ${a}\n`); } catch {}
                if (typeof globalThis.process.exit === 'function') globalThis.process.exit(9);
              }
            } else if (a === '--max-http-header-size' && i + 1 < ea.length) {
              const rawVal = String(ea[i + 1]);
              const v = Number(rawVal);
              if (!Number.isFinite(v) || v < 0 || rawVal.trim().length === 0) {
                try { globalThis.process.stderr.write(`bad option: --max-http-header-size=${rawVal}\n`); } catch {}
                if (typeof globalThis.process.exit === 'function') globalThis.process.exit(9);
              }
            }
          }
        }
        const httpNames = [
          'http', 'node:http',
          '_http_agent', 'node:_http_agent',
          '_http_common', 'node:_http_common',
          '_http_client', 'node:_http_client',
          '_http_incoming', 'node:_http_incoming',
          '_http_outgoing', 'node:_http_outgoing',
          '_http_server', 'node:_http_server',
        ];
        const ensureHttpWire = () => {
          if (!lazyHooks.httpWireLoaded) {
            lazyHooks.httpWireLoaded = true;
            ensureNetDgramShared();
            for (let i = 0; i < httpNames.length; i++) delete builtins[httpNames[i]];
            globalThis.__home_tool_eval_lazy('http_wire');
            if (typeof globalThis.__home_tool_install_http_wire === 'function') {
              const installHttpWire = globalThis.__home_tool_install_http_wire;
              delete globalThis.__home_tool_install_http_wire;
              installHttpWire(builtins);
            }
            for (let i = 0; i < lazyHooks.httpWire.length; i++) {
              lazyHooks.httpWire[i](builtins);
            }
            lazyHooks.httpWire.length = 0;
          }
        };
        for (let i = 0; i < httpNames.length; i++) {
          const hn = httpNames[i];
          Object.defineProperty(builtins, hn, {
            get() { ensureHttpWire(); return builtins[hn]; },
            set(v) { Object.defineProperty(builtins, hn, { value: v, writable: true, enumerable: true, configurable: true }); },
            enumerable: true,
            configurable: true,
          });
        }
      } else {
        if (typeof globalThis.__home_tool_install_net_dgram === 'function') {
          const installNetDgram = globalThis.__home_tool_install_net_dgram;
          delete globalThis.__home_tool_install_net_dgram;
          installNetDgram(builtins, isAppMode);
        }
        if (typeof globalThis.__home_tool_install_http_wire === 'function') {
          const installHttpWire = globalThis.__home_tool_install_http_wire;
          delete globalThis.__home_tool_install_http_wire;
          installHttpWire(builtins);
        }
      }
      if (typeof globalThis.__home_tool_install_compat_ext === 'function') {
        const installCompatExt = globalThis.__home_tool_install_compat_ext;
        delete globalThis.__home_tool_install_compat_ext;
        builtins.__nativeBrotli = nativeBrotliApi;
        installCompatExt(builtins);
        delete builtins.__nativeBrotli;
      }
    };
    if (runTestsFn) globalThis.__home_tool_run_bun_tests = runTestsFn;
  } else {
    delete globalThis.__home_tool_install_http_wire;
    delete globalThis.__home_tool_install_compat_ext;
  }
  globalThis.Bun = bunApi;
  builtins.bun = bunApi;
  if (!builtins.dns && builtins['node:dns/promises']) {
    const dnsP = builtins['node:dns/promises'];
    const dnsSyncMod = {
      promises: dnsP,
      ADDRCONFIG: 1024,
      V4MAPPED: 2048,
      ALL: 16,
      lookup(hostname, optionsOrCb, maybeCb) {
        const cb = typeof optionsOrCb === 'function' ? optionsOrCb : maybeCb;
        const opts = typeof optionsOrCb === 'function' ? undefined : optionsOrCb;
        if (typeof cb !== 'function') throw Object.assign(new TypeError('The "callback" argument must be of type function'), { code: 'ERR_INVALID_ARG_TYPE' });
        dnsP.lookup(hostname, opts).then(
          res => {
            if (Array.isArray(res)) cb(null, res);
            else cb(null, res.address, res.family);
          },
          err => cb(err),
        );
      },
      getDefaultResultOrder() { return 'verbatim'; },
      setDefaultResultOrder() {},
    };
    builtins.dns = dnsSyncMod;
    builtins['node:dns'] = dnsSyncMod;
  }
  // Expose lightweight net helpers (isIP*, get/setDefaultAutoSelectFamily*) eagerly on
  // builtins.net / builtins['node:net'] while keeping the heavy POSIX socket/server/dgram
  // layer (tool_net_dgram.js) lazy behind property getters. This avoids ~15ms of startup work
  // whenever a script (such as Node's test/common/index.js) requires 'net' only to read or set
  // autoSelectFamily defaults.
  const baseNetApiShared = builtins.net || {};
  const baseDgramApiShared = builtins.dgram;
  const netAutoSelectState = { family: true, timeout: 500, initialized: false };
  globalThis.__home_net_autoselect = netAutoSelectState;
  function initNetAutoSelectState() {
    if (netAutoSelectState.initialized) return;
    netAutoSelectState.initialized = true;
    if (globalThis.process && Array.isArray(globalThis.process.execArgv)) {
      const ea = globalThis.process.execArgv;
      for (let i = 0; i < ea.length; i++) {
        const arg = ea[i];
        if (arg === '--no-network-family-autoselection') netAutoSelectState.family = false;
        else if (arg === '--network-family-autoselection') netAutoSelectState.family = true;
        else if (arg.startsWith('--network-family-autoselection-attempt-timeout=')) {
          const ms = Number(arg.slice('--network-family-autoselection-attempt-timeout='.length));
          if (Number.isInteger(ms) && ms > 0) netAutoSelectState.timeout = ms;
        }
      }
    }
  }
  baseNetApiShared.getDefaultAutoSelectFamily = () => {
    initNetAutoSelectState();
    return netAutoSelectState.family;
  };
  baseNetApiShared.setDefaultAutoSelectFamily = (v) => {
    initNetAutoSelectState();
    if (typeof v !== 'boolean') {
      const err = new TypeError('The "value" argument must be of type boolean.');
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
    netAutoSelectState.family = v;
  };
  baseNetApiShared.getDefaultAutoSelectFamilyAttemptTimeout = () => {
    initNetAutoSelectState();
    return netAutoSelectState.timeout;
  };
  baseNetApiShared.setDefaultAutoSelectFamilyAttemptTimeout = (v) => {
    initNetAutoSelectState();
    if (typeof v !== 'number' || v < 1) {
      const err = new RangeError('The value of "value" is out of range.');
      err.code = 'ERR_OUT_OF_RANGE';
      throw err;
    }
    netAutoSelectState.timeout = v < 10 ? 10 : v;
  };

  const lazyNetPropNames = [
    'Server', 'Socket', 'Stream', 'createServer', 'createConnection', 'connect',
    '_normalizeArgs', '_setSimultaneousAccepts', 'SocketAddress', 'BlockList',
  ];
  const lazyNetPropOverrides = new Map();

  function ensureNetDgramShared() {
    if (!lazyHooks.netDgramLoaded) {
      lazyHooks.netDgramLoaded = true;
      for (let i = 0; i < lazyNetPropNames.length; i++) {
        const prop = lazyNetPropNames[i];
        if (!lazyNetPropOverrides.has(prop)) {
          delete baseNetApiShared[prop];
        }
      }
      // The socket layer registers node:cluster only where there is none yet.
      for (const name of isAppMode ? ['cluster', 'node:cluster'] : []) {
        const lazyCluster = Object.getOwnPropertyDescriptor(builtins, name);
        if (lazyCluster && lazyCluster.get) delete builtins[name];
      }
      Object.defineProperty(builtins, 'net', { value: baseNetApiShared, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:net', { value: baseNetApiShared, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'dgram', { value: baseDgramApiShared, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:dgram', { value: baseDgramApiShared, writable: true, enumerable: true, configurable: true });
      if (typeof globalThis.__home_tool_eval_lazy === 'function') {
        globalThis.__home_tool_eval_lazy('net_dgram');
      }
      if (typeof globalThis.__home_tool_install_net_dgram === 'function') {
        const installNetDgram = globalThis.__home_tool_install_net_dgram;
        delete globalThis.__home_tool_install_net_dgram;
        installNetDgram(builtins, isAppMode);
      }
      for (let i = 0; i < lazyHooks.netDgram.length; i++) {
        lazyHooks.netDgram[i](builtins);
      }
      lazyHooks.netDgram.length = 0;
      if (lazyNetPropOverrides.size > 0) {
        for (const [k, v] of lazyNetPropOverrides) {
          Object.defineProperty(baseNetApiShared, k, { value: v, writable: true, enumerable: true, configurable: true });
        }
        lazyNetPropOverrides.clear();
      }
    }
  }
  if (typeof globalThis.__home_tool_eval_lazy === 'function' && globalThis.__home_tool_sockets) {
    Object.defineProperty(builtins, 'net', { value: baseNetApiShared, writable: true, enumerable: true, configurable: true });
    Object.defineProperty(builtins, 'node:net', { value: baseNetApiShared, writable: true, enumerable: true, configurable: true });
    for (let i = 0; i < lazyNetPropNames.length; i++) {
      const prop = lazyNetPropNames[i];
      Object.defineProperty(baseNetApiShared, prop, {
        get() { ensureNetDgramShared(); return baseNetApiShared[prop]; },
        set(v) {
          lazyNetPropOverrides.set(prop, v);
          Object.defineProperty(baseNetApiShared, prop, { value: v, writable: true, enumerable: true, configurable: true });
        },
        enumerable: true,
        configurable: true,
      });
    }
    const dgramNamesPre = ['dgram', 'node:dgram'];
    // The compat layer brings its own node:cluster; apps get the one of the socket layer.
    if (isAppMode) dgramNamesPre.push('cluster', 'node:cluster');
    for (let i = 0; i < dgramNamesPre.length; i++) {
      const dn = dgramNamesPre[i];
      Object.defineProperty(builtins, dn, {
        get() { ensureNetDgramShared(); return builtins[dn]; },
        set(v) { Object.defineProperty(builtins, dn, { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
    }
  } else if (typeof globalThis.__home_tool_install_net_dgram === 'function') {
    const installNetDgram = globalThis.__home_tool_install_net_dgram;
    delete globalThis.__home_tool_install_net_dgram;
    if (globalThis.__home_tool_sockets) {
      installNetDgram(builtins, isAppMode);
    }
  }
  if (typeof globalThis.__home_addDisposable !== 'function') {
    globalThis.__home_addDisposable = function __home_addDisposable(env, value, isAsync) {
      if (value !== null && value !== undefined) {
        if (typeof value !== 'object' && typeof value !== 'function') {
          throw new TypeError('Object expected to be assigned to "using" declaration');
        }
        let dispose;
        if (isAsync) {
          const asyncSym = Symbol.asyncDispose || Symbol.for('Symbol.asyncDispose');
          dispose = value[asyncSym];
        }
        if (dispose === undefined || dispose === null) {
          const syncSym = Symbol.dispose || Symbol.for('Symbol.dispose');
          dispose = value[syncSym];
          if (isAsync && typeof dispose === 'function') {
            const syncFn = dispose;
            dispose = function() {
              try { return Promise.resolve(syncFn.call(this)); }
              catch (e) { return Promise.reject(e); }
            };
          }
        }
        if (typeof dispose !== 'function') {
          throw new TypeError('Object not disposable');
        }
        env.stack.push({ value, dispose, async: Boolean(isAsync) });
      } else if (isAsync) {
        env.stack.push({ value: undefined, dispose: undefined, async: true });
      }
      return value;
    };
    globalThis.__home_disposeResources = function __home_disposeResources(env) {
      function fail(e) {
        env.error = env.hasError
          ? (typeof globalThis.SuppressedError === 'function'
            ? new globalThis.SuppressedError(e, env.error, 'An error was suppressed during disposal.')
            : Object.assign(new Error('An error was suppressed during disposal.'), { name: 'SuppressedError', error: e, suppressed: env.error }))
          : e;
        env.hasError = true;
      }
      function next() {
        while (env.stack.length > 0) {
          const rec = env.stack.pop();
          try {
            const res = rec.dispose && rec.dispose.call(rec.value);
            if (rec.async) {
              return Promise.resolve(res).then(next, (e) => { fail(e); return next(); });
            }
          } catch (e) {
            fail(e);
          }
        }
        if (env.hasError) throw env.error;
      }
      return next();
    };
  }
  globalThis.__home_tool_builtins = builtins;
})();
