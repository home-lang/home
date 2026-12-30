// Real RFC 1950/1951/1952 bytes over the owned native codecs and managed streams.
globalThis.__home_tool_zlib_factory = function(nativeGzip, Buffer, Transform, scheduleImmediate) {
  'use strict';
  const maxBytes = 64 * 1024 * 1024;
  function fail(code, message, Type) {
    const error = new (Type || Error)(message);
    error.code = code;
    throw error;
  }
  function optionsFor(options, stream) {
    if (options === undefined || options === null) return {};
    if (typeof options !== 'object')
      fail('ERR_INVALID_ARG_TYPE', 'Gzip options must be an object', TypeError);
    const prototype = Object.getPrototypeOf(options);
    if (prototype !== null && prototype !== Object.prototype)
      fail('ERR_HOME_UNSUPPORTED', 'Home gzip requires plain options');
    for (const key of Reflect.ownKeys(options)) {
      if (stream && key === 'highWaterMark') continue;
      fail('ERR_HOME_UNSUPPORTED', 'Home gzip supports default compression options and stream highWaterMark only');
    }
    const highWaterMark = stream ? options.highWaterMark : undefined;
    return highWaterMark !== undefined ? { highWaterMark } : {};
  }
  function bytes(input, label) {
    if (input instanceof ArrayBuffer) return Buffer.from(new Uint8Array(input));
    if (ArrayBuffer.isView(input)) return Buffer.from(new Uint8Array(input.buffer, input.byteOffset, input.byteLength));
    if (typeof input !== 'string')
      fail('ERR_INVALID_ARG_TYPE', `${label} input must be a string, Buffer or Uint8Array`, TypeError);
    return Buffer.from(input);
  }
  function operation(mode, input, options, outputLimit) {
    optionsFor(options, false);
    const limit = mode === 0 || mode === 3 || mode === 5 ? maxBytes : maxBytes + maxBytes / 8 + 1024;
    const inputLen = typeof input === 'string' ? input.length : (input instanceof ArrayBuffer || ArrayBuffer.isView(input) ? input.byteLength : 0);
    if (inputLen > limit)
      fail('ERR_BUFFER_TOO_LARGE', `Home ${mode === 2 || mode === 4 ? 'inflate' : mode === 3 || mode === 5 ? 'deflateRaw' : 'gzip'} input exceeds its bounded profile`, RangeError);
    const value = bytes(input, mode === 2 || mode === 4 ? 'Inflate' : 'Gzip');
    const result = mode === 2 || mode === 4 ? nativeGzip(mode, value, outputLimit) : nativeGzip(mode, value);
    if (typeof result === 'string')
      fail(result, `Home ${mode === 2 || mode === 4 ? 'inflate' : mode === 3 || mode === 5 ? 'deflateRaw' : 'gzip'} operation failed`, result === 'ERR_BUFFER_TOO_LARGE' ? RangeError : undefined);
    if (!(result instanceof Uint8Array))
      fail('ERR_HOME_COMPRESSION', `Native ${mode === 2 || mode === 4 ? 'inflate' : mode === 3 || mode === 5 ? 'deflateRaw' : 'gzip'} did not return bytes`);
    return Buffer.from(result);
  }
  function gzipSync(input, options) {
    return operation(0, input, options);
  }
  function gunzipSync(input, options) {
    return operation(1, input, options);
  }
  function inflateSync(input, options) {
    let outputLimit = maxBytes;
    if (options !== undefined && options !== null) {
      if (typeof options !== 'object') fail('ERR_INVALID_ARG_TYPE', 'Inflate options must be an object', TypeError);
      const prototype = Object.getPrototypeOf(options);
      if (prototype !== null && prototype !== Object.prototype)
        fail('ERR_HOME_UNSUPPORTED', 'Home inflate requires plain options');
      for (const key of Reflect.ownKeys(options)) {
        if (key !== 'maxOutputLength') fail('ERR_HOME_UNSUPPORTED', 'Home inflate supports maxOutputLength only');
      }
      const requested = options.maxOutputLength;
      if (requested !== undefined && !Number.isNaN(requested)) {
        if (typeof requested !== 'number') fail('ERR_INVALID_ARG_TYPE', 'Inflate maxOutputLength must be a number', TypeError);
        if (!Number.isFinite(requested) || requested < 1 || requested > Number.MAX_SAFE_INTEGER)
          fail('ERR_OUT_OF_RANGE', 'Inflate maxOutputLength is out of range', RangeError);
        // The requested bound narrows native decoding. A larger ceiling never
        // lifts the host's independent 2 MiB codec profile or allocates it.
        outputLimit = Math.min(maxBytes, Math.floor(requested));
      }
    }
    if (input instanceof ArrayBuffer) input = new Uint8Array(input);
    else if (ArrayBuffer.isView(input) && !(input instanceof Uint8Array))
      input = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    return operation(2, input, undefined, outputLimit);
  }
  function rawInput(input, options) {
    optionsFor(options, false);
    if (input instanceof ArrayBuffer) input = new Uint8Array(input);
    else if (ArrayBuffer.isView(input) && !(input instanceof Uint8Array))
      input = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    if ((typeof input === 'string' || input instanceof Uint8Array) && input.length > maxBytes)
      fail('ERR_BUFFER_TOO_LARGE', 'Home deflateRaw input exceeds 2 MiB', RangeError);
    return bytes(input, 'DeflateRaw');
  }
  function deflateRawSync(input, options) {
    return operation(3, rawInput(input, options));
  }
  function inflateRawSync(input, options) {
    if (input instanceof ArrayBuffer) input = new Uint8Array(input);
    else if (ArrayBuffer.isView(input) && !(input instanceof Uint8Array))
      input = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    return operation(4, input, options, maxBytes);
  }
  function deflateSync(input, options) {
    return operation(5, rawInput(input, options));
  }
  function deflateRaw(input, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function')
      fail('ERR_INVALID_ARG_TYPE', 'DeflateRaw callback must be a function', TypeError);
    const snapshot = rawInput(input, options);
    // A bounded native codec runs on the owner thread in a real immediate task.
    // Input is snapshotted now; no worker-pool or libuv completion-order claim.
    scheduleImmediate(() => {
      let output;
      try { output = operation(3, snapshot); }
      catch (error) { callback(error); return; }
      callback(null, output);
    });
  }
  function Gzip(options) {
    if (!this || !(this instanceof Gzip)) return new Gzip(options);
    const settings = optionsFor(options, true);
    let chunks = [];
    let length = 0;
    // This bounded transform accepts real input copies and compresses at final
    // acknowledgment. It promises no incremental output or flush boundary.
    // eslint-disable-next-line pickier/no-unused-vars
    settings.transform = function(chunk, encoding, callback) {
      if (length + chunk.length > maxBytes) {
        const error = new RangeError('Home gzip input exceeds 2 MiB');
        error.code = 'ERR_BUFFER_TOO_LARGE';
        callback(error);
        return;
      }
      chunks.push(Buffer.from(chunk));
      length += chunk.length;
      callback();
    };
    settings.flush = function(callback) {
      let output;
      try {
        const input = Buffer.concat(chunks, length);
        chunks = [];
        length = 0;
        output = gzipSync(input);
      }
      catch (error) {
        callback(error);
        return;
      }
      callback(null, output);
    };
    settings.destroy = function(error, callback) {
      chunks = [];
      length = 0;
      callback(error);
    };
    Transform.call(this, settings);
  }
  Object.setPrototypeOf(Gzip.prototype, Transform.prototype);
  Object.setPrototypeOf(Gzip, Transform);
  Gzip.prototype.flush = function() {
    fail('ERR_HOME_UNSUPPORTED', 'Home gzip emits compressed bytes on finalization; incremental flush is not implemented');
  };
  function createGzip(options) {
    return new Gzip(options);
  }
  function zstdCompressSync(input, options) {
    const value = bytes(input, 'ZstdCompress');
    let level = 3;
    if (options && typeof options === 'object') {
      if (typeof options.level === 'number' && Number.isFinite(options.level)) {
        level = Math.trunc(options.level);
      } else if (options.params && typeof options.params[100] === 'number' && Number.isFinite(options.params[100])) {
        level = Math.trunc(options.params[100]);
      } else if (options.params && typeof options.params[101] === 'number' && Number.isFinite(options.params[101])) {
        level = Math.trunc(options.params[101]);
      }
    }
    const result = nativeGzip(6, value, level);
    if (typeof result === 'string') fail(result, 'Zstd compression failed', result === 'ERR_BUFFER_TOO_LARGE' ? RangeError : undefined);
    if (!(result instanceof Uint8Array)) fail('ERR_HOME_COMPRESSION', 'Native zstd compression did not return bytes');
    return Buffer.from(result);
  }
  function zstdDecompressSync(input) {
    const value = bytes(input, 'ZstdDecompress');
    const result = nativeGzip(7, value);
    if (typeof result === 'string') {
      if (result === 'ZSTD_error_prefix_unknown') {
        const err = new Error('Unknown frame descriptor');
        err.code = 'ZSTD_error_prefix_unknown';
        err.errno = 10;
        throw err;
      }
      if (result === 'ZSTD_error_corruption_detected') {
        const err = new Error('Data corruption detected');
        err.code = 'ZSTD_error_corruption_detected';
        err.errno = 20;
        throw err;
      }
      fail(result, 'Zstd decompression failed', result === 'ERR_BUFFER_TOO_LARGE' ? RangeError : undefined);
    }
    if (!(result instanceof Uint8Array)) fail('ERR_HOME_COMPRESSION', 'Native zstd decompression did not return bytes');
    return Buffer.from(result);
  }
  function zstdCompress(input, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function') fail('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function', TypeError);
    scheduleImmediate(() => {
      try { callback(null, zstdCompressSync(input, options)); }
      catch (err) { callback(err); }
    });
  }
  function zstdDecompress(input, options, callback) {
    if (typeof options === 'function') { callback = options; options = undefined; }
    if (typeof callback !== 'function') fail('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function', TypeError);
    scheduleImmediate(() => {
      try { callback(null, zstdDecompressSync(input, options)); }
      catch (err) { callback(err); }
    });
  }
  const constants = Object.freeze({
    Z_NO_FLUSH: 0, Z_PARTIAL_FLUSH: 1, Z_SYNC_FLUSH: 2, Z_FULL_FLUSH: 3, Z_FINISH: 4, Z_BLOCK: 5,
    Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3, Z_MEM_ERROR: -4, Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6,
    Z_NO_COMPRESSION: 0, Z_BEST_SPEED: 1, Z_BEST_COMPRESSION: 9, Z_DEFAULT_COMPRESSION: -1,
    Z_FILTERED: 1, Z_HUFFMAN_ONLY: 2, Z_RLE: 3, Z_FIXED: 4, Z_DEFAULT_STRATEGY: 0,
    Z_MIN_WINDOWBITS: 8, Z_MAX_WINDOWBITS: 15, Z_DEFAULT_WINDOWBITS: 15,
    Z_MIN_CHUNK: 64, Z_MAX_CHUNK: Infinity, Z_DEFAULT_CHUNK: 16384,
    Z_MIN_MEMLEVEL: 1, Z_MAX_MEMLEVEL: 9, Z_DEFAULT_MEMLEVEL: 8,
    Z_MIN_LEVEL: -1, Z_MAX_LEVEL: 9, Z_DEFAULT_LEVEL: -1,
  });
  function wrapAsyncZlib(syncFn) {
    return function(buf, optsOrCb, maybeCb) {
      const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
      const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
      if (typeof cb !== 'function') fail('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function', TypeError);
      queueMicrotask(() => {
        try { cb(null, syncFn(buf, opts)); } catch (err) { cb(err); }
      });
    };
  }
  const mod = {
    gzipSync, gunzipSync, deflateSync, inflateSync, deflateRawSync, inflateRawSync, deflateRaw,
    gzip: wrapAsyncZlib(gzipSync),
    gunzip: wrapAsyncZlib(gunzipSync),
    deflate: wrapAsyncZlib(deflateSync),
    inflate: wrapAsyncZlib(inflateSync),
    inflateRaw: wrapAsyncZlib(inflateRawSync),
    zstdCompressSync, zstdDecompressSync, zstdCompress, zstdDecompress,
    Gzip, createGzip,
    constants,
    DEFLATE: 1, INFLATE: 2, GZIP: 3, GUNZIP: 4, DEFLATERAW: 5, INFLATERAW: 6, UNZIP: 7,
    ZLIB_VERNUM: 4880,
  };
  for (const k of Object.keys(constants)) {
    if (!(k in mod)) mod[k] = constants[k];
  }
  return mod;
};
