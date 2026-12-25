// node:zlib, node:zlib/iter, Bun's compression functions and the Compression
// Streams API, over the native handles in tool_compression.zig. The streams are
// a port of Bun's src/js/node/zlib.ts.
globalThis.__home_tool_zlib_factory = function(host) {
  'use strict';
  const { Buffer, kMaxLength, streams, setImmediate, nextTick, types } = host;
  const { Transform } = streams;
  const { isAnyArrayBuffer, isSharedArrayBuffer } = types;
  const isArrayBufferView = ArrayBuffer.isView;
  const native = {};
  for (const name of ['create', 'init_zlib', 'init_state', 'work', 'params', 'reset', 'pending', 'close', 'crc32', 'version']) {
    native[name] = globalThis[`__home_tool_compression_${name}`];
    delete globalThis[`__home_tool_compression_${name}`];
  }

  const ObjectKeys = Object.keys;
  const ArrayPrototypePush = Array.prototype.push;
  const ObjectDefineProperty = Object.defineProperty;
  const ObjectDefineProperties = Object.defineProperties;
  const ObjectFreeze = Object.freeze;
  const TypedArrayPrototypeFill = Uint8Array.prototype.fill;
  const Uint8ArraySlice = Uint8Array.prototype.slice;
  const ArrayPrototypeForEach = Array.prototype.forEach;
  const NumberIsNaN = Number.isNaN;
  const MathMax = Math.max;
  const process = { nextTick };

  const constants = {
    Z_NO_FLUSH: 0, Z_PARTIAL_FLUSH: 1, Z_SYNC_FLUSH: 2, Z_FULL_FLUSH: 3, Z_FINISH: 4, Z_BLOCK: 5, Z_OK: 0,
    Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3, Z_MEM_ERROR: -4,
    Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6, Z_NO_COMPRESSION: 0, Z_BEST_SPEED: 1, Z_BEST_COMPRESSION: 9,
    Z_DEFAULT_COMPRESSION: -1, Z_FILTERED: 1, Z_HUFFMAN_ONLY: 2, Z_RLE: 3, Z_FIXED: 4, Z_DEFAULT_STRATEGY: 0,
    DEFLATE: 1, INFLATE: 2, GZIP: 3, GUNZIP: 4, DEFLATERAW: 5, INFLATERAW: 6, UNZIP: 7, BROTLI_DECODE: 8,
    BROTLI_ENCODE: 9, ZSTD_COMPRESS: 10, ZSTD_DECOMPRESS: 11, Z_MIN_WINDOWBITS: 8, Z_MAX_WINDOWBITS: 15,
    Z_DEFAULT_WINDOWBITS: 15, Z_MIN_CHUNK: 64, Z_MAX_CHUNK: Infinity, Z_DEFAULT_CHUNK: 16384, Z_MIN_MEMLEVEL: 1,
    Z_MAX_MEMLEVEL: 9, Z_DEFAULT_MEMLEVEL: 8, Z_MIN_LEVEL: -1, Z_MAX_LEVEL: 9, Z_DEFAULT_LEVEL: -1,
    BROTLI_OPERATION_PROCESS: 0, BROTLI_OPERATION_FLUSH: 1, BROTLI_OPERATION_FINISH: 2,
    BROTLI_OPERATION_EMIT_METADATA: 3, BROTLI_PARAM_MODE: 0, BROTLI_MODE_GENERIC: 0, BROTLI_MODE_TEXT: 1,
    BROTLI_MODE_FONT: 2, BROTLI_DEFAULT_MODE: 0, BROTLI_PARAM_QUALITY: 1, BROTLI_MIN_QUALITY: 0,
    BROTLI_MAX_QUALITY: 11, BROTLI_DEFAULT_QUALITY: 11, BROTLI_PARAM_LGWIN: 2, BROTLI_MIN_WINDOW_BITS: 10,
    BROTLI_MAX_WINDOW_BITS: 24, BROTLI_LARGE_MAX_WINDOW_BITS: 30, BROTLI_DEFAULT_WINDOW: 22, BROTLI_PARAM_LGBLOCK: 3,
    BROTLI_MIN_INPUT_BLOCK_BITS: 16, BROTLI_MAX_INPUT_BLOCK_BITS: 24,
    BROTLI_PARAM_DISABLE_LITERAL_CONTEXT_MODELING: 4, BROTLI_PARAM_SIZE_HINT: 5, BROTLI_PARAM_LARGE_WINDOW: 6,
    BROTLI_PARAM_NPOSTFIX: 7, BROTLI_PARAM_NDIRECT: 8, BROTLI_DECODER_RESULT_ERROR: 0,
    BROTLI_DECODER_RESULT_SUCCESS: 1, BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT: 2,
    BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT: 3, BROTLI_DECODER_PARAM_DISABLE_RING_BUFFER_REALLOCATION: 0,
    BROTLI_DECODER_PARAM_LARGE_WINDOW: 1, BROTLI_DECODER_NO_ERROR: 0, BROTLI_DECODER_SUCCESS: 1,
    BROTLI_DECODER_NEEDS_MORE_INPUT: 2, BROTLI_DECODER_NEEDS_MORE_OUTPUT: 3,
    BROTLI_DECODER_ERROR_FORMAT_EXUBERANT_NIBBLE: -1, BROTLI_DECODER_ERROR_FORMAT_RESERVED: -2,
    BROTLI_DECODER_ERROR_FORMAT_EXUBERANT_META_NIBBLE: -3, BROTLI_DECODER_ERROR_FORMAT_SIMPLE_HUFFMAN_ALPHABET: -4,
    BROTLI_DECODER_ERROR_FORMAT_SIMPLE_HUFFMAN_SAME: -5, BROTLI_DECODER_ERROR_FORMAT_CL_SPACE: -6,
    BROTLI_DECODER_ERROR_FORMAT_HUFFMAN_SPACE: -7, BROTLI_DECODER_ERROR_FORMAT_CONTEXT_MAP_REPEAT: -8,
    BROTLI_DECODER_ERROR_FORMAT_BLOCK_LENGTH_1: -9, BROTLI_DECODER_ERROR_FORMAT_BLOCK_LENGTH_2: -10,
    BROTLI_DECODER_ERROR_FORMAT_TRANSFORM: -11, BROTLI_DECODER_ERROR_FORMAT_DICTIONARY: -12,
    BROTLI_DECODER_ERROR_FORMAT_WINDOW_BITS: -13, BROTLI_DECODER_ERROR_FORMAT_PADDING_1: -14,
    BROTLI_DECODER_ERROR_FORMAT_PADDING_2: -15, BROTLI_DECODER_ERROR_FORMAT_DISTANCE: -16,
    BROTLI_DECODER_ERROR_FORMAT_BLOCK_SWITCH: -17, BROTLI_DECODER_ERROR_DICTIONARY_NOT_SET: -19,
    BROTLI_DECODER_ERROR_INVALID_ARGUMENTS: -20, BROTLI_DECODER_ERROR_ALLOC_CONTEXT_MODES: -21,
    BROTLI_DECODER_ERROR_ALLOC_TREE_GROUPS: -22, BROTLI_DECODER_ERROR_ALLOC_CONTEXT_MAP: -25,
    BROTLI_DECODER_ERROR_ALLOC_RING_BUFFER_1: -26, BROTLI_DECODER_ERROR_ALLOC_RING_BUFFER_2: -27,
    BROTLI_DECODER_ERROR_ALLOC_BLOCK_TYPE_TREES: -30, BROTLI_DECODER_ERROR_UNREACHABLE: -31, ZSTD_e_continue: 0,
    ZSTD_e_flush: 1, ZSTD_e_end: 2, ZSTD_fast: 1, ZSTD_dfast: 2, ZSTD_greedy: 3, ZSTD_lazy: 4, ZSTD_lazy2: 5,
    ZSTD_btlazy2: 6, ZSTD_btopt: 7, ZSTD_btultra: 8, ZSTD_btultra2: 9, ZSTD_c_compressionLevel: 100,
    ZSTD_c_windowLog: 101, ZSTD_c_hashLog: 102, ZSTD_c_chainLog: 103, ZSTD_c_searchLog: 104, ZSTD_c_minMatch: 105,
    ZSTD_c_targetLength: 106, ZSTD_c_strategy: 107, ZSTD_c_enableLongDistanceMatching: 160, ZSTD_c_ldmHashLog: 161,
    ZSTD_c_ldmMinMatch: 162, ZSTD_c_ldmBucketSizeLog: 163, ZSTD_c_ldmHashRateLog: 164, ZSTD_c_contentSizeFlag: 200,
    ZSTD_c_checksumFlag: 201, ZSTD_c_dictIDFlag: 202, ZSTD_c_nbWorkers: 400, ZSTD_c_jobSize: 401,
    ZSTD_c_overlapLog: 402, ZSTD_d_windowLogMax: 100, ZSTD_CLEVEL_DEFAULT: 3, ZSTD_error_no_error: 0,
    ZSTD_error_GENERIC: 1, ZSTD_error_prefix_unknown: 10, ZSTD_error_version_unsupported: 12,
    ZSTD_error_frameParameter_unsupported: 14, ZSTD_error_frameParameter_windowTooLarge: 16,
    ZSTD_error_corruption_detected: 20, ZSTD_error_checksum_wrong: 22, ZSTD_error_literals_headerWrong: 24,
    ZSTD_error_dictionary_corrupted: 30, ZSTD_error_dictionary_wrong: 32, ZSTD_error_dictionaryCreation_failed: 34,
    ZSTD_error_parameter_unsupported: 40, ZSTD_error_parameter_combination_unsupported: 41,
    ZSTD_error_parameter_outOfBound: 42, ZSTD_error_tableLog_tooLarge: 44, ZSTD_error_maxSymbolValue_tooLarge: 46,
    ZSTD_error_maxSymbolValue_tooSmall: 48, ZSTD_error_stabilityCondition_notRespected: 50,
    ZSTD_error_stage_wrong: 60, ZSTD_error_init_missing: 62, ZSTD_error_memory_allocation: 64,
    ZSTD_error_workSpace_tooSmall: 66, ZSTD_error_dstSize_tooSmall: 70, ZSTD_error_srcSize_wrong: 72,
    ZSTD_error_dstBuffer_null: 74, ZSTD_error_noForwardProgress_destFull: 80,
    ZSTD_error_noForwardProgress_inputEmpty: 82,
  };
  // "1.3.1" is 0x1310.
  constants.ZLIB_VERNUM = Number.parseInt(`${native.version()}.0.0.0`.split('.').slice(0, 4)
    .map(part => (Number.parseInt(part, 10) || 0).toString(16)).join(''), 16);
  const LEGACY_CONSTANTS = [
    'Z_NO_FLUSH', 'Z_PARTIAL_FLUSH', 'Z_SYNC_FLUSH', 'Z_FULL_FLUSH', 'Z_FINISH', 'Z_BLOCK', 'Z_OK', 'Z_STREAM_END',
    'Z_NEED_DICT', 'Z_ERRNO', 'Z_STREAM_ERROR', 'Z_DATA_ERROR', 'Z_MEM_ERROR', 'Z_BUF_ERROR', 'Z_VERSION_ERROR',
    'Z_NO_COMPRESSION', 'Z_BEST_SPEED', 'Z_BEST_COMPRESSION', 'Z_DEFAULT_COMPRESSION', 'Z_FILTERED', 'Z_HUFFMAN_ONLY',
    'Z_RLE', 'Z_FIXED', 'Z_DEFAULT_STRATEGY', 'ZLIB_VERNUM', 'DEFLATE', 'INFLATE', 'GZIP', 'GUNZIP', 'DEFLATERAW',
    'INFLATERAW', 'UNZIP', 'Z_MIN_WINDOWBITS', 'Z_MAX_WINDOWBITS', 'Z_DEFAULT_WINDOWBITS', 'Z_MIN_CHUNK',
    'Z_MAX_CHUNK', 'Z_DEFAULT_CHUNK', 'Z_MIN_MEMLEVEL', 'Z_MAX_MEMLEVEL', 'Z_DEFAULT_MEMLEVEL', 'Z_MIN_LEVEL',
    'Z_MAX_LEVEL', 'Z_DEFAULT_LEVEL',
  ];
  const {
    Z_NO_FLUSH, Z_BLOCK, Z_PARTIAL_FLUSH, Z_SYNC_FLUSH, Z_FULL_FLUSH, Z_FINISH,
    Z_MIN_CHUNK, Z_MIN_WINDOWBITS, Z_MAX_WINDOWBITS, Z_MIN_LEVEL, Z_MAX_LEVEL, Z_MIN_MEMLEVEL, Z_MAX_MEMLEVEL,
    Z_DEFAULT_CHUNK, Z_DEFAULT_COMPRESSION, Z_DEFAULT_STRATEGY, Z_DEFAULT_WINDOWBITS, Z_DEFAULT_MEMLEVEL, Z_FIXED,
    DEFLATE, DEFLATERAW, INFLATE, INFLATERAW, GZIP, GUNZIP, UNZIP, BROTLI_DECODE, BROTLI_ENCODE, ZSTD_COMPRESS, ZSTD_DECOMPRESS,
    BROTLI_OPERATION_PROCESS, BROTLI_OPERATION_FLUSH, BROTLI_OPERATION_FINISH, BROTLI_OPERATION_EMIT_METADATA,
    ZSTD_e_continue, ZSTD_e_flush, ZSTD_e_end,
  } = constants;

  // ---- Errors and validation, worded as Node words them ----

  function coded(Type, code, message) {
    const error = new Type(message);
    error.code = code;
    return error;
  }
  function received(value) {
    if (value === null || value === undefined) return `Received ${value}`;
    if (typeof value === 'function') return `Received function ${value.name}`;
    if (typeof value === 'object')
      return value.constructor && value.constructor.name ? `Received an instance of ${value.constructor.name}` : 'Received [Object: null prototype] {}';
    let shown = typeof value === 'bigint' ? `${value}n` : String(value);
    if (typeof value === 'string') {
      if (shown.length > 28) shown = `${shown.slice(0, 25)}...`;
      shown = shown.includes("'") ? JSON.stringify(shown) : `'${shown}'`;
    }
    return `Received type ${typeof value} (${shown})`;
  }
  const errors = {
    INVALID_ARG_TYPE(name, expected, value) {
      if (Array.isArray(expected)) expected = `${expected.slice(0, -1).join(', ')}, or ${expected[expected.length - 1]}`;
      const kind = name.includes('.') ? 'property' : 'argument';
      const type = /^[a-z]/.test(expected) ? 'of type' : 'an instance of';
      return coded(TypeError, 'ERR_INVALID_ARG_TYPE', `The "${name}" ${kind} must be ${type} ${expected}. ${received(value)}`);
    },
    OUT_OF_RANGE(name, range, value) {
      let shown = String(value);
      if (Number.isInteger(value) && Math.abs(value) > 2 ** 32) shown = shown.replace(/\B(?=(\d{3})+$)/g, '_');
      return coded(RangeError, 'ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be ${range}. Received ${shown}`);
    },
    BUFFER_TOO_LARGE: limit => coded(RangeError, 'ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${limit} bytes`),
    BROTLI_INVALID_PARAM: key => coded(RangeError, 'ERR_BROTLI_INVALID_PARAM', `${key} is not a valid Brotli parameter`),
    ZSTD_INVALID_PARAM: key => coded(RangeError, 'ERR_ZSTD_INVALID_PARAM', `${key} is not a valid zstd parameter`),
    ZLIB_INITIALIZATION_FAILED: () => coded(Error, 'ERR_ZLIB_INITIALIZATION_FAILED', 'Initialization failed'),
    ABORT() {
      const error = coded(Error, 'ABORT_ERR', 'The operation was aborted');
      error.name = 'AbortError';
      return error;
    },
  };
  function validateFunction(value, name) {
    if (typeof value !== 'function') throw errors.INVALID_ARG_TYPE(name, 'function', value);
  }
  function validateObject(value, name) {
    if (value === null || typeof value !== 'object' || Array.isArray(value)) throw errors.INVALID_ARG_TYPE(name, 'object', value);
  }
  function validateFiniteNumber(number, name) {
    if (number === undefined || NumberIsNaN(number)) return false;
    if (Number.isFinite(number)) return true;
    if (typeof number !== 'number') throw errors.INVALID_ARG_TYPE(name, 'number', number);
    throw errors.OUT_OF_RANGE(name, 'a finite number', number);
  }
  function checkRangesOrGetDefault(number, name, lower, upper, fallback) {
    if (!validateFiniteNumber(number, name)) return fallback;
    if (number < lower || number > upper) throw errors.OUT_OF_RANGE(name, `>= ${lower} and <= ${upper}`, number);
    return number;
  }
  function genericNodeError(message, options) {
    const error = new Error(message);
    error.errno = options.errno;
    error.code = options.code;
    return error;
  }
  function toClass(constructor, name, Base) {
    ObjectDefineProperty(constructor, 'name', { value: name, configurable: true });
    Object.setPrototypeOf(constructor, Base);
    constructor.prototype = Object.create(Base.prototype, {
      constructor: { value: constructor, writable: true, configurable: true },
    });
  }
  const finished = (stream, callback) => streams.finished(stream, callback);

  function crc32(data, value = 0) {
    if (typeof data === 'string') data = Buffer.from(data);
    else if (isArrayBufferView(data)) data = Buffer.from(data.buffer, data.byteOffset, data.byteLength);
    else {
      throw coded(TypeError, 'ERR_INVALID_ARG_TYPE',
        `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView. ${received(data)}`);
    }
    if (typeof value !== 'number') throw errors.INVALID_ARG_TYPE('value', 'number', value);
    if (!Number.isInteger(value)) throw errors.OUT_OF_RANGE('value', 'an integer', value);
    if (value < 0 || value > 0xffffffff) throw errors.OUT_OF_RANGE('value', '>= 0 && <= 4294967295', value);
    return native.crc32(data, value);
  }

  // ---- The handles behind the streams ----

  // brotli and zstd report a number; its name is the constant with that value.
  const failureNames = { __proto__: null };
  for (const name of ObjectKeys(constants)) {
    if (name.startsWith('BROTLI_DECODER_ERROR_')) failureNames[constants[name]] = `ERR_${name.slice('BROTLI_DECODER'.length)}`;
    else if (name.startsWith('ZSTD_error_')) failureNames[constants[name]] = name;
  }
  const uint8 = view => (view instanceof Uint8Array ? view : new Uint8Array(view.buffer, view.byteOffset, view.byteLength));

  // A write does its work at once and reports it from a later turn, so callers
  // see the order a thread pool would give them.
  class NativeHandle {
    #handle;
    #busy = false;
    #closing = false;
    #state;
    #callback;
    onerror = undefined;
    constructor(mode) {
      this.#handle = native.create(mode);
    }
    /* Shared by the three init methods. */
    _connect(state, callback) {
      this.#state = state;
      this.#callback = callback;
      return this.#handle;
    }
    #fail(failure) {
      if (typeof this.onerror === 'function')
        this.onerror(failure[0], failure[1], failure[2] || failureNames[failure[1]]);
    }
    #work(flush, input, inOffset, inLength, output, outOffset, outLength) {
      if (this.#busy) throw coded(Error, 'ERR_INVALID_STATE', 'Write already in progress');
      const failure = native.work(this.#handle, this.#state, flush,
        input === null ? null : uint8(input), inOffset, inLength, uint8(output), outOffset, outLength);
      if (failure === false) throw coded(RangeError, 'ERR_OUT_OF_RANGE', 'The range is outside its buffer');
      return failure;
    }
    write(...args) {
      const failure = this.#work(...args);
      this.#busy = true;
      setImmediate(() => {
        this.#busy = false;
        try {
          if (failure) this.#fail(failure);
          else if (!this.#closing || this.#callback) this.#callback.call(this);
        }
        finally {
          if (this.#closing && !this.#busy) this.close();
        }
      });
    }
    writeSync(...args) {
      const failure = this.#work(...args);
      if (failure) this.#fail(failure);
    }
    params(level, strategy) {
      const failure = native.params(this.#handle, level, strategy);
      if (failure) this.#fail(failure);
    }
    reset() {
      if (this.#busy) throw new Error('Cannot reset zlib stream while a write is in progress');
      const failure = native.reset(this.#handle);
      if (failure) this.#fail(failure);
    }
    // Whether zstd is still inside a frame.
    get pending() {
      return native.pending(this.#handle);
    }
    close() {
      if (this.#busy) {
        this.#closing = true;
        return;
      }
      this.#closing = false;
      native.close(this.#handle);
    }
  }
  class NativeZlib extends NativeHandle {
    init(windowBits, level, memLevel, strategy, writeState, callback, dictionary) {
      const failure = native.init_zlib(this._connect(writeState, callback), windowBits, level, memLevel, strategy,
        dictionary === undefined ? undefined : uint8(dictionary));
      if (failure) throw errors.ZLIB_INITIALIZATION_FAILED();
    }
  }
  class NativeBrotli extends NativeHandle {
    init(params, writeState, callback) {
      return native.init_state(this._connect(writeState, callback), params);
    }
  }
  class NativeZstd extends NativeHandle {
    init(params, pledgedSrcSize, writeState, callback) {
      const handle = this._connect(writeState, callback);
      const taken = typeof pledgedSrcSize === 'number' ? native.init_state(handle, params, pledgedSrcSize) : native.init_state(handle, params);
      if (!taken) throw coded(Error, 'ERR_ZLIB_INITIALIZATION_FAILED', 'Setting parameter failed');
    }
  }

  const owner_symbol = Symbol('owner_symbol');
  const kFlushFlag = Symbol('kFlushFlag');
  const kError = Symbol('kError');

  // Translation table for return codes.
  const codes = {
    Z_OK: constants.Z_OK,
    Z_STREAM_END: constants.Z_STREAM_END,
    Z_NEED_DICT: constants.Z_NEED_DICT,
    Z_ERRNO: constants.Z_ERRNO,
    Z_STREAM_ERROR: constants.Z_STREAM_ERROR,
    Z_DATA_ERROR: constants.Z_DATA_ERROR,
    Z_MEM_ERROR: constants.Z_MEM_ERROR,
    Z_BUF_ERROR: constants.Z_BUF_ERROR,
    Z_VERSION_ERROR: constants.Z_VERSION_ERROR,
  };
  for (const ckey of ObjectKeys(codes)) {
    codes[codes[ckey]] = ckey;
  }

  function zlibBuffer(engine, buffer, callback) {
    validateFunction(callback, 'callback');
    // Streams do not support non-Uint8Array ArrayBufferViews yet. Convert it to a Buffer without copying.
    if (isArrayBufferView(buffer)) {
      buffer = Buffer.from(buffer.buffer, buffer.byteOffset, buffer.byteLength);
    } else if (isAnyArrayBuffer(buffer)) {
      buffer = Buffer.from(buffer);
    }
    engine.buffers = null;
    engine.nread = 0;
    engine.cb = callback;
    engine.on('data', zlibBufferOnData);
    engine.on('error', zlibBufferOnError);
    engine.on('end', zlibBufferOnEnd);
    engine.end(buffer);
  }

  function zlibBufferOnData(chunk) {
    if (!this.buffers) this.buffers = [chunk];
    else ArrayPrototypePush.call(this.buffers, chunk);
    this.nread += chunk.length;
    const maxOutputLength = this._maxOutputLength;
    if (this.nread > maxOutputLength) {
      this.close();
      this.removeAllListeners('end');
      this.cb(errors.BUFFER_TOO_LARGE(maxOutputLength));
    }
  }

  function zlibBufferOnError(err) {
    this.removeAllListeners('end');
    this.cb(err);
  }

  function zlibBufferOnEnd() {
    let buf;
    if (this.nread === 0) {
      buf = Buffer.alloc(0);
    } else {
      const bufs = this.buffers;
      buf = bufs.length === 1 ? bufs[0] : Buffer.concat(bufs, this.nread);
    }
    this.close();
    if (this._info) this.cb(null, { buffer: buf, engine: this });
    else this.cb(null, buf);
  }

  function zlibBufferSync(engine, buffer) {
    if (typeof buffer === 'string') {
      buffer = Buffer.from(buffer);
    } else if (!isArrayBufferView(buffer)) {
      if (isAnyArrayBuffer(buffer)) {
        buffer = Buffer.from(buffer);
      } else {
        throw errors.INVALID_ARG_TYPE('buffer', 'string, Buffer, TypedArray, DataView, or ArrayBuffer', buffer);
      }
    }
    buffer = processChunkSync(engine, buffer, engine._finishFlushFlag);
    if (engine._info) return { buffer, engine };
    return buffer;
  }

  function zlibOnError(message, errno, code) {
    const self = this[owner_symbol];
    // There is no way to cleanly recover. Continuing only obscures problems.
    const error = new Error(message);
    error.errno = errno;
    error.code = code;
    self.destroy(error);
    self[kError] = error;
  }

  const FLUSH_BOUND = [
    [Z_NO_FLUSH, Z_BLOCK],
    [BROTLI_OPERATION_PROCESS, BROTLI_OPERATION_EMIT_METADATA],
    [ZSTD_e_continue, ZSTD_e_end],
  ];
  const FLUSH_BOUND_IDX_NORMAL = 0;
  const FLUSH_BOUND_IDX_BROTLI = 1;
  const FLUSH_BOUND_IDX_ZSTD = 2;

  // The base class for all Zlib-style streams.
  function ZlibBase(opts, mode, handle, { flush, finishFlush, fullFlush }) {
    let chunkSize = Z_DEFAULT_CHUNK;
    let maxOutputLength = kMaxLength;
    // The ZlibBase class is not exported to user land, the mode should only be passed in by us.

    let flushBoundIdx;
    if (mode === BROTLI_ENCODE || mode === BROTLI_DECODE) {
      flushBoundIdx = FLUSH_BOUND_IDX_BROTLI;
    } else if (mode === ZSTD_COMPRESS || mode === ZSTD_DECOMPRESS) {
      flushBoundIdx = FLUSH_BOUND_IDX_ZSTD;
    } else {
      flushBoundIdx = FLUSH_BOUND_IDX_NORMAL;
    }

    if (opts) {
      chunkSize = opts.chunkSize;
      if (!validateFiniteNumber(chunkSize, 'options.chunkSize')) {
        chunkSize = Z_DEFAULT_CHUNK;
      } else if (chunkSize < Z_MIN_CHUNK) {
        throw errors.OUT_OF_RANGE('options.chunkSize', `>= ${Z_MIN_CHUNK}`, chunkSize);
      }

          flush = checkRangesOrGetDefault(opts.flush, 'options.flush', FLUSH_BOUND[flushBoundIdx][0], FLUSH_BOUND[flushBoundIdx][1], flush);
          finishFlush = checkRangesOrGetDefault(opts.finishFlush, 'options.finishFlush', FLUSH_BOUND[flushBoundIdx][0], FLUSH_BOUND[flushBoundIdx][1], finishFlush);
          maxOutputLength = checkRangesOrGetDefault(opts.maxOutputLength, 'options.maxOutputLength', 1, kMaxLength, kMaxLength);

      if (opts.encoding || opts.objectMode || opts.writableObjectMode) {
        opts = { ...opts };
        opts.encoding = null;
        opts.objectMode = false;
        opts.writableObjectMode = false;
      }
    }

    Transform.apply(this, [{ autoDestroy: true, ...opts }]);
    this[kError] = null;
    this.bytesWritten = 0;
    this._handle = handle;
    handle[owner_symbol] = this;
    // Used by processCallback() and zlibOnError()
    handle.onerror = zlibOnError;
    this._outBuffer = Buffer.allocUnsafe(chunkSize);
    this._outOffset = 0;

    this._chunkSize = chunkSize;
    this._defaultFlushFlag = flush;
    this._finishFlushFlag = finishFlush;
    this._defaultFullFlushFlag = fullFlush;
    this._info = opts && opts.info;
    this._maxOutputLength = maxOutputLength;
  }
  toClass(ZlibBase, 'ZlibBase', Transform);

  ObjectDefineProperty(ZlibBase.prototype, '_closed', {
    configurable: true,
    enumerable: true,
    get() {
      return !this._handle;
    },
  });

  // `bytesRead` made sense as a name when looking from the zlib engine's
  // perspective, but it is inconsistent with all other streams exposed by Node.js
  // that have this concept, where it stands for the number of bytes read
  // *from* the stream (that is, net.Socket/tls.Socket & file system streams).
  ObjectDefineProperty(ZlibBase.prototype, 'bytesRead', {
    configurable: true,
    get: function () {
      return this.bytesWritten;
    },
    set: function (value) {
      this.bytesWritten = value;
    },
  });

  ZlibBase.prototype.reset = function () {
    return this._handle.reset();
  };

  // This is the _flush function called by the transform class, internally, when the last chunk has been written.
  ZlibBase.prototype._flush = function (callback) {
    this._transform(Buffer.alloc(0), '', callback);
  };

  // Force Transform compat behavior.
  ZlibBase.prototype._final = function (callback) {
    callback();
  };

  // If a flush is scheduled while another flush is still pending, a way to figure out which one is the 'stronger' flush is needed.
  // This is currently only used to figure out which flush flag to use for the last chunk.
  // Roughly, the following holds:
  // Z_NO_FLUSH (< Z_TREES) < Z_BLOCK < Z_PARTIAL_FLUSH < Z_SYNC_FLUSH < Z_FULL_FLUSH < Z_FINISH
  const flushiness = [];
  const kFlushFlagList = [Z_NO_FLUSH, Z_BLOCK, Z_PARTIAL_FLUSH, Z_SYNC_FLUSH, Z_FULL_FLUSH, Z_FINISH];
  for (let i = 0; i < kFlushFlagList.length; i++) {
    flushiness[kFlushFlagList[i]] = i;
  }

  function maxFlush(a, b) {
    return flushiness[a] > flushiness[b] ? a : b;
  }

  // Set up a list of 'special' buffers that can be written using .write()
  // from the .flush() code as a way of introducing flushing operations into the
  // write sequence.
  const kFlushBuffers = [];
  {
    const dummyArrayBuffer = new ArrayBuffer();
    for (const flushFlag of kFlushFlagList) {
      kFlushBuffers[flushFlag] = Buffer.from(dummyArrayBuffer);
      kFlushBuffers[flushFlag][kFlushFlag] = flushFlag;
    }
  }

  ZlibBase.prototype.flush = function (kind, callback) {
    if (typeof kind === 'function' || (kind === undefined && !callback)) {
      callback = kind;
      kind = this._defaultFullFlushFlag;
    }
    if (this.writableFinished) {
      if (callback) process.nextTick(callback);
    } else if (this.writableEnded) {
      if (callback) this.once('end', callback);
    } else {
      this.write(kFlushBuffers[kind], '', callback);
    }
  };

  ZlibBase.prototype.close = function (callback) {
    if (callback) finished(this, callback);
    this.destroy();
  };

  ZlibBase.prototype._destroy = function (err, callback) {
    _close(this);
    callback(err);
  };

  ZlibBase.prototype._transform = function (chunk, encoding, cb) {
    let flushFlag = this._defaultFlushFlag;
    // We use a 'fake' zero-length chunk to carry information about flushes from the public API to the actual stream implementation.
    if (typeof chunk[kFlushFlag] === 'number') {
      flushFlag = chunk[kFlushFlag];
    }

    // For the last chunk, also apply `_finishFlushFlag`.
    if (this.writableEnded && this.writableLength === chunk.byteLength) {
      flushFlag = maxFlush(flushFlag, this._finishFlushFlag);
    }
    processChunk(this, chunk, flushFlag, cb);
  };

  ZlibBase.prototype._processChunk = function (chunk, flushFlag, cb) {
    // _processChunk() is left for backwards compatibility
    if (typeof cb === 'function') processChunk(this, chunk, flushFlag, cb);
    else return processChunkSync(this, chunk, flushFlag);
  };

  function processChunkSync(self, chunk, flushFlag) {
    let availInBefore = chunk.byteLength;
    let availOutBefore = self._chunkSize - self._outOffset;
    let inOff = 0;
    let availOutAfter;
    let availInAfter;

    const buffers = [];
    let nread = 0;
    let inputRead = 0;
    const state = self._writeState;
    const handle = self._handle;
    let buffer = self._outBuffer;
    let offset = self._outOffset;
    const chunkSize = self._chunkSize;

    let error;
    self.on('error', function onError(er) {
      error = er;
    });

    while (true) {
      handle.writeSync(
        flushFlag,
        chunk, // in
        inOff, // in_off
        availInBefore, // in_len
        buffer, // out
        offset, // out_off
        availOutBefore, // out_len
      );
      if (error) {
        if (typeof error === 'string') {
          error = new Error(error);
        } else if (!Error.isError(error)) {
          error = new Error(String(error));
        }
        throw error;
      } else if (self[kError]) throw self[kError];

      availOutAfter = state[0];
      availInAfter = state[1];

      const inDelta = availInBefore - availInAfter;
      inputRead += inDelta;

      const have = availOutBefore - availOutAfter;
      if (have > 0) {
        const out = buffer.slice(offset, offset + have);
        offset += have;
        ArrayPrototypePush.call(buffers, out);
        nread += out.byteLength;

        const maxOutputLength = self._maxOutputLength;
        if (nread > maxOutputLength) {
          _close(self);
          throw errors.BUFFER_TOO_LARGE(maxOutputLength);
        }
      } else {
      }

      // Exhausted the output buffer, or used all the input create a new one.
      if (availOutAfter === 0 || offset >= chunkSize) {
        availOutBefore = chunkSize;
        offset = 0;
        buffer = Buffer.allocUnsafe(chunkSize);
      }

      if (availOutAfter === 0) {
        // Not actually done. Need to reprocess.
        // Also, update the availInBefore to the availInAfter value,
        // so that if we have to hit it a third (fourth, etc.) time,
        // it'll have the correct byte counts.
        inOff += inDelta;
        availInBefore = availInAfter;
      } else {
        break;
      }
    }

    self.bytesWritten = inputRead;
    _close(self);

    if (nread === 0) return Buffer.alloc(0);

    return buffers.length === 1 ? buffers[0] : Buffer.concat(buffers, nread);
  }

  function processChunk(self, chunk, flushFlag, cb) {
    const handle = self._handle;
    if (!handle) return process.nextTick(cb);

    handle.buffer = chunk;
    handle.cb = cb;
    handle.availOutBefore = self._chunkSize - self._outOffset;
    handle.availInBefore = chunk.byteLength;
    handle.inOff = 0;
    handle.flushFlag = flushFlag;

    handle.write(
      flushFlag, // flush
      chunk, // in
      0, // in_off
      handle.availInBefore, // in_len
      self._outBuffer, // out
      self._outOffset, // out_off
      handle.availOutBefore, // out_len
    );
  }

  function processCallback() {
    // This callback's context (`this`) is the `_handle` (ZCtx) object. It is
    // important to null out the values once they are no longer needed since
    // `_handle` can stay in memory long after the buffer is needed.
    const handle = this;
    const self = this[owner_symbol];
    const state = self._writeState;

    if (self.destroyed) {
      this.buffer = null;
      this.cb();
      return;
    }

    const availOutAfter = state[0];
    const availInAfter = state[1];

    const inDelta = handle.availInBefore - availInAfter;
    self.bytesWritten += inDelta;

    const have = handle.availOutBefore - availOutAfter;
    let streamBufferIsFull = false;
    if (have > 0) {
      const out = self._outBuffer.slice(self._outOffset, self._outOffset + have);
      self._outOffset += have;
      streamBufferIsFull = !self.push(out);
    } else {
    }

    if (self.destroyed) {
      this.cb();
      return;
    }

    // Exhausted the output buffer, or used all the input create a new one.
    let chunkSize;
    if (availOutAfter === 0 || self._outOffset >= (chunkSize = self._chunkSize)) {
      chunkSize ??= self._chunkSize;
      handle.availOutBefore = chunkSize;
      self._outOffset = 0;
      self._outBuffer = Buffer.allocUnsafe(chunkSize);
    }

    if (availOutAfter === 0) {
      // Not actually done. Need to reprocess.
      // Also, update the availInBefore to the availInAfter value,
      // so that if we have to hit it a third (fourth, etc.) time,
      // it'll have the correct byte counts.
      handle.inOff += inDelta;
      handle.availInBefore = availInAfter;

      if (!streamBufferIsFull) {
        this.write(
          handle.flushFlag, // flush
          this.buffer, // in
          handle.inOff, // in_off
          handle.availInBefore, // in_len
          self._outBuffer, // out
          self._outOffset, // out_off
          self._chunkSize, // out_len
        );
      } else {
        const oldRead = self._read;
        self._read = n => {
          self._read = oldRead;
          this.write(
            handle.flushFlag, // flush
            this.buffer, // in
            handle.inOff, // in_off
            handle.availInBefore, // in_len
            self._outBuffer, // out
            self._outOffset, // out_off
            self._chunkSize, // out_len
          );
          self._read(n);
        };
      }
      return;
    }

    if (availInAfter > 0) {
      // If we have more input that should be written, but we also have output
      // space available, that means that the compression library was not
      // interested in receiving more data, and in particular that the input
      // stream has ended early.
      // This applies to streams where we don't check data past the end of
      // what was consumed; that is, everything except Gunzip/Unzip.
      self.push(null);
    }

    // Finished with the chunk.
    this.buffer = null;
    this.cb();
  }

  function _close(engine) {
    // Caller may invoke .close after a zlib error (which will null _handle)
    engine._handle?.close();
    engine._handle = null;
  }

  const zlibDefaultOpts = {
    flush: Z_NO_FLUSH,
    finishFlush: Z_FINISH,
    fullFlush: Z_FULL_FLUSH,
  };
  // Base class for all streams actually backed by zlib and using zlib-specific
  // parameters.
  function Zlib(opts, mode) {
    let windowBits = Z_DEFAULT_WINDOWBITS;
    let level = Z_DEFAULT_COMPRESSION;
    let memLevel = Z_DEFAULT_MEMLEVEL;
    let strategy = Z_DEFAULT_STRATEGY;
    let dictionary;

    if (opts) {
      // windowBits is special. On the compression side, 0 is an invalid value.
      // But on the decompression side, a value of 0 for windowBits tells zlib
      // to use the window size in the zlib header of the compressed stream.
      if ((opts.windowBits == null || opts.windowBits === 0) && (mode === INFLATE || mode === GUNZIP || mode === UNZIP)) {
        windowBits = 0;
      } else {
        // `{ windowBits: 8 }` is valid for deflate but not gzip.
        const min = Z_MIN_WINDOWBITS + (mode === GZIP ? 1 : 0);
        windowBits = checkRangesOrGetDefault(
          opts.windowBits,
          'options.windowBits',
          min,
          Z_MAX_WINDOWBITS,
          Z_DEFAULT_WINDOWBITS,
        );
      }

      level = checkRangesOrGetDefault(opts.level, 'options.level', Z_MIN_LEVEL, Z_MAX_LEVEL, Z_DEFAULT_COMPRESSION);
          memLevel = checkRangesOrGetDefault(opts.memLevel, 'options.memLevel', Z_MIN_MEMLEVEL, Z_MAX_MEMLEVEL, Z_DEFAULT_MEMLEVEL);
          strategy = checkRangesOrGetDefault(opts.strategy, 'options.strategy', Z_DEFAULT_STRATEGY, Z_FIXED, Z_DEFAULT_STRATEGY);

      dictionary = opts.dictionary;
      if (dictionary !== undefined && !isArrayBufferView(dictionary)) {
        if (isAnyArrayBuffer(dictionary)) {
          dictionary = Buffer.from(dictionary);
        } else {
          throw errors.INVALID_ARG_TYPE('options.dictionary', 'Buffer, TypedArray, DataView, or ArrayBuffer', dictionary);
        }
      }
    }

    const handle = new NativeZlib(mode);
    this._writeState = new Uint32Array(2);
    handle.init(windowBits, level, memLevel, strategy, this._writeState, processCallback, dictionary);

    ZlibBase.apply(this, [opts, mode, handle, zlibDefaultOpts]);

    this._level = level;
    this._strategy = strategy;
  }
  toClass(Zlib, 'Zlib', ZlibBase);

  // This callback is used by `.params()` to wait until a full flush happened before adjusting the parameters.
  // In particular, the call to the native `params()` function should not happen while a write is currently in progress on the threadpool.
  function paramsAfterFlushCallback(level, strategy, callback) {
    // Closed while the flush was on its way.
    if (!this._handle) return;
    this._handle.params(level, strategy);
    if (!this.destroyed) {
      this._level = level;
      this._strategy = strategy;
      if (callback) callback();
    }
  }

  Zlib.prototype.params = function params(level, strategy, callback) {
    checkRangesOrGetDefault(level, 'level', Z_MIN_LEVEL, Z_MAX_LEVEL);
    checkRangesOrGetDefault(strategy, 'strategy', Z_DEFAULT_STRATEGY, Z_FIXED);

    if (this._level !== level || this._strategy !== strategy) {
      this.flush(Z_SYNC_FLUSH, paramsAfterFlushCallback.bind(this, level, strategy, callback));
    } else {
      process.nextTick(callback);
    }
  };

  function Deflate(opts) {
    if (!(this instanceof Deflate)) return new Deflate(opts);
    Zlib.apply(this, [opts, DEFLATE]);
  }
  toClass(Deflate, 'Deflate', Zlib);

  function Inflate(opts) {
    if (!(this instanceof Inflate)) return new Inflate(opts);
    Zlib.apply(this, [opts, INFLATE]);
  }
  toClass(Inflate, 'Inflate', Zlib);

  function Gzip(opts) {
    if (!(this instanceof Gzip)) return new Gzip(opts);
    Zlib.apply(this, [opts, GZIP]);
  }
  toClass(Gzip, 'Gzip', Zlib);

  function Gunzip(opts) {
    if (!(this instanceof Gunzip)) return new Gunzip(opts);
    Zlib.apply(this, [opts, GUNZIP]);
  }
  toClass(Gunzip, 'Gunzip', Zlib);

  function DeflateRaw(opts) {
    if (opts && opts.windowBits === 8) opts.windowBits = 9;
    if (!(this instanceof DeflateRaw)) return new DeflateRaw(opts);
    Zlib.apply(this, [opts, DEFLATERAW]);
  }
  toClass(DeflateRaw, 'DeflateRaw', Zlib);

  function InflateRaw(opts) {
    if (!(this instanceof InflateRaw)) return new InflateRaw(opts);
    Zlib.apply(this, [opts, INFLATERAW]);
  }
  toClass(InflateRaw, 'InflateRaw', Zlib);

  function Unzip(opts) {
    if (!(this instanceof Unzip)) return new Unzip(opts);
    Zlib.apply(this, [opts, UNZIP]);
  }
  toClass(Unzip, 'Unzip', Zlib);

  function createConvenienceMethod(ctor, sync, methodName, isZstd) {
    if (sync) {
      const fn = function (buffer, opts) {
        return zlibBufferSync(new ctor(opts), buffer);
      };
      ObjectDefineProperty(fn, 'name', { value: methodName });
      return fn;
    } else {
      const fn = function (buffer, opts, callback) {
        if (typeof opts === 'function') {
          callback = opts;
          opts = {};
        }
        // For zstd compression, we need to set pledgedSrcSize to the buffer size
        // so that the content size is included in the frame header
        if (isZstd) {
          // Calculate buffer size
          let bufferSize;
          if (typeof buffer === 'string') {
            bufferSize = Buffer.byteLength(buffer);
          } else if (isArrayBufferView(buffer)) {
            bufferSize = buffer.byteLength;
          } else if (isAnyArrayBuffer(buffer)) {
            bufferSize = buffer.byteLength;
          } else {
            bufferSize = 0;
          }
          // Set pledgedSrcSize if not already set
          if (!opts?.pledgedSrcSize && bufferSize > 0) {
            opts = { ...opts, pledgedSrcSize: bufferSize };
          }
        }
        return zlibBuffer(new ctor(opts), buffer, callback);
      };
      ObjectDefineProperty(fn, 'name', { value: methodName });
      return fn;
    }
  }

  const kMaxBrotliParam = 9;

  const brotliInitParamsArray = new Uint32Array(kMaxBrotliParam + 1);

  const brotliDefaultOpts = {
    flush: BROTLI_OPERATION_PROCESS,
    finishFlush: BROTLI_OPERATION_FINISH,
    fullFlush: BROTLI_OPERATION_FLUSH,
  };
  function Brotli(opts, mode) {

    TypedArrayPrototypeFill.call(brotliInitParamsArray, -1);
    if (opts?.params) {
      ArrayPrototypeForEach.call(ObjectKeys(opts.params), origKey => {
        const key = +origKey;
        if (NumberIsNaN(key) || key < 0 || key > kMaxBrotliParam || (brotliInitParamsArray[key] | 0) !== -1) {
          throw errors.BROTLI_INVALID_PARAM(origKey);
        }

        const value = opts.params[origKey];
        if (typeof value !== 'number' && typeof value !== 'boolean') {
          throw errors.INVALID_ARG_TYPE('options.params[key]', 'number', opts.params[origKey]);
        }
        brotliInitParamsArray[key] = value;
      });
    }

    const handle = new NativeBrotli(mode);

    this._writeState = new Uint32Array(2);
    if (!handle.init(brotliInitParamsArray, this._writeState, processCallback)) {
      throw errors.ZLIB_INITIALIZATION_FAILED();
    }

    ZlibBase.apply(this, [opts, mode, handle, brotliDefaultOpts]);
  }
  toClass(Brotli, 'Brotli', Zlib);

  function BrotliCompress(opts) {
    if (!(this instanceof BrotliCompress)) return new BrotliCompress(opts);
    Brotli.apply(this, [opts, BROTLI_ENCODE]);
  }
  toClass(BrotliCompress, 'BrotliCompress', Brotli);

  function BrotliDecompress(opts) {
    if (!(this instanceof BrotliDecompress)) return new BrotliDecompress(opts);
    Brotli.apply(this, [opts, BROTLI_DECODE]);
  }
  toClass(BrotliDecompress, 'BrotliDecompress', Brotli);

  const zstdDefaultOpts = {
    flush: ZSTD_e_continue,
    finishFlush: ZSTD_e_end,
    fullFlush: ZSTD_e_flush,
  };

  class Zstd extends ZlibBase {
    constructor(opts, mode, initParamsArray, maxParam) {

      initParamsArray.fill(-1);
      if (opts?.params) {
        ObjectKeys(opts.params).forEach(origKey => {
          const key = +origKey;
          if (NumberIsNaN(key) || key < 0 || key > maxParam || (initParamsArray[key] | 0) !== -1) {
            throw errors.ZSTD_INVALID_PARAM(origKey);
          }

          const value = opts.params[origKey];
          if (typeof value !== 'number' && typeof value !== 'boolean') {
            throw errors.INVALID_ARG_TYPE('options.params[key]', 'number', opts.params[origKey]);
          }
          initParamsArray[key] = value;
        });
      }

      const handle = new NativeZstd(mode);

      const pledgedSrcSize = opts?.pledgedSrcSize ?? undefined;

      const writeState = new Uint32Array(2);
      handle.init(initParamsArray, pledgedSrcSize, writeState, processCallback);
      super(opts, mode, handle, zstdDefaultOpts);
      this._writeState = writeState;
    }
  }

  const kMaxZstdCParam = MathMax(...ObjectKeys(constants).map(key => (key.startsWith('ZSTD_c_') ? constants[key] : 0)));

  const zstdInitCParamsArray = new Uint32Array(kMaxZstdCParam + 1);

  class ZstdCompress extends Zstd {
    constructor(opts) {
      super(opts, ZSTD_COMPRESS, zstdInitCParamsArray, kMaxZstdCParam);
    }
  }

  const kMaxZstdDParam = MathMax(...ObjectKeys(constants).map(key => (key.startsWith('ZSTD_d_') ? constants[key] : 0)));

  const zstdInitDParamsArray = new Uint32Array(kMaxZstdDParam + 1);

  class ZstdDecompress extends Zstd {
    constructor(opts) {
      super(opts, ZSTD_DECOMPRESS, zstdInitDParamsArray, kMaxZstdDParam);
    }
  }


  const zlib = {
    crc32,
    Deflate,
    Inflate,
    Gzip,
    Gunzip,
    DeflateRaw,
    InflateRaw,
    Unzip,
    BrotliCompress,
    BrotliDecompress,
    ZstdCompress,
    ZstdDecompress,

    deflate: createConvenienceMethod(Deflate, false, 'deflate'),
    deflateSync: createConvenienceMethod(Deflate, true, 'deflateSync'),
    gzip: createConvenienceMethod(Gzip, false, 'gzip'),
    gzipSync: createConvenienceMethod(Gzip, true, 'gzipSync'),
    deflateRaw: createConvenienceMethod(DeflateRaw, false, 'deflateRaw'),
    deflateRawSync: createConvenienceMethod(DeflateRaw, true, 'deflateRawSync'),
    unzip: createConvenienceMethod(Unzip, false, 'unzip'),
    unzipSync: createConvenienceMethod(Unzip, true, 'unzipSync'),
    inflate: createConvenienceMethod(Inflate, false, 'inflate'),
    inflateSync: createConvenienceMethod(Inflate, true, 'inflateSync'),
    gunzip: createConvenienceMethod(Gunzip, false, 'gunzip'),
    gunzipSync: createConvenienceMethod(Gunzip, true, 'gunzipSync'),
    inflateRaw: createConvenienceMethod(InflateRaw, false, 'inflateRaw'),
    inflateRawSync: createConvenienceMethod(InflateRaw, true, 'inflateRawSync'),
    brotliCompress: createConvenienceMethod(BrotliCompress, false, 'brotliCompress'),
    brotliCompressSync: createConvenienceMethod(BrotliCompress, true, 'brotliCompressSync'),
    brotliDecompress: createConvenienceMethod(BrotliDecompress, false, 'brotliDecompress'),
    brotliDecompressSync: createConvenienceMethod(BrotliDecompress, true, 'brotliDecompressSync'),
    zstdCompress: createConvenienceMethod(ZstdCompress, false, 'zstdCompress', true),
    zstdCompressSync: createConvenienceMethod(ZstdCompress, true, 'zstdCompressSync'),
    zstdDecompress: createConvenienceMethod(ZstdDecompress, false, 'zstdDecompress'),
    zstdDecompressSync: createConvenienceMethod(ZstdDecompress, true, 'zstdDecompressSync'),

    createDeflate: function (options) {
      return new Deflate(options);
    },
    createInflate: function (options) {
      return new Inflate(options);
    },
    createDeflateRaw: function (options) {
      return new DeflateRaw(options);
    },
    createInflateRaw: function (options) {
      return new InflateRaw(options);
    },
    createGzip: function (options) {
      return new Gzip(options);
    },
    createGunzip: function (options) {
      return new Gunzip(options);
    },
    createUnzip: function (options) {
      return new Unzip(options);
    },
    createBrotliCompress: function (options) {
      return new BrotliCompress(options);
    },
    createBrotliDecompress: function (options) {
      return new BrotliDecompress(options);
    },
    createZstdCompress: function (options) {
      return new ZstdCompress(options);
    },
    createZstdDecompress: function (options) {
      return new ZstdDecompress(options);
    },
  };

  ObjectDefineProperties(zlib, {
    constants: {
      enumerable: true,
      value: ObjectFreeze(constants),
    },
    codes: {
      enumerable: true,
      value: ObjectFreeze(codes),
    },
  });


  // The constants are also properties of the module, unlisted.
  for (const name of LEGACY_CONSTANTS) ObjectDefineProperty(zlib, name, { value: constants[name] });

  // ---- node:zlib/iter, from Bun's src/js/internal/streams/iter/transform.ts ----

  // Option validation helpers (matching lib/zlib.js validation patterns)

  // Default output buffer size for compression transforms. Larger than
  // Z_DEFAULT_CHUNK (16KB) to reduce the number of threadpool re-entries
  // when the engine has more output than fits in one buffer. 64KB matches
  // BATCH_HWM and the typical input chunk size from pull().
  const DEFAULT_OUTPUT_SIZE = 64 * 1024;

  // Batch high water mark - yield output in chunks of approximately this size.
  const BATCH_HWM = DEFAULT_OUTPUT_SIZE;

  // Pre-allocated empty buffer for flush/finalize calls.
  const kEmpty = Buffer.alloc(0);

  function validateChunkSize(options) {
    let chunkSize = options.chunkSize;
    if (!validateFiniteNumber(chunkSize, 'options.chunkSize')) {
      chunkSize = DEFAULT_OUTPUT_SIZE;
    } else if (chunkSize < Z_MIN_CHUNK) {
      throw errors.OUT_OF_RANGE('options.chunkSize', `>= ${Z_MIN_CHUNK}`, chunkSize);
    }
    return chunkSize;
  }

  function validateDictionary(dictionary) {
    if (dictionary === undefined) return undefined;
    if (isArrayBufferView(dictionary)) return dictionary;
    if (isAnyArrayBuffer(dictionary)) return Buffer.from(dictionary);
    throw errors.INVALID_ARG_TYPE('options.dictionary', ['Buffer', 'TypedArray', 'DataView', 'ArrayBuffer'], dictionary);
  }

  function validateParams(params, maxParam, makeError) {
    if (params === undefined) return;
    if (typeof params !== 'object' || params === null) {
      throw errors.INVALID_ARG_TYPE('options.params', 'Object', params);
    }
    const keys = Object.keys(params);
    for (let i = 0; i < keys.length; i++) {
      const origKey = keys[i];
      const key = +origKey;
      if (Number.isNaN(key) || key < 0 || key > maxParam) {
        throw makeError(origKey);
      }
      const value = params[origKey];
      if (typeof value !== 'number' && typeof value !== 'boolean') {
        throw errors.INVALID_ARG_TYPE('options.params[key]', 'number', value);
      }
    }
  }

  // Brotli / Zstd parameter arrays (computed once, reused per init call).
  // Mirrors the pattern in lib/zlib.js.



  // Handle creation - bare native handles, no Transform/EventEmitter overhead.
  //
  // Each factory accepts a processCallback (called from the threadpool
  // completion path) and an onError handler.

  /**
   * Create a bare Zlib handle (gzip, gunzip, deflate, inflate).
   * @returns {{ handle: object, writeState: Uint32Array, chunkSize: number }}
   */
  function createZlibHandle(mode, options, processCallback, onError) {
    // Validate all options before creating the native handle to avoid
    // 'close before init' assertion if validation throws.
    const chunkSize = validateChunkSize(options);
    const windowBits = checkRangesOrGetDefault(
      options.windowBits,
      'options.windowBits',
      Z_MIN_WINDOWBITS,
      Z_MAX_WINDOWBITS,
      Z_DEFAULT_WINDOWBITS,
    );
    // Default compression level 4 (not Z_DEFAULT_COMPRESSION which maps to
    // level 6). Level 4 is ~1.5x faster with only ~5-10% worse compression
    // ratio - the sweet spot for streaming and HTTP content-encoding.
    const level = checkRangesOrGetDefault(options.level, 'options.level', Z_MIN_LEVEL, Z_MAX_LEVEL, 4);
    // memLevel 9 uses ~128KB more memory than 8 but provides faster hash
    // lookups during compression. Negligible memory cost for the speed gain.
    const memLevel = checkRangesOrGetDefault(options.memLevel, 'options.memLevel', Z_MIN_MEMLEVEL, Z_MAX_MEMLEVEL, 9);
    const strategy = checkRangesOrGetDefault(
      options.strategy,
      'options.strategy',
      Z_DEFAULT_STRATEGY,
      Z_FIXED,
      Z_DEFAULT_STRATEGY,
    );
    const dictionary = validateDictionary(options.dictionary);

    const handle = new NativeZlib(mode);
    const writeState = new Uint32Array(2);

    handle.onerror = onError;
    handle.init(windowBits, level, memLevel, strategy, writeState, processCallback, dictionary);

    return { __proto__: null, handle, writeState, chunkSize };
  }

  /**
   * Create a bare Brotli handle.
   * @returns {{ handle: object, writeState: Uint32Array, chunkSize: number }}
   */
  function createBrotliHandle(mode, options, processCallback, onError) {
    // Validate before creating native handle.
    const chunkSize = validateChunkSize(options);
    // Note: bun's NativeBrotli.init() does not take a dictionary parameter;
    // validate for parity but the dictionary is not passed to the engine.
    validateDictionary(options.dictionary);
    validateParams(options.params, kMaxBrotliParam, key => errors.BROTLI_INVALID_PARAM(key));

    const handle = new NativeBrotli(mode);
    const writeState = new Uint32Array(2);

    brotliInitParamsArray.fill(-1);
    // Streaming-appropriate defaults: quality 6 (not 11) and lgwin 20 (1MB,
    // not 4MB). Quality 11 is intended for offline/build-time compression
    // and allocates ~400MB of internal state. Quality 6 is ~10x faster with
    // only ~10-15% worse compression ratio - the standard for dynamic HTTP
    // content-encoding (nginx, Caddy, Cloudflare all use 4-6).
    if (mode === BROTLI_ENCODE) {
      brotliInitParamsArray[constants.BROTLI_PARAM_QUALITY] = 6;
      brotliInitParamsArray[constants.BROTLI_PARAM_LGWIN] = 20;
    }
    const params = options.params;
    if (params) {
      // User-supplied params override the defaults above.
      const keys = Object.keys(params);
      for (let i = 0; i < keys.length; i++) {
        const key = +keys[i];
        brotliInitParamsArray[key] = params[keys[i]];
      }
    }

    handle.onerror = onError;
    if (!handle.init(brotliInitParamsArray, writeState, processCallback)) {
      throw errors.ZLIB_INITIALIZATION_FAILED();
    }

    return { __proto__: null, handle, writeState, chunkSize };
  }

  /**
   * Create a bare Zstd handle.
   * @returns {{ handle: object, writeState: Uint32Array, chunkSize: number }}
   */
  function createZstdHandle(mode, options, processCallback, onError) {
    const isCompress = mode === ZSTD_COMPRESS;

    // Validate before creating native handle.
    const chunkSize = validateChunkSize(options);
    // Note: bun's NativeZstd.init() does not take a dictionary parameter;
    // validate for parity but the dictionary is not passed to the engine.
    validateDictionary(options.dictionary);
    const maxParam = isCompress ? kMaxZstdCParam : kMaxZstdDParam;
    validateParams(options.params, maxParam, key => errors.ZSTD_INVALID_PARAM(key));

    const pledgedSrcSize = options.pledgedSrcSize;
    if (pledgedSrcSize !== undefined) {
      if (typeof pledgedSrcSize !== 'number' || Number.isNaN(pledgedSrcSize)) {
        throw errors.INVALID_ARG_TYPE('options.pledgedSrcSize', 'number', pledgedSrcSize);
      }
      if (pledgedSrcSize < 0) {
        throw errors.OUT_OF_RANGE('options.pledgedSrcSize', '>= 0', pledgedSrcSize);
      }
    }

    const handle = new NativeZstd(mode);
    const writeState = new Uint32Array(2);

    const initArray = isCompress ? zstdInitCParamsArray : zstdInitDParamsArray;
    initArray.fill(-1);
    const params = options.params;
    if (params) {
      const keys = Object.keys(params);
      for (let i = 0; i < keys.length; i++) {
        const key = +keys[i];
        initArray[key] = params[keys[i]];
      }
    }

    handle.onerror = onError;
    handle.init(initArray, pledgedSrcSize, writeState, processCallback);

    return { __proto__: null, handle, writeState, chunkSize };
  }

  // Core: makeZlibTransform
  //
  // Uses async handle.write() so compression runs on the threadpool.
  // The generator manually iterates the source with pre-reading: the next
  // upstream read+transform is started before awaiting the current compression,
  // so I/O and upstream work overlap with threadpool compression.
  function makeZlibTransform(createHandleFn, processFlag, finishFlag) {
    return {
      __proto__: null,
      transform: async function* (source, options) {
        const { signal } = options;

        // Fail fast if already aborted - don't allocate a native handle.
        signal?.throwIfAborted();

        // ---- Per-invocation state shared with the write callback ----
        let outBuf;
        let outOffset = 0;
        let chunkSize;
        let pending = [];
        let pendingBytes = 0;

        // Current write operation state (read by the callback for looping).
        let resolveWrite, rejectWrite;
        let writeInput, writeFlush;
        let writeInOff, writeAvailIn, writeAvailOutBefore;

        // processCallback: called from the threadpool completion path when
        // compression completes. Collects output, loops if the engine
        // has more output to produce (availOut === 0), then resolves the
        // promise when all output for this input chunk is collected.
        function onWriteComplete() {
          const availOut = writeState[0];
          const availInAfter = writeState[1];
          const have = writeAvailOutBefore - availOut;
          const bufferExhausted = availOut === 0 || outOffset + have >= chunkSize;

          if (have > 0) {
            if (bufferExhausted && outOffset === 0) {
              // Entire buffer filled from start - yield directly, no copy.
              pending.push(outBuf);
            } else if (bufferExhausted) {
              // Tail of buffer filled and buffer is being replaced -
              // subarray is safe since outBuf reference is overwritten below.
              pending.push(outBuf.subarray(outOffset, outOffset + have));
            } else {
              // Partial fill, buffer will be reused - must copy.
              pending.push(Uint8ArraySlice.call(outBuf, outOffset, outOffset + have));
            }
            pendingBytes += have;
            outOffset += have;
          }

          // Reallocate output buffer if exhausted.
          if (bufferExhausted) {
            outBuf = Buffer.allocUnsafe(chunkSize);
            outOffset = 0;
          }

          if (availOut === 0) {
            // Engine has more output - but if aborted, don't loop.
            if (!resolveWrite) return;

            const consumed = writeAvailIn - availInAfter;
            writeInOff += consumed;
            writeAvailIn = availInAfter;
            writeAvailOutBefore = chunkSize - outOffset;

            handle.write(writeFlush, writeInput, writeInOff, writeAvailIn, outBuf, outOffset, writeAvailOutBefore);
            return; // Will call onWriteComplete again.
          }

          // All input consumed and output collected.
          handle.buffer = null;
          const resolve = resolveWrite;
          resolveWrite = undefined;
          rejectWrite = undefined;
          if (resolve) resolve();
        }

        // onError: called by the engine when it encounters an error.
        // Fires instead of onWriteComplete - reject the promise.
        function onError(message, errno, code) {
          const error = genericNodeError(message, { __proto__: null, errno, code });
          error.errno = errno;
          error.code = code;
          const reject = rejectWrite;
          resolveWrite = undefined;
          rejectWrite = undefined;
          if (reject) reject(error);
        }

        // ---- Create the handle with our callbacks ----
        const result = createHandleFn(onWriteComplete, onError);
        const handle = result.handle;
        const writeState = result.writeState;
        chunkSize = result.chunkSize;
        outBuf = Buffer.allocUnsafe(chunkSize);

        // Abort handler: reject any in-flight threadpool operation so the
        // generator doesn't block waiting for compression to finish.
        const onAbort = () => {
          const reject = rejectWrite;
          resolveWrite = undefined;
          rejectWrite = undefined;
          if (reject) {
            reject(signal.reason ?? errors.ABORT());
          }
        };
        signal.addEventListener('abort', onAbort, { __proto__: null, once: true });

        // Dispatch input to the threadpool and return a promise.
        function processInputAsync(input, flushFlag) {
          const { promise, resolve, reject } = Promise.withResolvers();
          resolveWrite = resolve;
          rejectWrite = reject;
          writeInput = input;
          writeFlush = flushFlag;
          writeInOff = 0;
          writeAvailIn = input.byteLength;
          writeAvailOutBefore = chunkSize - outOffset;

          // Keep input alive while the threadpool references it.
          handle.buffer = input;

          handle.write(flushFlag, input, 0, writeAvailIn, outBuf, outOffset, writeAvailOutBefore);
          return promise;
        }

        function drainBatch() {
          if (pendingBytes <= BATCH_HWM) {
            // Swap instead of splice - avoids copying the array.
            const batch = pending;
            pending = [];
            pendingBytes = 0;
            return batch;
          }
          const batch = [];
          let batchBytes = 0;
          while (pending.length > 0 && batchBytes < BATCH_HWM) {
            const buf = pending.shift();
            batch.push(buf);
            const len = buf.byteLength;
            batchBytes += len;
            pendingBytes -= len;
          }
          return batch;
        }

        let finalized = false;

        const iter = source[Symbol.asyncIterator]();
        try {
          // Manually iterate the source so we can pre-read: calling
          // iter.next() starts the upstream read + transform
          // before we await the current compression on the threadpool.
          let nextResult = iter.next();

          while (true) {
            const { value: chunks, done } = await nextResult;
            if (done) break;

            signal?.throwIfAborted();

            if (chunks === null) {
              // Flush signal - finalize the engine.
              if (!finalized) {
                finalized = true;
                await processInputAsync(kEmpty, finishFlag);
                while (pending.length > 0) {
                  yield drainBatch();
                }
              }
              nextResult = iter.next();
              continue;
            }

            // Pre-read: start upstream I/O + transform for the NEXT batch
            // while we compress the current batch on the threadpool.
            nextResult = iter.next();

            for (let i = 0; i < chunks.length; i++) {
              await processInputAsync(chunks[i], processFlag);
            }

            if (pendingBytes >= BATCH_HWM) {
              while (pending.length > 0 && pendingBytes >= BATCH_HWM) {
                yield drainBatch();
              }
            }
            if (pending.length > 0) {
              yield drainBatch();
            }
          }

          // Source ended - finalize if not already done by a null signal.
          if (!finalized && !signal.aborted) {
            finalized = true;
            await processInputAsync(kEmpty, finishFlag);
            while (pending.length > 0) {
              yield drainBatch();
            }
          }
        } finally {
          signal.removeEventListener('abort', onAbort);
          handle.close();
          // Close the upstream iterator so its finally blocks run promptly
          // rather than waiting for GC.
          try {
            await iter.return?.();
          } catch {
            /* Intentional no-op. */
          }
        }
      },
    };
  }

  // Core: makeZlibTransformSync
  //
  // Synchronous counterpart to makeZlibTransform. Uses handle.writeSync()
  // which runs compression directly on the main thread (no threadpool).
  // Returns a stateful sync transform (generator function).
  function makeZlibTransformSync(createHandleFn, processFlag, finishFlag) {
    return {
      __proto__: null,
      transform: function* (source) {
        // The processCallback is never called in sync mode, but handle.init()
        // requires it. Pass a no-op.
        let error = null;
        function onError(message, errno, code) {
          error = genericNodeError(message, { __proto__: null, errno, code });
          error.errno = errno;
          error.code = code;
        }

        const result = createHandleFn(() => {}, onError);
        const handle = result.handle;
        const writeState = result.writeState;
        const chunkSize = result.chunkSize;
        let outBuf = Buffer.allocUnsafe(chunkSize);
        let outOffset = 0;
        let pending = [];
        let pendingBytes = 0;

        function processSyncInput(input, flushFlag) {
          let inOff = 0;
          let availIn = input.byteLength;
          let availOutBefore = chunkSize - outOffset;

          handle.writeSync(flushFlag, input, inOff, availIn, outBuf, outOffset, availOutBefore);
          if (error) throw error;

          while (true) {
            const availOut = writeState[0];
            const availInAfter = writeState[1];
            const have = availOutBefore - availOut;
            const bufferExhausted = availOut === 0 || outOffset + have >= chunkSize;

            if (have > 0) {
              if (bufferExhausted && outOffset === 0) {
                // Entire buffer filled - yield directly, no copy.
                pending.push(outBuf);
              } else if (bufferExhausted) {
                // Tail filled, buffer being replaced - subarray is safe.
                pending.push(outBuf.subarray(outOffset, outOffset + have));
              } else {
                // Partial fill, buffer reused - must copy.
                pending.push(Uint8ArraySlice.call(outBuf, outOffset, outOffset + have));
              }
              pendingBytes += have;
              outOffset += have;
            }

            if (bufferExhausted) {
              outBuf = Buffer.allocUnsafe(chunkSize);
              outOffset = 0;
            }

            if (availOut === 0) {
              // Engine has more output - loop.
              const consumed = availIn - availInAfter;
              inOff += consumed;
              availIn = availInAfter;
              availOutBefore = chunkSize - outOffset;

              handle.writeSync(flushFlag, input, inOff, availIn, outBuf, outOffset, availOutBefore);
              if (error) throw error;
              continue;
            }

            // All input consumed.
            break;
          }
        }

        function drainBatch() {
          if (pendingBytes <= BATCH_HWM) {
            const batch = pending;
            pending = [];
            pendingBytes = 0;
            return batch;
          }
          const batch = [];
          let batchBytes = 0;
          while (pending.length > 0 && batchBytes < BATCH_HWM) {
            const buf = pending.shift();
            const len = buf.byteLength;
            batch.push(buf);
            batchBytes += len;
            pendingBytes -= len;
          }
          return batch;
        }

        try {
          for (const batch of source) {
            if (batch === null) {
              // Flush signal - finalize the engine.
              processSyncInput(Buffer.alloc(0), finishFlag);
              while (pending.length > 0) {
                yield drainBatch();
              }
              continue;
            }

            for (let i = 0; i < batch.length; i++) {
              processSyncInput(batch[i], processFlag);
            }

            if (pendingBytes >= BATCH_HWM) {
              while (pending.length > 0 && pendingBytes >= BATCH_HWM) {
                yield drainBatch();
              }
            }
            if (pending.length > 0) {
              yield drainBatch();
            }
          }
        } finally {
          handle.close();
        }
      },
    };
  }

  // Async compression factories

  const kNullPrototype = { __proto__: null };

  function compressGzip(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform((cb, onErr) => createZlibHandle(GZIP, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function compressDeflate(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform((cb, onErr) => createZlibHandle(DEFLATE, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function compressBrotli(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform(
      (cb, onErr) => createBrotliHandle(BROTLI_ENCODE, options, cb, onErr),
      BROTLI_OPERATION_PROCESS,
      BROTLI_OPERATION_FINISH,
    );
  }

  function compressZstd(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform(
      (cb, onErr) => createZstdHandle(ZSTD_COMPRESS, options, cb, onErr),
      ZSTD_e_continue,
      ZSTD_e_end,
    );
  }

  // Decompression factories

  function decompressGzip(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform((cb, onErr) => createZlibHandle(GUNZIP, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function decompressDeflate(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform((cb, onErr) => createZlibHandle(INFLATE, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function decompressBrotli(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform(
      (cb, onErr) => createBrotliHandle(BROTLI_DECODE, options, cb, onErr),
      BROTLI_OPERATION_PROCESS,
      BROTLI_OPERATION_FINISH,
    );
  }

  function decompressZstd(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransform(
      (cb, onErr) => createZstdHandle(ZSTD_DECOMPRESS, options, cb, onErr),
      ZSTD_e_continue,
      ZSTD_e_end,
    );
  }

  // Sync compression factories

  function compressGzipSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync((cb, onErr) => createZlibHandle(GZIP, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function compressDeflateSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync((cb, onErr) => createZlibHandle(DEFLATE, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function compressBrotliSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync(
      (cb, onErr) => createBrotliHandle(BROTLI_ENCODE, options, cb, onErr),
      BROTLI_OPERATION_PROCESS,
      BROTLI_OPERATION_FINISH,
    );
  }

  function compressZstdSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync(
      (cb, onErr) => createZstdHandle(ZSTD_COMPRESS, options, cb, onErr),
      ZSTD_e_continue,
      ZSTD_e_end,
    );
  }

  // Sync decompression factories

  function decompressGzipSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync((cb, onErr) => createZlibHandle(GUNZIP, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function decompressDeflateSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync((cb, onErr) => createZlibHandle(INFLATE, options, cb, onErr), Z_NO_FLUSH, Z_FINISH);
  }

  function decompressBrotliSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync(
      (cb, onErr) => createBrotliHandle(BROTLI_DECODE, options, cb, onErr),
      BROTLI_OPERATION_PROCESS,
      BROTLI_OPERATION_FINISH,
    );
  }

  function decompressZstdSync(options = kNullPrototype) {
    validateObject(options, 'options');
    return makeZlibTransformSync(
      (cb, onErr) => createZstdHandle(ZSTD_DECOMPRESS, options, cb, onErr),
      ZSTD_e_continue,
      ZSTD_e_end,
    );
  }


  const iter = {
    compressGzip, compressDeflate, compressBrotli, compressZstd,
    compressGzipSync, compressDeflateSync, compressBrotliSync, compressZstdSync,
    decompressGzip, decompressDeflate, decompressBrotli, decompressZstd,
    decompressGzipSync, decompressDeflateSync, decompressBrotliSync, decompressZstdSync,
  };

  // ---- One engine, driven to completion, for Bun's functions and web streams ----

  class Engine {
    #handle;
    #state = new Uint32Array(2);
    #chunkSize;
    failure = null;
    constructor(mode, chunkSize, { level = Z_DEFAULT_COMPRESSION, windowBits = Z_DEFAULT_WINDOWBITS } = {}) {
      this.#chunkSize = chunkSize;
      const idle = () => {};
      if (mode === BROTLI_ENCODE || mode === BROTLI_DECODE) {
        this.#handle = new NativeBrotli(mode);
        if (!this.#handle.init(new Uint32Array(0), this.#state, idle)) throw errors.ZLIB_INITIALIZATION_FAILED();
      }
      else if (mode === ZSTD_COMPRESS || mode === ZSTD_DECOMPRESS) {
        const params = new Uint32Array(constants.ZSTD_c_compressionLevel + 1).fill(-1);
        if (mode === ZSTD_COMPRESS && level > 0) params[constants.ZSTD_c_compressionLevel] = level;
        this.#handle = new NativeZstd(mode);
        this.#handle.init(params, undefined, this.#state, idle);
      }
      else {
        this.#handle = new NativeZlib(mode);
        this.#handle.init(windowBits, level, Z_DEFAULT_MEMLEVEL, Z_DEFAULT_STRATEGY, this.#state, idle);
      }
      this.#handle.onerror = (message, errno, code) => {
        this.failure = genericNodeError(message, { errno, code });
      };
    }
    // Passes each piece of output to `emit` and returns the input left over.
    // Stops at a failure, which stays in `failure`.
    run(input, flush, emit) {
      let offset = 0;
      for (;;) {
        const output = new Uint8Array(this.#chunkSize);
        const before = input.byteLength - offset;
        this.#handle.writeSync(flush, input, offset, before, output, 0, output.length);
        const room = this.#state[0];
        offset += before - this.#state[1];
        if (room < output.length) emit(room === 0 ? output : output.subarray(0, output.length - room));
        if (this.failure || room > 0) return input.byteLength - offset;
      }
    }
    get pending() {
      return this.#handle.pending;
    }
    close() {
      this.#handle.close();
    }
  }

  // ---- Bun.gzipSync and its relatives ----

  const invalid = message => coded(TypeError, 'ERR_INVALID_ARG_TYPE', message);
  function bytesFor(data) {
    if (typeof data === 'string') return Buffer.from(data);
    if (isArrayBufferView(data)) return uint8(data);
    if (isAnyArrayBuffer(data)) return new Uint8Array(data);
    throw invalid('data must be a string, ArrayBuffer or ArrayBufferView');
  }
  function optionsFor(options) {
    if (options === undefined) return {};
    if (options === null || typeof options !== 'object' && typeof options !== 'function')
      throw invalid('ZlibCompressionOptions must be an object');
    const { library } = options;
    if (library) {
      if (typeof library !== 'string') throw invalid('ZlibCompressionOptions.library must be a string');
      if (library !== 'zlib' && library !== 'libdeflate') throw invalid("Expected library to be one of 'zlib' or 'libdeflate'");
    }
    const level = options.level === undefined ? undefined : options.level | 0;
    if (library === 'libdeflate' && level !== undefined && (level < 0 || level > 12))
      throw invalid('Compression level must be between 0 and 12 for libdeflate');
    const windowBits = options.windowBits === undefined ? undefined : options.windowBits | 0;
    return { level, windowBits, libdeflate: library === 'libdeflate' };
  }
  function join(parts, length) {
    if (parts.length === 1) return parts[0].byteLength === parts[0].buffer.byteLength ? parts[0] : parts[0].slice();
    const all = new Uint8Array(length);
    let offset = 0;
    for (const part of parts) {
      all.set(part, offset);
      offset += part.length;
    }
    return all;
  }
  // Output space that rarely needs a second piece.
  const roomFor = length => Math.min(Math.max(length + (length >> 3) + 64, 4096), 1 << 26);
  function collect(engine, input, flush) {
    const parts = [];
    let length = 0;
    try {
      engine.run(input, flush, part => {
        length += part.length;
        parts.push(part);
      });
      return { bytes: join(parts, length), failure: engine.failure, pending: engine.pending };
    }
    finally {
      engine.close();
    }
  }
  function open(...args) {
    try { return new Engine(...args); }
    catch { throw new Error('Zlib error: Invalid argument'); }
  }
  function compressWith(mode) {
    return (data, options) => {
      const input = bytesFor(data);
      let { level = 6 } = optionsFor(options);
      const { libdeflate } = optionsFor(options);
      // libdeflate's levels 10 to 12 search harder than zlib's hardest.
      if (libdeflate) level = Math.min(level, 9);
      return collect(open(mode, roomFor(input.length), { level }), input, Z_FINISH).bytes;
    };
  }
  function decompressWith(mode, defaultBits) {
    return (data, options) => {
      const input = bytesFor(data);
      const { windowBits = defaultBits, libdeflate } = optionsFor(options);
      // INFLATERAW negates its window, which leaves zlib the exact bits asked for.
      const { bytes, failure } = collect(open(INFLATERAW, roomFor(input.length * 4), { windowBits: -windowBits }), input, Z_FINISH);
      if (!failure) return bytes;
      if (libdeflate) throw new Error('libdeflate returned an error: bad data');
      throw new Error(failure.code === 'Z_BUF_ERROR' ? 'Zlib returned an error' : failure.message);
    };
  }
  function zstdArguments(data, options, compress) {
    const input = bytesFor(data);
    if (options !== undefined && (options === null || typeof options !== 'object' && typeof options !== 'function'))
      throw invalid('Expected options to be an object');
    if (!compress || !options || options.level === undefined) return { input, level: constants.ZSTD_CLEVEL_DEFAULT };
    const level = options.level | 0;
    if (level < 1 || level > 22) throw invalid('Compression level must be between 1 and 22');
    return { input, level };
  }
  function zstdRun(mode, { input, level }) {
    const size = mode === ZSTD_COMPRESS ? input.length : input.length * 4;
    const { bytes, failure, pending } = collect(new Engine(mode, roomFor(size), { level }), input, ZSTD_e_end);
    if (failure || mode === ZSTD_DECOMPRESS && pending && input.length > 0) {
      throw coded(Error, 'ERR_ZSTD', mode === ZSTD_COMPRESS ? failure.message : 'Decompression failed: InvalidZstdData');
    }
    return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  }
  function zstdLater(mode, data, options) {
    const { input, level } = zstdArguments(data, options, mode === ZSTD_COMPRESS);
    const copy = input.slice();
    return new Promise((resolve, reject) => {
      setImmediate(() => {
        try { resolve(zstdRun(mode, { input: copy, level })); }
        catch (error) { reject(error); }
      });
    });
  }
  const gzipSync = compressWith(GZIP);
  const deflateSync = compressWith(DEFLATERAW);
  const gunzipSync = decompressWith(GUNZIP, 31);
  const inflateSync = decompressWith(INFLATERAW, -15);
  const bun = {
    gzipSync(data, options) { return gzipSync(data, options); },
    gunzipSync(data, options) { return gunzipSync(data, options); },
    deflateSync(data, options) { return deflateSync(data, options); },
    inflateSync(data, options) { return inflateSync(data, options); },
    zstdCompressSync(data, options) { return zstdRun(ZSTD_COMPRESS, zstdArguments(data, options, true)); },
    zstdDecompressSync(data, options) { return zstdRun(ZSTD_DECOMPRESS, zstdArguments(data, options, false)); },
    zstdCompress(data, options) { return zstdLater(ZSTD_COMPRESS, data, options); },
    zstdDecompress(data, options) { return zstdLater(ZSTD_DECOMPRESS, data, options); },
  };
  for (const name of ObjectKeys(bun)) ObjectDefineProperty(bun[name], 'length', { value: 1, configurable: true });

  // ---- CompressionStream and DecompressionStream ----

  const FORMATS = {
    __proto__: null,
    'deflate': { modes: [DEFLATE, INFLATE], flush: [Z_NO_FLUSH, Z_FINISH], failed: 'inflate failed' },
    'deflate-raw': { modes: [DEFLATERAW, INFLATERAW], flush: [Z_NO_FLUSH, Z_FINISH], failed: 'inflate failed' },
    'gzip': { modes: [GZIP, GUNZIP], flush: [Z_NO_FLUSH, Z_FINISH], failed: 'inflate failed' },
    'brotli': { modes: [BROTLI_ENCODE, BROTLI_DECODE], flush: [BROTLI_OPERATION_PROCESS, BROTLI_OPERATION_FINISH], failed: 'brotli decode failed' },
    'zstd': { modes: [ZSTD_COMPRESS, ZSTD_DECOMPRESS], flush: [ZSTD_e_continue, ZSTD_e_end], failed: 'zstd decode failed' },
  };
  const trailingJunk = () => coded(TypeError, 'ERR_TRAILING_JUNK_AFTER_STREAM_END', 'Trailing junk found after the end of the compressed stream');

  function chunkBytes(chunk) {
    if (chunk === null) throw coded(TypeError, 'ERR_STREAM_NULL_VALUES', 'May not write null values to stream');
    if (typeof chunk === 'string') return Buffer.from(chunk);
    const buffer = isArrayBufferView(chunk) ? chunk.buffer : chunk;
    if (!isAnyArrayBuffer(buffer) || isSharedArrayBuffer(buffer))
      throw coded(TypeError, 'ERR_INVALID_ARG_TYPE', `The "chunk" argument must be of type BufferSource. ${received(chunk)}`);
    return buffer === chunk ? new Uint8Array(chunk) : uint8(chunk);
  }
  function compressionPair(format, decompress) {
    const settings = typeof format === 'string' ? FORMATS[format] : undefined;
    if (!settings) {
      throw coded(TypeError, 'ERR_INVALID_ARG_VALUE',
        `The argument 'format' must be one of: ${ObjectKeys(FORMATS).join(', ')}. Received ${typeof format === 'string' ? `'${format}'` : String(format)}`);
    }
    const [process, finish] = settings.flush;
    const engine = new Engine(settings.modes[decompress ? 1 : 0], Z_DEFAULT_CHUNK);
    // `ended`: a whole compressed stream has been read.
    let ended = false;
    let begun = false;
    function check(leftover) {
      const { failure } = engine;
      if (failure) {
        if (format === 'zstd' && ended) throw trailingJunk();
        if (failure.code === 'Z_BUF_ERROR') throw new TypeError('unexpected end of file');
        const error = new TypeError(settings.failed);
        if (format === 'brotli') error.code = failure.code;
        throw error;
      }
      if (leftover > 0) throw format === 'gzip' ? new TypeError(settings.failed) : trailingJunk();
    }
    function run(input, flush, controller) {
      let rest = input;
      do {
        const before = rest.byteLength;
        const leftover = engine.run(rest, flush, part => controller.enqueue(part));
        // zstd stops at the end of each frame, and another may follow.
        if (!decompress || format !== 'zstd' || engine.failure) return check(leftover);
        ended = !engine.pending;
        if (leftover === before) return check(leftover);
        rest = rest.subarray(before - leftover);
      } while (rest.byteLength > 0);
    }
    return new globalThis.TransformStream({
      transform(chunk, controller) {
        const input = chunkBytes(chunk);
        if (input.byteLength === 0) return;
        begun = true;
        run(input, process, controller);
      },
      flush(controller) {
        try {
          if (decompress && (!begun || format === 'zstd' && !ended)) throw new TypeError('unexpected end of file');
          if (!decompress || format !== 'zstd') run(new Uint8Array(0), finish, controller);
        }
        finally {
          engine.close();
        }
      },
    });
  }
  const pairs = new WeakMap();
  function compressionClass(name, decompress) {
    function construct(format) {
      if (new.target === undefined)
        throw coded(TypeError, 'ERR_ILLEGAL_CONSTRUCTOR', `Use \`new ${name}(...)\` instead of \`${name}(...)\``);
      pairs.set(this, compressionPair(format, decompress));
    }
    ObjectDefineProperty(construct, 'name', { value: name, configurable: true });
    for (const side of ['readable', 'writable']) {
      const { get } = Object.getOwnPropertyDescriptor({
        get [side]() {
          const pair = pairs.get(this);
          if (!pair || !(this instanceof construct))
            throw coded(TypeError, 'ERR_INVALID_THIS', `Value of "this" must be of type ${name}`);
          return pair[side];
        },
      }, side);
      ObjectDefineProperty(construct.prototype, side, { get, enumerable: true, configurable: true });
    }
    ObjectDefineProperty(construct.prototype, Symbol.toStringTag, { value: name, configurable: true });
    ObjectDefineProperty(construct, 'prototype', { writable: false });
    return construct;
  }

  return {
    zlib,
    iter,
    bun,
    CompressionStream: compressionClass('CompressionStream', false),
    DecompressionStream: compressionClass('DecompressionStream', true),
  };
};
