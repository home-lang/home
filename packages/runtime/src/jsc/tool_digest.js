// Digests over the native state in tool_digest.zig and tool_hash.zig:
// node:crypto's Hash, Hmac, PBKDF2 and HKDF (after Bun's src/js/node/crypto.ts),
// Bun.CryptoHasher and its fixed-algorithm classes, Bun.hash and Bun.CSRF.
globalThis.__home_tool_digest_factory = function(host) {
  'use strict';
  const { Buffer, Transform, inspect, types, randomBytes, timingSafeEqual, blobBytes } = host;
  const { isAnyArrayBuffer } = types;
  const isView = ArrayBuffer.isView;
  const native = {};
  for (const name of ['create', 'update', 'final', 'copy', 'pbkdf2', 'hkdf']) {
    native[name] = globalThis[`__home_tool_digest_${name}`];
    delete globalThis[`__home_tool_digest_${name}`];
  }
  const nativeHash = globalThis.__home_tool_hash;
  delete globalThis.__home_tool_hash;

  // ---- Algorithms, in the order of `Algorithm` in tool_digest.zig ----
  const ALGORITHMS = [
    ['md4', 16], ['md5', 16], ['ripemd160', 20], ['sha1', 20], ['sha224', 28], ['sha256', 32], ['sha384', 48],
    ['sha512', 64], ['sha512-224', 28], ['sha512-256', 32], ['sha3-224', 28], ['sha3-256', 32], ['sha3-384', 48],
    ['sha3-512', 64], ['blake2b256', 32], ['blake2b512', 64], ['blake2s256', 32], ['shake128', 16], ['shake256', 32],
    ['md5-sha1', 36],
  ].map(([name, size], id) => ({ id, name, size, extendable: name.startsWith('shake') }));
  const byName = Object.create(null);
  for (const algorithm of ALGORITHMS) byName[algorithm.name] = algorithm;
  const NODE_HASHES = [
    'md4', 'md5', 'ripemd160', 'sha1', 'sha224', 'sha256', 'sha384', 'sha512', 'sha512-224', 'sha512-256', 'sha3-224',
    'sha3-256', 'sha3-384', 'sha3-512',
  ];
  const HASHER_ALGORITHMS = [
    'blake2b256', 'blake2b512', 'blake2s256', 'md4', 'md5', 'ripemd160', 'sha1', 'sha224', 'sha256', 'sha384', 'sha512',
    'sha512-224', 'sha512-256', 'sha3-224', 'sha3-256', 'sha3-384', 'sha3-512', 'shake128', 'shake256',
  ];

  // Names Bun.CryptoHasher and PBKDF2 know, whatever their case.
  const HASHER_NAMES = Object.assign(Object.create(null), {
    'rmd160': 'ripemd160', 'sha-1': 'sha1', 'sha128': 'sha1', 'sha-224': 'sha224', 'sha-256': 'sha256',
    'sha-384': 'sha384', 'sha-512': 'sha512', 'sha-512/224': 'sha512-224', 'sha-512_224': 'sha512-224',
    'sha-512224': 'sha512-224', 'sha-512/256': 'sha512-256', 'sha-512_256': 'sha512-256', 'sha-512256': 'sha512-256',
    'shake-128': 'shake128', 'shake-256': 'shake256',
  });
  for (const name of HASHER_ALGORITHMS) HASHER_NAMES[name] = name;
  // Names OpenSSL's digest lookup knows. The signature aliases keep their case.
  const DIGEST_NAMES = Object.assign(Object.create(null), {
    'md5-sha1': 'md5-sha1', 'sha-1': 'sha1', 'sha128': 'sha1', 'sha-224': 'sha224', 'sha-256': 'sha256',
    'sha-384': 'sha384', 'sha-512': 'sha512', 'sha-512/224': 'sha512-224', 'sha-512/256': 'sha512-256',
    'sha-512_256': 'sha512-256', 'sha-512256': 'sha512-256', 'rsa-sha1': 'sha1', 'rsa-sha224': 'sha224',
    'rsa-sha256': 'sha256', 'rsa-sha384': 'sha384', 'rsa-sha512': 'sha512',
  });
  for (const name of NODE_HASHES) DIGEST_NAMES[name] = name;
  const SIGNATURE_NAMES = Object.assign(Object.create(null), {
    'RSA-MD5': 'md5', 'md5WithRSAEncryption': 'md5', 'DSA-SHA': 'sha1', 'dsaWithSHA': 'sha1', 'DSA-SHA1': 'sha1',
    'dsaWithSHA1': 'sha1', 'ecdsa-with-SHA1': 'sha1', 'sha1WithRSAEncryption': 'sha1',
    'sha224WithRSAEncryption': 'sha224', 'sha256WithRSAEncryption': 'sha256', 'sha384WithRSAEncryption': 'sha384',
    'sha512WithRSAEncryption': 'sha512',
  });
  const findHasher = name => byName[HASHER_NAMES[name.toLowerCase()]];
  const findDigest = name => byName[SIGNATURE_NAMES[name] || DIGEST_NAMES[name.toLowerCase()]];

  // ---- Errors ----
  function fail(ErrorType, code, message) {
    const error = new ErrorType(message);
    if (code !== undefined) error.code = code;
    throw error;
  }
  function received(value) {
    if (value === undefined || value === null) return `Received ${value}`;
    if (typeof value === 'function') return `Received function ${value.name}`;
    if (typeof value === 'object') {
      const name = value.constructor && value.constructor.name;
      return name ? `Received an instance of ${name}` : `Received ${inspect(value, { depth: -1 })}`;
    }
    let text = inspect(value, { colors: false });
    if (text.length > 28) text = `${text.slice(0, 25)}...`;
    return `Received type ${typeof value} (${text})`;
  }
  const wrongType = (kind, name, expected, value) =>
    fail(TypeError, 'ERR_INVALID_ARG_TYPE', `The "${name}" ${kind} must be ${expected}. ${received(value)}`);
  const invalidDigest = name => fail(TypeError, 'ERR_CRYPTO_INVALID_DIGEST', `Invalid digest: ${name}`);
  const outOfRange = (name, range, value) =>
    fail(RangeError, 'ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be ${range}. Received ${value}`);
  function integer(value, name, min, max, kind = 'argument') {
    if (typeof value !== 'number') wrongType(kind, name, 'of type number', value);
    if (!Number.isInteger(value)) outOfRange(name, 'an integer', value);
    if (value < min || value > max) outOfRange(name, `>= ${min} and <= ${max}`, value);
    return value;
  }

  // ---- Bytes ----
  const viewBytes = view => new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
  function stringBytes(text, encoding) {
    const known = typeof encoding === 'string' && encoding !== 'buffer' && Buffer.isEncoding(encoding);
    return Buffer.from(text, known ? encoding : 'utf8');
  }
  // Data as Node's Hash and Hmac take it.
  function updateBytes(data, encoding) {
    if (isView(data)) return viewBytes(data);
    if (typeof data !== 'string') wrongType('argument', 'data', 'of type string or an instance of Buffer, TypedArray, or DataView', data);
    if (data.length % 2 === 1 && typeof encoding === 'string' && encoding.toLowerCase() === 'hex')
      fail(TypeError, 'ERR_INVALID_ARG_VALUE', `The argument 'encoding' is invalid for data of length ${data.length}. Received '${encoding}'`);
    return stringBytes(data, encoding);
  }
  // Data as Bun's own hashers take it.
  function inputBytes(input, encoding) {
    if (typeof input === 'string') return stringBytes(input, encoding);
    if (isView(input)) return viewBytes(input);
    if (isAnyArrayBuffer(input)) return new Uint8Array(input);
    const bytes = input !== null && typeof input === 'object' ? blobBytes(input) : undefined;
    return bytes || fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'input must be a string, ArrayBuffer, ArrayBufferView or Blob');
  }
  let secretBytes = () => undefined;
  function keyBytes(key, encoding) {
    if (typeof key === 'string') return stringBytes(key, encoding);
    if (isView(key)) return viewBytes(key);
    if (isAnyArrayBuffer(key)) return new Uint8Array(key);
    return secretBytes(key) ||
      wrongType('argument', 'key', 'of type string or an instance of ArrayBuffer, Buffer, TypedArray, DataView, KeyObject, or CryptoKey', key);
  }
  function encoded(bytes, encoding) {
    const result = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    return typeof encoding === 'string' && encoding !== 'buffer' && Buffer.isEncoding(encoding) ? result.toString(encoding) : result;
  }

  // ---- One running digest ----
  class Running {
    constructor(algorithm, state) {
      this.algorithm = algorithm;
      this.state = state;
    }
    static start(algorithm, key) {
      return new Running(algorithm, key === undefined ? native.create(algorithm.id) : native.create(algorithm.id, key));
    }
    update(bytes) { native.update(this.state, bytes); }
    copy() { return new Running(this.algorithm, native.copy(this.state)); }
    final(size = this.algorithm.size) {
      const out = new Uint8Array(size);
      if (size > 0) native.final(this.state, out);
      this.state = null;
      return out;
    }
  }
  function digestOf(algorithm, bytes) {
    const running = Running.start(algorithm);
    running.update(bytes);
    return running.final();
  }

  // ---- node:crypto Hash and Hmac ----
  const kHandle = Symbol('kHandle');
  const alreadyDigested = () => fail(Error, 'ERR_CRYPTO_HASH_FINALIZED', 'Digest already called');
  const streamOptions = options =>
    ({ ...(options !== null && typeof options === 'object' ? options : undefined), decodeStrings: false });

  class HashHandle {
    constructor(source, options) {
      const copied = source instanceof HashHandle;
      if (copied && source.finalized) alreadyDigested();
      if (!copied && typeof source !== 'string') wrongType('argument', 'algorithm', 'of type string', source);
      const algorithm = copied ? source.running.algorithm : findDigest(source) || findHasher(source);
      if (!algorithm) fail(Error, undefined, 'Digest method not supported');
      const length = options !== null && typeof options === 'object' ? options.outputLength : undefined;
      this.size = copied ? source.size : algorithm.size;
      if (length !== undefined) {
        integer(length, 'options.outputLength', 0, 4294967295, 'property');
        if (length !== algorithm.size && !algorithm.extendable)
          fail(Error, 'ERR_OSSL_EVP_NOT_XOF_OR_INVALID_LENGTH', 'error:06000087:public key routines:OPENSSL_internal:NOT_XOF_OR_INVALID_LENGTH');
        this.size = length;
      }
      this.running = copied ? source.running.copy() : Running.start(algorithm);
      this.finalized = false;
      this.result = undefined;
    }
    update(owner, data, encoding) {
      if (this.finalized || this.result) alreadyDigested();
      this.running.update(updateBytes(data, encoding));
      return owner;
    }
    // A stream's flush reads the digest without using up the public call.
    digest(encoding, finalize = true) {
      if (this.finalized) alreadyDigested();
      this.result ??= this.running.final(this.size);
      if (finalize) this.finalized = true;
      return encoded(this.result.slice(), encoding);
    }
  }

  class HmacHandle {
    constructor(hmac, key, options) {
      if (typeof hmac !== 'string') wrongType('argument', 'hmac', 'of type string', hmac);
      const bytes = keyBytes(key, options !== null && typeof options === 'object' ? options.encoding : undefined);
      const algorithm = findDigest(hmac);
      if (!algorithm) invalidDigest(hmac);
      this.running = Running.start(algorithm, bytes);
      this.finalized = false;
    }
    update(owner, data, encoding) {
      if (this.finalized) alreadyDigested();
      this.running.update(updateBytes(data, encoding));
      return owner;
    }
    digest(encoding) {
      if (this.finalized) return encoded(new Uint8Array(0), encoding);
      this.finalized = true;
      return encoded(this.running.final(), encoding);
    }
  }

  function transformClass(constructor, methods) {
    Object.setPrototypeOf(constructor.prototype, Transform.prototype);
    Object.setPrototypeOf(constructor, Transform);
    Object.assign(constructor.prototype, methods);
  }
  function Hash(algorithm, options) {
    if (!new.target) return new Hash(algorithm, options);
    const handle = new HashHandle(algorithm, options);
    Transform.call(this, streamOptions(options));
    Object.defineProperty(this, kHandle, { value: handle });
  }
  transformClass(Hash, {
    copy(options) { return new Hash(this[kHandle], options); },
    _transform(chunk, encoding, callback) {
      this[kHandle].update(this, chunk, encoding);
      callback();
    },
    _flush(callback) {
      this.push(this[kHandle].digest(null, false));
      callback();
    },
    update(data, encoding) { return this[kHandle].update(this, data, encoding); },
    digest(outputEncoding) { return this[kHandle].digest(outputEncoding); },
  });
  function Hmac(hmac, key, options) {
    if (!new.target) return new Hmac(hmac, key, options);
    const handle = new HmacHandle(hmac, key, options);
    Transform.call(this, streamOptions(options));
    Object.defineProperty(this, kHandle, { value: handle });
  }
  transformClass(Hmac, {
    update(data, encoding) { return this[kHandle].update(this, data, encoding); },
    digest(outputEncoding) { return this[kHandle].digest(outputEncoding); },
    _transform(chunk, encoding, callback) {
      this[kHandle].update(this, chunk, encoding);
      callback();
    },
    _flush(callback) {
      this.push(this[kHandle].digest());
      callback();
    },
  });

  // ---- Key derivation ----
  function passwordBytes(value, name) {
    if (typeof value === 'string') return stringBytes(value);
    if (isView(value)) return viewBytes(value);
    if (isAnyArrayBuffer(value)) return new Uint8Array(value);
    return wrongType('argument', name, 'of type string or buffer', value);
  }
  function pbkdf2Job(password, salt, iterations, keylen, digest) {
    if (typeof digest !== 'string') wrongType('argument', 'digest', 'of type string', digest);
    const passwordData = passwordBytes(password, 'password');
    const saltData = passwordBytes(salt, 'salt');
    integer(iterations, 'iterations', 1, 2147483647);
    integer(keylen, 'keylen', 0, 2147483647);
    const algorithm = findHasher(digest);
    if (!algorithm || algorithm.extendable || algorithm.name === 'blake2s256') invalidDigest(digest);
    return () => {
      if (keylen === 0) fail(Error, undefined, 'PBKDF2 derivation failed');
      const out = Buffer.alloc(keylen);
      native.pbkdf2(algorithm.id, passwordData, saltData, iterations, viewBytes(out));
      return out;
    };
  }
  const HKDF_TYPES = 'of type string or an instance of ArrayBuffer, TypedArray, DataView, or Buffer';
  function hkdfBytes(value, name, expected = HKDF_TYPES) {
    if (typeof value === 'string') return stringBytes(value);
    if (isView(value)) return viewBytes(value);
    if (isAnyArrayBuffer(value)) return new Uint8Array(value);
    return wrongType('argument', name, expected, value);
  }
  function hkdfJob(digest, key, salt, info, length) {
    if (typeof digest !== 'string') wrongType('argument', 'digest', 'of type string', digest);
    const ikm = secretBytes(key) ||
      hkdfBytes(key, 'ikm', 'of type string or an instance of SecretKeyObject, ArrayBuffer, TypedArray, DataView, or Buffer');
    const saltData = hkdfBytes(salt, 'salt');
    const infoData = hkdfBytes(info, 'info');
    integer(length, 'length', 0, 2147483647);
    if (infoData.byteLength > 1024) outOfRange('info', 'must not contain more than 1024 bytes', infoData.byteLength);
    const algorithm = findDigest(digest);
    if (!algorithm) invalidDigest(digest);
    if (length > algorithm.size * 255) fail(RangeError, 'ERR_CRYPTO_INVALID_KEYLEN', 'Invalid key length');
    return () => {
      if (length === 0) fail(Error, undefined, 'HKDF derivation failed');
      const out = new Uint8Array(length);
      native.hkdf(algorithm.id, ikm, saltData, infoData, out);
      return out.buffer;
    };
  }
  function later(job, callback) {
    host.setImmediate(() => {
      let result;
      try { result = job(); }
      catch (error) { callback(error); return; }
      callback(null, result);
    });
  }
  const requireCallback = callback => {
    if (typeof callback !== 'function') wrongType('argument', 'callback', 'of type function', callback);
  };

  const crypto = {
    Hash,
    Hmac,
    createHash: function createHash(algorithm, options) { return new Hash(algorithm, options); },
    createHmac: function createHmac(hmac, key, options) { return new Hmac(hmac, key, options); },
    getHashes: function getHashes() { return NODE_HASHES.slice(); },
    hash: function hash(algorithm, input, outputEncoding = 'hex') { return CryptoHasher.hash(algorithm, input, outputEncoding); },
    pbkdf2: function pbkdf2(password, salt, iterations, keylen, digest, callback) {
      if (typeof digest === 'function') { callback = digest; digest = undefined; }
      const job = pbkdf2Job(password, salt, iterations, keylen, digest);
      requireCallback(callback);
      later(job, callback);
    },
    pbkdf2Sync: function pbkdf2Sync(password, salt, iterations, keylen, digest) {
      return pbkdf2Job(password, salt, iterations, keylen, digest)();
    },
    hkdf: function hkdf(digest, key, salt, info, length, callback) {
      const job = hkdfJob(digest, key, salt, info, length);
      requireCallback(callback);
      later(job, callback);
    },
    hkdfSync: function hkdfSync(digest, key, salt, info, length) { return hkdfJob(digest, key, salt, info, length)(); },
  };

  // ---- Bun.CryptoHasher ----
  const illegalCall = name => fail(TypeError, 'ERR_ILLEGAL_CONSTRUCTOR', `${name} constructor cannot be invoked without 'new'`);
  // `target` is where a digest goes: nowhere (a new value), an encoding or a view.
  // It is read before hashing, so a bad one leaves the hasher usable.
  function outputFor(target, size, wrap) {
    if (target === undefined || target === null) return wrap;
    if (typeof target === 'string') {
      if (target !== 'buffer' && !Buffer.isEncoding(target)) fail(TypeError, 'ERR_INVALID_ARG_VALUE', `Unknown encoding: ${target}`);
      return bytes => encoded(bytes, target);
    }
    if (!isView(target) && !isAnyArrayBuffer(target)) fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'output must be of type string or ArrayBuffer or ArrayBufferView');
    if (target.byteLength < size) fail(TypeError, 'ERR_INVALID_ARG_TYPE', `TypedArray must be at least ${size} bytes`);
    return bytes => {
      (isView(target) ? viewBytes(target) : new Uint8Array(target)).set(bytes);
      return target;
    };
  }
  const asBuffer = bytes => Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const LARGEST_DIGEST = 64;
  const hashers = new WeakMap();
  function hasherState(hasher) {
    const state = hashers.get(hasher) || fail(TypeError, 'ERR_INVALID_THIS', 'Expected this to be instanceof CryptoHasher');
    if (!state.running) fail(Error, undefined, 'HMAC has been consumed and is no longer usable');
    return state;
  }
  function CryptoHasher(algorithm, hmacKey) {
    if (!new.target) illegalCall('CryptoHasher');
    if (algorithm instanceof Running) {
      hashers.set(this, { running: algorithm, keyed: hmacKey });
      return;
    }
    if (typeof algorithm !== 'string') fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'algorithm must be a string');
    const found = findHasher(algorithm);
    if (!found) fail(TypeError, 'ERR_INVALID_ARG_TYPE', `Unsupported algorithm ${algorithm}`);
    const keyed = hmacKey !== undefined && hmacKey !== null;
    let key;
    if (keyed) {
      if (typeof hmacKey === 'string') key = stringBytes(hmacKey);
      else if (isView(hmacKey)) key = viewBytes(hmacKey);
      else if (isAnyArrayBuffer(hmacKey)) key = new Uint8Array(hmacKey);
      else fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'hmacKey must be a string, ArrayBuffer or ArrayBufferView');
      if (found.extendable || found.name === 'blake2s256') {
        const error = new Error('HMAC is not supported for this algorithm yet');
        error.name = 'TODOError';
        throw error;
      }
    }
    hashers.set(this, { running: Running.start(found, key), keyed });
  }
  function methods(prototype, members) {
    for (const name of Object.keys(members)) {
      const descriptor = Object.getOwnPropertyDescriptor(members, name);
      Object.defineProperty(prototype, name, descriptor);
    }
  }
  const tagged = (prototype, name) => Object.defineProperty(prototype, Symbol.toStringTag, { value: name, configurable: true });
  methods(CryptoHasher.prototype, {
    get algorithm() { return hasherState(this).running.algorithm.name; },
    get byteLength() { return hasherState(this).running.algorithm.size; },
    copy() {
      const { running, keyed } = hasherState(this);
      return new CryptoHasher(running.copy(), keyed);
    },
    digest(target) {
      const state = hasherState(this);
      const { algorithm } = state.running;
      const output = outputFor(target, LARGEST_DIGEST, asBuffer);
      const bytes = state.running.final();
      // A plain hasher starts over; a keyed one is used up.
      state.running = state.keyed ? null : Running.start(algorithm);
      return output(bytes);
    },
    update(input, encoding) {
      hasherState(this).running.update(inputBytes(input, encoding));
      return this;
    },
  });
  tagged(CryptoHasher.prototype, 'CryptoHasher');
  methods(CryptoHasher, {
    get algorithms() { return HASHER_ALGORITHMS.slice(); },
    hash(algorithm, input, target) {
      if (typeof algorithm !== 'string') fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'algorithm must be a string');
      const found = findHasher(algorithm);
      if (!found) fail(TypeError, 'ERR_INVALID_ARG_TYPE', `Unsupported algorithm "${algorithm}"`);
      const bytes = inputBytes(input);
      return outputFor(target, found.size, asBuffer)(digestOf(found, bytes));
    },
  });

  // ---- Bun.MD4 ... Bun.SHA512_256 ----
  const fixedStates = new WeakMap();
  const asBytes = bytes => bytes;
  function fixedClass(name, algorithm) {
    const state = hasher => fixedStates.get(hasher) || fail(TypeError, 'ERR_INVALID_THIS', `Expected this to be instanceof ${name}`);
    const digested = what => fail(Error, 'ERR_INVALID_STATE', `${name} hasher already digested, create a new instance to ${what}`);
    const Fixed = {
      [name]: function() {
        if (!new.target) illegalCall(name);
        fixedStates.set(this, { running: Running.start(algorithm) });
      },
    }[name];
    methods(Fixed.prototype, {
      get byteLength() { return algorithm.size; },
      digest(target) {
        const own = state(this);
        if (!own.running) digested('digest again');
        const output = outputFor(target, algorithm.size, asBytes);
        const bytes = own.running.final();
        own.running = null;
        return output(bytes);
      },
      update(input, encoding) {
        const own = state(this);
        if (!own.running) digested('update');
        own.running.update(inputBytes(input, encoding));
        return this;
      },
    });
    tagged(Fixed.prototype, name);
    methods(Fixed, {
      get byteLength() { return algorithm.size; },
      hash(input, target) {
        const bytes = inputBytes(input);
        return outputFor(target, algorithm.size, asBytes)(digestOf(algorithm, bytes));
      },
    });
    return Fixed;
  }
  const bun = { CryptoHasher };
  for (const [name, algorithm] of [
    ['MD4', 'md4'], ['MD5', 'md5'], ['SHA1', 'sha1'], ['SHA224', 'sha224'], ['SHA256', 'sha256'], ['SHA384', 'sha384'],
    ['SHA512', 'sha512'], ['SHA512_256', 'sha512-256'],
  ]) bun[name] = fixedClass(name, byName[algorithm]);
  bun.sha = function sha(input) { return bun.SHA512_256.hash(input, arguments[1]); };

  // ---- Bun.hash ----
  function hashInput(input) {
    if (typeof input === 'string') return stringBytes(input);
    if (isView(input)) return viewBytes(input);
    if (isAnyArrayBuffer(input)) return new Uint8Array(input);
    if (input === undefined) fail(TypeError, 'ERR_INVALID_ARG_TYPE', 'data must be a string, ArrayBuffer, ArrayBufferView or Blob');
    return (input !== null && typeof input === 'object' && blobBytes(input)) || stringBytes(String(input));
  }
  function seedWords(seed) {
    let value = 0n;
    if (typeof seed === 'bigint') value = BigInt.asUintN(64, seed);
    else if (typeof seed === 'number' && Number.isFinite(seed)) value = BigInt.asUintN(64, BigInt(Math.trunc(seed)));
    return [Number(value >> 32n), Number(value & 0xffffffffn)];
  }
  const hashFunctions = [
    ['wyhash', 64], ['adler32', 32], ['crc32', 32], ['cityHash32', 32], ['cityHash64', 64], ['xxHash32', 32],
    ['xxHash64', 64], ['xxHash3', 64], ['murmur32v2', 32], ['murmur32v3', 32], ['murmur64v2', 64], ['rapidhash', 64],
  ].map(([name, bits], id) => [name, {
    [name](input, seed) {
      const [high, low] = nativeHash(id, hashInput(input), ...seedWords(seed));
      return bits === 32 ? low : (BigInt(high) << 32n) | BigInt(low);
    },
  }[name]]);
  const wyhash = hashFunctions[0][1];
  bun.hash = function hash(input, seed) { return wyhash(input, seed); };
  for (const [name, compute] of hashFunctions) bun.hash[name] = compute;

  // ---- Bun.CSRF: timestamp | nonce | lifetime | HMAC(those, session) ----
  const CSRF_DAY = 24 * 60 * 60 * 1000;
  const CSRF_ALGORITHMS = ['blake2b256', 'blake2b512', 'sha256', 'sha384', 'sha512', 'sha512-256'];
  const badArgument = message => fail(TypeError, 'ERR_INVALID_ARG_TYPE', message);
  let defaultSecret;
  function csrfOptions(options, owner, age) {
    const given = options !== null && typeof options === 'object' ? options : {};
    const result = { age: CSRF_DAY, encoding: 'base64url', algorithm: byName.sha256, session: undefined };
    if (given[age] !== undefined && given[age] !== null) {
      const name = `${owner}.${age}`;
      const value = given[age];
      if (typeof value !== 'number') wrongType('property', name, 'of type number', value);
      if (!Number.isInteger(value)) outOfRange(name, 'an integer', value);
      if (value < 0 || value > Number.MAX_SAFE_INTEGER) outOfRange(name, `>= 0 && <= ${Number.MAX_SAFE_INTEGER}`, value);
      result.age = value;
    }
    if (given.encoding !== undefined && given.encoding !== null) {
      result.encoding = typeof given.encoding === 'string' ? given.encoding.toLowerCase() : '';
      if (!['base64', 'base64url', 'hex'].includes(result.encoding)) badArgument("Invalid format: must be 'base64', 'base64url', or 'hex'");
    }
    if (given.algorithm !== undefined && given.algorithm !== null) {
      if (typeof given.algorithm !== 'string') badArgument(`${owner}.algorithm must be a string`);
      result.algorithm = findHasher(given.algorithm);
      if (!result.algorithm || !CSRF_ALGORITHMS.includes(result.algorithm.name)) badArgument('Algorithm not supported');
    }
    if (given.sessionId !== undefined && given.sessionId !== null) {
      if (typeof given.sessionId !== 'string') badArgument(`${owner}.sessionId must be a string`);
      if (given.sessionId === '') badArgument('sessionId must be a non-empty string');
      result.session = given.sessionId;
    }
    return result;
  }
  function csrfSignature(secret, payload, { algorithm, session }) {
    const running = Running.start(algorithm, typeof secret === 'string' ? stringBytes(secret) : secret);
    running.update(payload);
    if (session !== undefined) running.update(stringBytes(session));
    return running.final();
  }
  function csrfSecret(secret, message) {
    if (secret === undefined) return defaultSecret ??= new Uint8Array(randomBytes(16));
    if (typeof secret !== 'string') badArgument(message);
    if (secret === '') badArgument('Secret must be a non-empty string');
    return secret;
  }
  bun.CSRF = {
    generate(...args) {
      const secret = csrfSecret(args[0], 'secret must be a string');
      const options = csrfOptions(args[1], 'CSRFGenerateOptions', 'expiresIn');
      const payload = Buffer.alloc(32);
      payload.writeBigUInt64BE(BigInt(Date.now()), 0);
      payload.set(randomBytes(16), 8);
      payload.writeBigUInt64BE(BigInt(options.age), 24);
      return Buffer.concat([payload, csrfSignature(secret, viewBytes(payload), options)]).toString(options.encoding);
    },
    verify(token) {
      if (typeof token !== 'string') badArgument('token must be a string');
      if (token === '') badArgument('Token must be a non-empty string');
      const given = arguments[1] !== null && typeof arguments[1] === 'object' ? arguments[1] : {};
      const secret = csrfSecret(given.secret === null ? undefined : given.secret, 'CSRFVerifyOptions.secret must be a string');
      const options = csrfOptions(given, 'CSRFVerifyOptions', 'maxAge');
      if (token.endsWith('\0')) token = token.slice(0, -1);
      if (options.encoding === 'hex' && !/^(?:[0-9a-f]{2})*$/i.test(token)) return false;
      const decoded = Buffer.from(token, options.encoding);
      if (decoded.length < 64) return false;
      const issued = decoded.readBigUInt64BE(0);
      const now = BigInt(Date.now());
      for (const age of [decoded.readBigUInt64BE(24), BigInt(options.age)]) {
        if (age === 0n) continue;
        if (0xffffffffffffffffn - issued < age || now > issued + age) return false;
      }
      const signature = decoded.subarray(32);
      const expected = csrfSignature(secret, viewBytes(decoded.subarray(0, 32)), options);
      return signature.length === expected.length && timingSafeEqual(signature, expected);
    },
  };

  return { crypto, bun, setSecretBytes(read) { secretBytes = read; } };
};
