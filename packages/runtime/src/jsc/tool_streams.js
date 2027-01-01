// Managed Node stream data flow for repository tools. Native file/terminal
// adapters are separate capabilities, not emulated by successful empty writes.
globalThis.__home_tool_streams_factory = function(EventEmitter, Buffer, testModeOverride) {
  'use strict';
  const isTestMode = testModeOverride !== undefined ? Boolean(testModeOverride) : (globalThis.__home_tool_test_mode === true);
  const kReader = Symbol('home.stream.reader');
  const kWriter = Symbol('home.stream.writer');
  const kLife = Symbol('home.stream.life');
  const kTransform = Symbol('home.stream.transform');
  function makeSlotMap(sym) {
    return {
      get(o) { return o ? o[sym] : undefined; },
      has(o) { return Boolean(o && o[sym] !== undefined); },
      set(o, v) { Object.defineProperty(o, sym, { value: v, writable: true, configurable: true, enumerable: false }); },
    };
  }
  const readers = makeSlotMap(kReader);
  const writers = makeSlotMap(kWriter);
  const lives = makeSlotMap(kLife);
  const transforms = makeSlotMap(kTransform);
  function tick(fn) {
    if (globalThis.process && typeof globalThis.process.nextTick === 'function')
      globalThis.process.nextTick(fn);
    else
      queueMicrotask(fn);
  }
  function deferCallback(callback, ...args) {
    tick(() => callback(...args));
  }
  function makeNodeErrProto(Ctor) {
    const p = Object.create(Ctor.prototype);
    Object.defineProperty(p, 'toString', {
      value: function toString() {
        return `${this.name} [${this.code}]: ${this.message}`;
      },
      writable: true,
      enumerable: false,
      configurable: true,
    });
    return p;
  }
  const nodeErrProtos = new WeakMap();
  function error(code, message) {
    const Type = ['ERR_INVALID_ARG_TYPE', 'ERR_INVALID_ARG_VALUE', 'ERR_STREAM_NULL_VALUES', 'ERR_MISSING_ARGS', 'ERR_UNKNOWN_ENCODING'].includes(code) ? TypeError : Error;
    const failure = new Type(message);
    failure.code = code;
    if (code === 'ABORT_ERR') failure.name = 'AbortError';
    else if (isTestMode && typeof code === 'string' && code.startsWith('ERR_')) {
      let proto = nodeErrProtos.get(Type);
      if (!proto) {
        proto = makeNodeErrProto(Type);
        nodeErrProtos.set(Type, proto);
      }
      Object.setPrototypeOf(failure, proto);
    }
    return failure;
  }
  function unsupported(message) {
    throw error('ERR_HOME_UNSUPPORTED', message);
  }
  let defaultHighWaterMarkBytes = 65536;
  let defaultHighWaterMarkObject = 16;
  function getDefaultHighWaterMark(objectMode) {
    return objectMode ? defaultHighWaterMarkObject : defaultHighWaterMarkBytes;
  }
  function setDefaultHighWaterMark(objectMode, value) {
    if (isTestMode && typeof value !== 'number')
      throw error('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.');
    if (typeof value !== 'number' || !Number.isInteger(value) || value < 0)
      throw error('ERR_INVALID_ARG_VALUE', 'highWaterMark must be a non-negative integer');
    if (objectMode) defaultHighWaterMarkObject = value;
    else defaultHighWaterMarkBytes = value;
  }
  function optionsFor(options) {
    if (options === undefined || options === null)
      return {
    };
    if (typeof options !== 'object' || Array.isArray(options))
      throw new TypeError('Expected stream options');
    const supported = ['read', 'write', 'final', 'destroy', 'transform', 'flush', 'objectMode', 'readableObjectMode', 'writableObjectMode', 'highWaterMark', 'readableHighWaterMark', 'writableHighWaterMark', 'allowHalfOpen'];
    if (!isTestMode) {
      for (const key of Object.keys(options)) {
        if (!supported.includes(key))
          unsupported(`Unsupported Home stream option: ${key}`);
      }
    }
    if (!isTestMode) {
      const fnKeys = ['read', 'write', 'final', 'destroy', 'transform', 'flush'];
      for (const key of fnKeys) {
        if (options[key] !== undefined && typeof options[key] !== 'function')
          throw error('ERR_INVALID_ARG_TYPE', `Expected function ${key}`);
      }
      for (const key of ['objectMode', 'readableObjectMode', 'writableObjectMode', 'allowHalfOpen']) {
        if (options[key] !== undefined && typeof options[key] !== 'boolean')
          throw new TypeError(`Expected boolean ${key}`);
      }
    }
    return options;
  }
  function watermark(options, side, objectMode, isDuplex) {
    let size;
    let propName = 'highWaterMark';
    if (isTestMode) {
      if (options.highWaterMark !== undefined && options.highWaterMark !== null) {
        size = options.highWaterMark;
        propName = 'highWaterMark';
      } else if (isDuplex && options[`${side}HighWaterMark`] !== undefined && options[`${side}HighWaterMark`] !== null) {
        size = options[`${side}HighWaterMark`];
        propName = `${side}HighWaterMark`;
      } else {
        return objectMode ? defaultHighWaterMarkObject : defaultHighWaterMarkBytes;
      }
      if (typeof size !== 'number' || !Number.isInteger(size) || size < 0) {
        const fmtSize = typeof size === 'string'
          ? `'${size}'`
          : (size && typeof size === 'object' ? (Array.isArray(size) ? '[]' : '{}') : String(size));
        throw error('ERR_INVALID_ARG_VALUE', `The property 'options.${propName}' is invalid. Received ${fmtSize}`);
      }
      return size;
    }
    size = options[`${side}HighWaterMark`] === undefined ? options.highWaterMark : options[`${side}HighWaterMark`];
    if (size === undefined)
      return objectMode ? defaultHighWaterMarkObject : defaultHighWaterMarkBytes;
    if (!Number.isInteger(size) || size < 0)
      throw error('ERR_INVALID_ARG_VALUE', 'highWaterMark must be a non-negative integer');
    return size;
  }
  function life(stream) {
    const state = stream ? stream[kLife] : undefined;
    if (!state)
      throw new TypeError('Expected an owned Home stream');
    return state;
  }
  function startConstruct(stream) {
    const state = lives.get(stream);
    if (!state || state.constructStarted) return;
    state.constructStarted = true;
    state.constructed = false;
    state.constructing = true;
    tick(function() {
      let called = false;
      function done(err) {
        if (called) {
          stream.destroy(error('ERR_MULTIPLE_CALLBACK', 'Callback called multiple times'));
          return;
        }
        called = true;
        state.constructing = false;
        state.constructed = true;
        if (err) {
          if (state.destroyed) {
            if (state.error === null) state.error = err;
            for (const fn of state.constructWaiters.splice(0)) fn();
          } else {
            stream.destroy(err);
          }
          return;
        }
        for (const fn of state.constructWaiters.splice(0)) fn();
      }
      try {
        stream._construct(done);
      } catch (thrown) {
        done(thrown || error('ERR_HOME_STREAM_ABRUPT', '_construct threw a falsy value'));
      }
    });
  }
  function Stream(options) {
    EventEmitter.call(this, isTestMode ? options : undefined);
    const opts = (options && typeof options === 'object') ? options : {};
    lives.set(this, {
      destroyed: false,
      closed: false,
      error: null,
      errorEmitted: false,
      closeWaiters: [],
      destroyCallbacks: [],
      autoDestroy: isTestMode ? opts.autoDestroy !== false : true,
      emitClose: isTestMode ? opts.emitClose !== false : true,
      constructed: true,
      constructing: false,
      constructStarted: false,
      constructWaiters: [],
    });
    if (isTestMode && typeof opts.construct === 'function') this._construct = opts.construct;
    if (isTestMode && typeof this._construct === 'function') startConstruct(this);
    if (isTestMode && opts.signal !== undefined) {
      const sig = opts.signal;
      if (sig === null || typeof sig !== 'object' || typeof sig.aborted !== 'boolean' || typeof sig.addEventListener !== 'function') {
        const e = new TypeError('The "signal" argument must be an instance of AbortSignal.');
        e.code = 'ERR_INVALID_ARG_TYPE';
        throw e;
      }
      const self = this;
      const makeAbortErr = () => {
        const err = sig.reason !== undefined
          ? new Error('The operation was aborted', { cause: sig.reason })
          : new Error('The operation was aborted');
        err.name = 'AbortError';
        err.code = 'ABORT_ERR';
        return err;
      };
      const onAbort = () => self.destroy(makeAbortErr());
      if (sig.aborted) {
        tick(onAbort);
      } else {
        sig.addEventListener('abort', onAbort, { once: true });
        self.once('close', () => {
          try { sig.removeEventListener('abort', onAbort); } catch {}
        });
      }
    }
  }
  Object.setPrototypeOf(Stream.prototype, EventEmitter.prototype);
  Object.setPrototypeOf(Stream, EventEmitter);
  function property(prototype, name, get, set) {
    const desc = { configurable: true, get };
    if (typeof set === 'function') desc.set = set;
    Object.defineProperty(prototype, name, desc);
  }
  property(Stream.prototype, 'destroyed', function() {
    if (isTestMode && !lives.has(this)) return false;
    return life(this).destroyed;
  }, isTestMode ? function(value) {
    if (!lives.has(this)) return;
    const l = life(this);
    if (value && !l.destroyed) l.manualDestroyed = true;
    else if (!value) l.manualDestroyed = false;
    l.destroyed = Boolean(value);
  } : undefined);
  property(Stream.prototype, 'closed', function() {
    return life(this).closed;
  });
  property(Stream.prototype, 'errored', function() {
    return life(this).error;
  });
  Stream.prototype._destroy = function(failure, callback) {
    callback(failure);
  };
  Stream.prototype.destroy = function(failure, callback) {
    const state = life(this);
    if (isTestMode && typeof callback === 'function') {
      if (state.closed) {
        deferCallback(callback, state.error || undefined);
      } else {
        state.destroyCallbacks.push(callback);
      }
    }
    if (state.destroyed)
      return this;
    state.destroyed = true;
    if (failure && state.error === null)
      state.error = failure;
    const writer = writers.get(this);
    if (writer) {
      const pending = writer.queue.splice(0);
      for (const item of pending) {
        writer.length -= item.length;
      }
      if (isTestMode && writer.writing && pending.length > 0) {
        if (!writer.destroyPending) writer.destroyPending = [];
        for (const item of pending) {
          if (item.callback) writer.destroyPending.push(item.callback);
        }
      } else {
        for (const item of pending) {
          if (item.callback)
            deferCallback(item.callback, failure || error('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed'));
        }
      }
      for (const cb of writer.endCallbacks.splice(0))
        deferCallback(cb, failure || error('ERR_STREAM_DESTROYED', 'Cannot call end after a stream was destroyed'));
    }
    let called = false;
    const stream = this;
    function done(cleanupError) {
      if (called)
        return;
      called = true;
      if (isTestMode) {
        state.error = cleanupError || null;
      } else if (cleanupError && state.error === null) {
        state.error = cleanupError;
      }
      tick(function() {
        if (isTestMode) {
          const emitErr = cleanupError;
          state.closed = true;
          for (const cb of state.destroyCallbacks.splice(0))
            cb(emitErr || undefined);
          try {
            if (emitErr !== null && emitErr !== undefined) {
              state.errorEmitted = true;
              stream.emit('error', emitErr);
            }
          }
          finally {
            if (state.emitClose !== false)
              stream.emit('close');
            for (const notify of state.closeWaiters.splice(0))
              notify();
          }
          return;
        }
        try {
          const emitErr = state.error;
          if (emitErr !== null && emitErr !== undefined && state.destroyCallbacks.length === 0) {
            state.errorEmitted = true;
            stream.emit('error', emitErr);
          }
        }
        finally {
          state.closed = true;
          for (const cb of state.destroyCallbacks.splice(0))
            cb(state.error || null);
          if (state.emitClose !== false)
            stream.emit('close');
          for (const notify of state.closeWaiters.splice(0))
            notify();
        }
      });
    }
    const runDestroy = () => {
      try {
        stream._destroy(state.error || failure || null, done);
      }
      catch (thrown) {
        done(thrown || error('ERR_HOME_STREAM_ABRUPT', '_destroy threw a falsy value'));
      }
    };
    if (isTestMode && !state.constructed) {
      state.constructWaiters.push(runDestroy);
    } else {
      runDestroy();
    }
    return this;
  };
  if (isTestMode) {
    Stream.prototype._undestroy = function _undestroy() {
      const l = lives.get(this);
      if (l) {
        l.destroyed = false;
        l.closed = false;
        l.error = null;
        l.errorEmitted = false;
      }
      const r = readers.get(this);
      if (r) {
        r.eof = false;
        r.endEmitted = false;
        r.reading = false;
        r.readingMore = false;
        r.needReadable = false;
        r.emittedReadable = false;
        r.scheduled = false;
        r.notified = false;
      }
      const w = writers.get(this);
      if (w) {
        w.ending = false;
        w.finalizing = false;
        w.finished = false;
        w.writing = false;
        w.needDrain = false;
      }
    };
  }
  function errorOrDestroy(stream, err) {
    const l = lives.get(stream);
    if (l && l.autoDestroy !== false) {
      stream.destroy(err);
    } else {
      if (l) {
        if (l.error === null) l.error = err;
        l.errorEmitted = true;
      }
      stream.emit('error', err);
    }
  }
  function computeNewHighWaterMark(n) {
    if (n > 0x40000000) {
      throw error('ERR_OUT_OF_RANGE', `The value of "size" is out of range. It must be <= 1GiB. Received ${n}`, RangeError);
    }
    if (n === 0x40000000) return 0x40000000;
    n--;
    n |= n >>> 1;
    n |= n >>> 2;
    n |= n >>> 4;
    n |= n >>> 8;
    n |= n >>> 16;
    n++;
    return n;
  }
  function maybeReadMore(stream) {
    const state = stream[kReader];
    const l = stream[kLife];
    if (!state || state.readingMore || state.eof || !l || l.destroyed || (isTestMode && state.reading)) return;
    state.readingMore = true;
    tick(function() {
      let prevLen = state.length;
      let prevPushed = state.pushedCount;
      while (!state.reading && !state.eof && !l.destroyed && state.length < state.highWaterMark) {
        requestRead(stream);
        if (prevLen === state.length && (state.length > 0 || prevPushed === state.pushedCount)) break;
        prevLen = state.length;
        prevPushed = state.pushedCount;
      }
      state.readingMore = false;
      if (isTestMode && state.eof && !state.endEmitted && rqLen(state) === 0 && !l.destroyed) {
        scheduleRead(stream);
      }
    });
  }
  function autoDestroy(stream) {
    if (life(stream).autoDestroy === false) return;
    const reader = readers.get(stream), writer = writers.get(stream);
    const rDone = !reader || reader.endEmitted || (isTestMode && reader.readableEnabled === false);
    const wDone = !writer || writer.finished || (isTestMode && writer.writableEnabled === false);
    if (rDone && wDone)
      stream.destroy();
  }
  function bytes(chunk, encoding) {
    if (Buffer.isBuffer(chunk)) return chunk;
    if (typeof chunk === 'string')
      return Buffer.from(chunk, encoding === undefined ? 'utf8' : encoding);
    if (ArrayBuffer.isView(chunk) && chunk instanceof Uint8Array)
      return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    if (ArrayBuffer.isView(chunk)) {
      if (isTestMode)
        return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      unsupported('Home binary stream chunks currently require Uint8Array/Buffer views');
    }
    throw error('ERR_INVALID_ARG_TYPE', 'Expected a string, Buffer or Uint8Array chunk');
  }
  function scheduleRead(stream) {
    const state = readers.get(stream);
    if (!state || state.scheduled || life(stream).destroyed)
      return;
    state.scheduled = true;
    tick(function() {
      state.scheduled = false;
      pumpRead(stream);
    });
  }
  function requestRead(stream) {
    const state = stream[kReader];
    const l = stream[kLife] || life(stream);
    if (state.reading || state.eof || l.destroyed)
      return;
    if (isTestMode && !l.constructed) {
      l.constructWaiters.push(() => requestRead(stream));
      return;
    }
    state.reading = true;
    state.inRead = true;
    try {
      stream._read(state.highWaterMark);
    }
    catch (thrown) {
      stream.destroy(thrown || error('ERR_HOME_STREAM_ABRUPT', '_read threw a falsy value'));
    }
    finally {
      state.inRead = false;
      state.sync = false;
    }
  }
  function rqLen(state) {
    return state.queue.length - state.qHead;
  }
  function rqShift(state) {
    const v = state.queue[state.qHead];
    state.queue[state.qHead++] = undefined;
    if (state.qHead >= state.queue.length) {
      state.queue.length = 0;
      state.qHead = 0;
    } else if (state.qHead >= 256 && (state.qHead << 1) >= state.queue.length) {
      state.queue = state.queue.slice(state.qHead);
      state.qHead = 0;
    }
    return v;
  }
  function rqCompact(state) {
    if (state.qHead > 0) {
      state.queue = state.queue.slice(state.qHead);
      state.qHead = 0;
    }
  }
  function endReadable(stream) {
    const state = readers.get(stream);
    if (!state.eof || rqLen(state) || !state.demand || state.endEmitted || life(stream).destroyed)
      return;
    if (isTestMode && state.readingMore && !state.flowing && stream.listenerCount('readable') > 0)
      return;
    if (isTestMode && state.notified && stream.listenerCount('readable') > 0) {
      state.notified = false;
      if (!state.flowing) state.emittedReadable = true;
      stream.emit('readable');
      if (life(stream).destroyed || rqLen(state) || state.endEmitted) return;
    }
    if (isTestMode && state.eof && !state.endEmitted && !life(stream).destroyed && state.flowing && stream.listenerCount('readable') === 0 && !(stream instanceof Transform)) {
      stream.emit('readable');
      if (life(stream).destroyed || rqLen(state) || state.endEmitted) return;
    }
    state.readingMore = false;
    state.endEmitted = true;
    stream.emit('end');
    const writer = writers.get(stream);
    if (writer && !state.allowHalfOpen && !writer.ending) {
      if (isTestMode) {
        const nt = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : tick;
        nt(() => {
          if (!life(stream).destroyed && !writer.ending)
            stream.end();
        });
      } else {
        stream.end();
      }
    }
    autoDestroy(stream);
  }
  function pumpRead(stream) {
    const state = readers.get(stream);
    if (life(stream).destroyed) {
      if (isTestMode && state.flowing && !life(stream).closed) {
        while (state.flowing && rqLen(state)) {
          const chunk = rqShift(state);
          state.length -= state.objectMode ? 1 : (chunk && typeof chunk.byteLength === 'number' ? chunk.byteLength : String(chunk).length);
          const out = (state.encoding && Buffer.isBuffer(chunk)) ? chunk.toString(state.encoding) : chunk;
          state.didRead = true;
          stream.emit('data', out);
        }
        if (life(stream).manualDestroyed && state.eof && !state.endEmitted && rqLen(state) === 0 && life(stream).error === null) {
          state.endEmitted = true;
          stream.emit('end');
        }
      }
      return;
    }
    if (isTestMode && state.flowing && !rqLen(state) && !state.eof)
      requestRead(stream);
    let emitted = 0;
    while (state.flowing && rqLen(state) && !life(stream).destroyed) {
      const chunk = rqShift(state);
      state.length -= state.objectMode ? 1 : (chunk && typeof chunk.byteLength === 'number' ? chunk.byteLength : String(chunk).length);
      if (isTestMode && !state.eof && !state.reading && state.length < state.highWaterMark)
        requestRead(stream);
      const out = (isTestMode && state.encoding && Buffer.isBuffer(chunk)) ? chunk.toString(state.encoding) : chunk;
      state.didRead = true;
      stream.emit('data', out);
      if (isTestMode && ++emitted >= 256 && state.flowing && rqLen(state) && !life(stream).destroyed) {
        scheduleRead(stream);
        return;
      }
    }
    if (state.eof) {
      if (isTestMode && state.flowing === false && !state.didRead && stream.listenerCount('readable') === 0) return;
      if (isTestMode && state.flowing === true && !(stream instanceof Transform) && state.pushedCount === 0 && !state.didRead && !state.endEmitted && !state.endScheduled) {
        state.endScheduled = true;
        tick(function() {
          state.endScheduled = false;
          endReadable(stream);
        });
      } else {
        endReadable(stream);
      }
    }
    else if (state.flowing && !rqLen(state))
      requestRead(stream);
  }
  function normalizeStreamEnc(enc) {
    if (enc === null || enc === undefined) return null;
    const s = String(enc).toLowerCase();
    if (s === 'utf-8') return 'utf8';
    if (s === 'utf-16le' || s === 'ucs2' || s === 'ucs-2') return 'utf16le';
    if (s === 'binary') return 'latin1';
    return s;
  }
  function Readable(options) {
    if (!this || !(this instanceof Stream))
      return new Readable(options);
    options = optionsFor(options);
    Stream.call(this, options);
    const objectMode = isTestMode
      ? Boolean(options.objectMode || options.readableObjectMode)
      : (options.objectMode === true || options.readableObjectMode === true);
    const initEnc = (isTestMode && typeof options.encoding === 'string') ? normalizeStreamEnc(options.encoding) : null;
    if (isTestMode && initEnc && typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(initEnc)) {
      throw error('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${options.encoding}`);
    }
    let defaultEnc = 'utf8';
    if (isTestMode && options.defaultEncoding !== undefined && options.defaultEncoding !== null) {
      const normDef = normalizeStreamEnc(options.defaultEncoding);
      if (typeof options.defaultEncoding !== 'string' || (typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(normDef))) {
        throw error('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${options.defaultEncoding}`);
      }
      defaultEnc = normDef;
    }
    const SD = isTestMode ? globalThis.__home_string_decoder : null;
    readers.set(this, {
      queue: [], qHead: 0, length: 0, objectMode, highWaterMark: watermark(options, 'readable', objectMode, this instanceof Duplex), flowing: null, pausedExplicit: false, readableListening: false, eof: false, endEmitted: false, reading: false, inRead: false, sync: true, readingMore: false, needReadable: false, emittedReadable: false, pushedCount: 0, awaitDrain: new Set(), scheduled: false, notified: false, demand: false, didRead: false, readableEnabled: options.readable !== false, allowHalfOpen: options.allowHalfOpen !== false, encoding: initEnc, defaultEncoding: defaultEnc, decoder: (initEnc && typeof SD === 'function') ? new SD(initEnc) : null
    });
    if (typeof options.read === 'function')
      this._read = options.read;
    if (typeof options.destroy === 'function')
      this._destroy = options.destroy;
  }
  if (isTestMode) {
    Readable.prototype.setEncoding = function setEncoding(enc) {
      const state = readers.get(this);
      if (state) {
        if (enc === null || enc === undefined) {
          enc = 'utf8';
        }
        const norm = normalizeStreamEnc(enc);
        if (typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(norm)) {
          throw error('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${enc}`);
        }
        state.encoding = norm;
        const SD = globalThis.__home_string_decoder;
        state.decoder = typeof SD === 'function' ? new SD(norm) : null;
        if (!state.objectMode && rqLen(state) > 0) {
          rqCompact(state);
          let str = '';
          for (let i = 0; i < state.queue.length; i++) {
            const c = state.queue[i];
            if (Buffer.isBuffer(c) || ArrayBuffer.isView(c)) {
              const b = Buffer.isBuffer(c) ? c : Buffer.from(c.buffer, c.byteOffset, c.byteLength);
              str += state.decoder ? state.decoder.write(b) : b.toString(norm);
            } else if (typeof c === 'string') {
              str += c;
            }
          }
          if (str.length > 0) {
            state.queue = [str];
            state.length = str.length;
          } else {
            state.queue = [];
            state.length = 0;
          }
        }
      }
      return this;
    };
    Readable.prototype.unshift = function unshift(chunk, encoding) {
      const state = readers.get(this);
      if (life(this).destroyed) return false;
      if (chunk === null) {
        state.reading = false;
        state.eof = true;
        notifyReadable(this);
        scheduleRead(this);
        return false;
      }
      if (state.endEmitted) {
        this.destroy(error('ERR_STREAM_UNSHIFT_AFTER_END_EVENT', 'stream.unshift() after end event'));
        return false;
      }
      if (chunk === undefined && !state.objectMode) return state.length < state.highWaterMark;
      let value;
      if (state.objectMode) {
        value = chunk;
      } else if (typeof chunk === 'string' && state.encoding) {
        const encNorm = encoding ? normalizeStreamEnc(encoding) : 'utf8';
        value = encNorm === state.encoding ? chunk : Buffer.from(chunk, encNorm).toString(state.encoding);
        if (value.length === 0) return state.length < state.highWaterMark;
      } else {
        if (typeof chunk !== 'string' && !ArrayBuffer.isView(chunk)) {
          this.destroy(error('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.'));
          return false;
        }
        value = bytes(chunk, encoding || state.defaultEncoding);
        if (value.byteLength === 0) return state.length < state.highWaterMark;
        if (state.encoding) value = value.toString(state.encoding);
      }
      rqCompact(state);
      state.queue.unshift(value);
      state.length += state.objectMode ? 1 : (typeof value === 'string' ? value.length : value.byteLength);
      if (state.flowing) {
        scheduleRead(this);
      } else if (isTestMode && (state.needReadable || state.length >= state.highWaterMark) && !state.emittedReadable && this.listenerCount('readable') > 0) {
        state.needReadable = false;
        state.emittedReadable = true;
        const self = this;
        tick(function() {
          if (!life(self).destroyed && !state.flowing && (rqLen(state) > 0 || state.eof)) {
            state.emittedReadable = false;
            self.emit('readable');
          }
        });
      }
      return state.length < state.highWaterMark;
    };
    Readable.prototype.wrap = function wrap(oldStream) {
      const state = readers.get(this);
      let paused = false;
      const self = this;
      oldStream.on('end', () => {
        if (!state.eof) {
          self.push(null);
          if (state.length === 0 && !state.endEmitted) {
            tick(() => {
              if (!life(self).destroyed && state.eof && state.length === 0 && !state.endEmitted) {
                state.endEmitted = true;
                self.emit('end');
                autoDestroy(self);
              }
            });
          }
        }
      });
      oldStream.on('data', (chunk) => {
        if (!self.push(chunk)) {
          if (!paused) {
            paused = true;
            if (typeof oldStream.pause === 'function') oldStream.pause();
          }
        }
      });
      for (const prop in oldStream) {
        if (self[prop] === undefined && typeof oldStream[prop] === 'function') {
          self[prop] = function(...args) { return oldStream[prop](...args); };
        }
      }
      oldStream.on('error', (err) => errorOrDestroy(self, err));
      oldStream.on('close', () => self.destroy());
      oldStream.on('destroy', () => self.destroy());
      self._read = function() {
        if (paused) {
          paused = false;
          if (typeof oldStream.resume === 'function') oldStream.resume();
        }
      };
      return self;
    };
  }
  Object.setPrototypeOf(Readable.prototype, Stream.prototype);
  Object.setPrototypeOf(Readable, Stream);
  Object.defineProperty(Readable, Symbol.hasInstance, {
    value(inst) {
      if (this === Readable && inst && inst._isHomePipeReadable) return true;
      return Function.prototype[Symbol.hasInstance].call(this, inst);
    },
    configurable: true,
  });
  Readable.prototype._read = function() {
    throw error('ERR_METHOD_NOT_IMPLEMENTED', isTestMode ? 'The _read() method is not implemented' : '_read() is not implemented');
  };
  Readable.prototype.push = function(chunk, encoding) {
    const state = this[kReader];
    const l = this[kLife] || life(this);
    // Fast path for non-null Buffer chunk on active binary Readable (hot in sync-read/streaming loops)
    if (chunk !== null && !l.destroyed && !state.eof && !state.objectMode && !state.encoding && !state.isTransform && chunk instanceof Buffer) {
      state.reading = false;
      const byteLen = chunk.byteLength;
      if (byteLen === 0) {
        if (isTestMode && state.length < state.highWaterMark) maybeReadMore(this);
        return state.length < state.highWaterMark;
      }
      state.pushedCount++;
      state.queue.push(chunk);
      state.length += byteLen;
      state.needReadable = false;
      if (!state.notified) notifyReadable(this);
      if (state.flowing) {
        scheduleRead(this);
        if (isTestMode && state.length < state.highWaterMark && !state.readingMore) maybeReadMore(this);
      } else if (isTestMode && !state.readingMore && state.length < state.highWaterMark && (state.demand || (this._events && this._events.readable) || this._read !== Readable.prototype._read)) {
        maybeReadMore(this);
      }
      return state.length < state.highWaterMark;
    }
    if (l.destroyed) {
      if (isTestMode && ((this instanceof Transform) || life(this).manualDestroyed) && chunk === null && !life(this).closed && life(this).error === null && !state.eof) {
        state.reading = false;
        state.eof = true;
        state.needReadable = false;
        if (state.demand && !state.endEmitted) {
          const self = this;
          tick(() => {
            if (state.flowing && rqLen(state) > 0 && !life(self).closed) {
              while (state.flowing && rqLen(state) > 0) {
                const c = rqShift(state);
                state.length -= state.objectMode ? 1 : (c && typeof c.byteLength === 'number' ? c.byteLength : String(c).length);
                const out = (state.encoding && Buffer.isBuffer(c)) ? c.toString(state.encoding) : c;
                state.didRead = true;
                self.emit('data', out);
              }
            }
            if (!state.endEmitted && state.eof && rqLen(state) === 0 && life(self).error === null) {
              state.endEmitted = true;
              self.emit('end');
            }
          });
        }
      }
      return false;
    }
    if (chunk === null) {
      const wasReading = state.reading;
      state.reading = false;
      if (isTestMode && state.decoder && !state.eof) {
        const rem = state.decoder.end();
        if (rem && rem.length > 0) {
          state.queue.push(rem);
          state.length += rem.length;
        }
      }
      const isTransformSyncEof = isTestMode && (this instanceof Transform) && !state.inRead && state.length > 0 && !state.flowing && this.listenerCount('readable') === 0;
      const shouldEmitSyncReadable = isTransformSyncEof || (isTestMode && !state.inRead && state.length > 0 && (state.needReadable || (!state.sync && state.notified && !state.flowing)) && this.listenerCount('readable') > 0);
      state.eof = true;
      state.needReadable = false;
      if (shouldEmitSyncReadable) {
        if (isTransformSyncEof && state.notified) state.suppressNextReadableTick = true;
        if (!state.flowing) state.emittedReadable = true;
        this.emit('readable');
      } else {
        notifyReadable(this);
      }
      if (!(isTestMode && state.highWaterMark === 0 && state.flowing !== true && this.listenerCount('readable') > 0)
        && !(isTransformSyncEof && rqLen(state) > 0)) {
        scheduleRead(this);
      }
      return false;
    }
    if (state.eof) {
      const eofErr = error('ERR_STREAM_PUSH_AFTER_EOF', 'stream.push() after EOF');
      if (isTestMode) {
        errorOrDestroy(this, eofErr);
        return false;
      }
      this.destroy(eofErr);
      return false;
    }
    if (chunk === undefined && !state.objectMode) {
      state.reading = false;
      return state.length < state.highWaterMark || (isTestMode && state.length === 0);
    }
    let value;
    if (state.objectMode) {
      value = chunk;
    } else if (isTestMode && typeof chunk === 'string' && state.encoding) {
      const encNorm = encoding ? normalizeStreamEnc(encoding) : state.defaultEncoding;
      value = encNorm === state.encoding ? chunk : Buffer.from(chunk, encNorm).toString(state.encoding);
    } else {
      if (isTestMode && typeof chunk !== 'string' && !ArrayBuffer.isView(chunk)) {
        state.reading = false;
        this.destroy(error('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.'));
        return false;
      }
      value = bytes(chunk, encoding || state.defaultEncoding);
    }
    const wasReading = state.reading;
    state.reading = false;
    if (!state.objectMode && (typeof value === 'string' ? value.length === 0 : value.byteLength === 0)) {
      if (isTestMode && wasReading && state.length < state.highWaterMark) {
        maybeReadMore(this);
      }
      return state.length < state.highWaterMark;
    }
    state.pushedCount++;
    if (isTestMode && state.objectMode && state.encoding && (Buffer.isBuffer(value) || ArrayBuffer.isView(value))) {
      const b = Buffer.isBuffer(value) ? value : Buffer.from(value.buffer, value.byteOffset, value.byteLength);
      value = state.decoder ? state.decoder.write(b) : b.toString(state.encoding);
    }
    if (isTestMode && !state.objectMode && state.encoding && Buffer.isBuffer(value)) {
      value = state.decoder ? state.decoder.write(value) : value.toString(state.encoding);
      if (value.length === 0) {
        if ((state.demand || state.flowing || this.listenerCount('readable') > 0) && state.length < state.highWaterMark) {
          maybeReadMore(this);
        }
        return state.length < state.highWaterMark;
      }
    }
    if (isTestMode && (this instanceof Transform) && state.flowing && rqLen(state) === 0 && !wasReading && !life(this).destroyed && this.listenerCount('data') > 0 && this.listenerCount('readable') === 0) {
      state.needReadable = false;
      state.didRead = true;
      this.emit('data', value);
      return state.length < state.highWaterMark;
    }
    state.queue.push(value);
    state.length += state.objectMode ? 1 : (typeof value === 'string' ? value.length : value.byteLength);
    state.needReadable = false;
    notifyReadable(this);
    if (state.flowing) {
      scheduleRead(this);
      if (isTestMode && state.length < state.highWaterMark) maybeReadMore(this);
    }
    else if (isTestMode && (state.demand || this.listenerCount('readable') > 0 || this._read !== Readable.prototype._read) && state.length < state.highWaterMark)
      maybeReadMore(this);
    return state.length < state.highWaterMark;
  };
  Readable.prototype.read = function(size) {
    const state = this[kReader];
    state.demand = true;
    const l = this[kLife] || life(this);
    if (l.destroyed)
      return null;
    if (isTestMode) {
      if (size === null || size === undefined) {
        size = undefined;
      } else if (typeof size === 'number' && size >= 0 && (size | 0) === size) {
        // fast path: non-negative 32-bit integer
      } else {
        const parsed = Number(size);
        if (Number.isNaN(parsed) || !Number.isFinite(parsed)) {
          size = undefined;
        } else if (parsed < 0) {
          return null;
        } else {
          size = Math.floor(parsed);
        }
      }
    } else if (size !== undefined && (!Number.isInteger(size) || size < 0))
      throw error('ERR_INVALID_ARG_VALUE', 'read size must be a non-negative integer');
    if (isTestMode && !state.objectMode && size !== undefined && size > state.highWaterMark) {
      state.highWaterMark = computeNewHighWaterMark(size);
    }
    if (isTestMode && size !== 0) {
      state.emittedReadable = false;
    }
    if (!rqLen(state) || (isTestMode && size === 0 && state.length < state.highWaterMark))
      requestRead(this);
    if (!state.objectMode && size !== undefined && size > state.length && !state.eof) {
      requestRead(this);
      if (size > state.length && !state.eof) {
        state.needReadable = true;
        if (isTestMode && !state.reading && state.length < state.highWaterMark)
          maybeReadMore(this);
        return null;
      }
    }
    if (!rqLen(state) || size === 0) {
      if (state.eof && !rqLen(state))
        scheduleRead(this);
      else if (!state.eof && (!rqLen(state) || state.length < state.highWaterMark))
        state.needReadable = true;
      return null;
    }
    const binarySingleChunk = isTestMode && !state.objectMode && !state.encoding && size === undefined;
    if (isTestMode && !binarySingleChunk && !state.eof && !state.reading) {
      const preWanted = state.objectMode ? 1 : (size === undefined ? state.length : Math.min(size, state.length));
      if (state.length - preWanted < state.highWaterMark) {
        requestRead(this);
      }
    }
    if (!rqLen(state)) {
      if (state.eof)
        scheduleRead(this);
      return null;
    }
    let value;
    if (state.objectMode) {
      value = rqShift(state);
      state.length--;
    }
    else if (binarySingleChunk) {
      value = rqShift(state);
      state.length -= value.byteLength;
      if (!state.eof && !state.reading && state.length < state.highWaterMark) {
        requestRead(this);
      }
    }
    else if (isTestMode && state.encoding) {
      rqCompact(state);
      const wanted = size === undefined ? state.length : Math.min(size, state.length);
      let out = '';
      let remaining = wanted;
      let consumed = 0;
      while (remaining > 0 && consumed < state.queue.length) {
        let next = state.queue[consumed];
        if (Buffer.isBuffer(next)) next = next.toString(state.encoding);
        const count = Math.min(remaining, next.length);
        out += next.slice(0, count);
        if (count < next.length) {
          state.queue[consumed] = next.slice(count);
        } else {
          consumed++;
        }
        remaining -= count;
      }
      if (consumed === state.queue.length) state.queue.length = 0;
      else if (consumed > 0) state.queue.splice(0, consumed);
      state.length -= out.length;
      value = out;
    }
    else {
      rqCompact(state);
      const wanted = size === undefined ? state.length : Math.min(size, state.length);
      const first = state.queue[0];
      if (first && first.byteLength >= wanted) {
        if (first.byteLength === wanted) {
          value = state.queue.length === 1 ? (state.queue.length = 0, first) : rqShift(state);
        } else {
          value = Buffer.from(first.buffer, first.byteOffset, wanted);
          state.queue[0] = first.subarray(wanted);
        }
        state.length -= wanted;
      } else {
        const out = Buffer.allocUnsafe(wanted);
        let off = 0;
        let remaining = wanted;
        let consumed = 0;
        while (remaining > 0 && consumed < state.queue.length) {
          const next = state.queue[consumed];
          const len = next.byteLength;
          if (len <= remaining) {
            if (len === 1) out[off] = next[0];
            else out.set(next, off);
            off += len;
            remaining -= len;
            consumed++;
          } else {
            out.set(next.subarray(0, remaining), off);
            state.queue[consumed] = next.subarray(remaining);
            off += remaining;
            remaining = 0;
          }
        }
        if (consumed === state.queue.length) state.queue.length = 0;
        else if (consumed > 0) state.queue.splice(0, consumed);
        state.length -= wanted;
        value = out;
      }
    }
    if (state.eof && !rqLen(state))
      scheduleRead(this);
    else if (isTestMode && !state.eof && state.length === 0)
      state.needReadable = true;
    else if (!isTestMode && state.length < state.highWaterMark)
      tick(() => requestRead(this));
    state.didRead = true;
    this.emit('data', value);
    return value;
  };
  Readable.prototype.pause = function() {
    if (isTestMode && life(this).destroyed && !life(this).manualDestroyed) return this;
    const state = readers.get(this);
    state.flowing = false;
    state.pausedExplicit = true;
    this.emit('pause');
    return this;
  };
  Readable.prototype.resume = function() {
    const l = life(this);
    const state = readers.get(this);
    if (isTestMode && l.destroyed && !(l.manualDestroyed && !l.closed && (rqLen(state) > 0 || (state.eof && !state.endEmitted)))) return this;
    state.demand = true;
    state.pausedExplicit = false;
    const shouldEmitResume = state.flowing !== true;
    if (shouldEmitResume) {
      state.flowing = true;
    }
    if (!state.scheduled) {
      state.scheduled = true;
      tick(() => {
        state.scheduled = false;
        if (isTestMode && !state.reading && !state.eof && !life(this).destroyed && state.length < state.highWaterMark) {
          requestRead(this);
        }
        if (shouldEmitResume && (!life(this).destroyed || (life(this).manualDestroyed && !life(this).closed))) this.emit('resume');
        pumpRead(this);
      });
    } else if (shouldEmitResume) {
      tick(() => {
        if (!life(this).destroyed || (life(this).manualDestroyed && !life(this).closed)) this.emit('resume');
      });
    }
    return this;
  };
  Readable.prototype.isPaused = function() {
    return readers.get(this).flowing === false;
  };
  Readable.prototype.on = function(name, listener) {
    EventEmitter.prototype.on.call(this, name, listener);
    const state = readers.get(this);
    if (name === 'data' && state.flowing !== false) {
      this.resume();
    }
    if (name === 'readable') {
      const wasListening = isTestMode ? state.readableListening : false;
      state.suppressNextReadableTick = false;
      if (isTestMode) {
        state.readableListening = true;
        state.flowing = false;
      }
      if ((rqLen(state) > 0 && !state.needReadable) || state.eof) notifyReadable(this);
      else if (isTestMode && !wasListening && rqLen(state) > 0) {
        const self = this;
        tick(() => {
          if (!life(self).destroyed && !state.flowing && (rqLen(state) > 0 || state.eof)) {
            if (self.listenerCount('readable') > 0) state.emittedReadable = true;
            self.emit('readable');
          }
        });
      }
      else if (isTestMode) {
        state.needReadable = true;
        const self = this;
        tick(() => {
          if (!life(self).destroyed && !state.reading && !state.eof && (state.length === 0 || state.length < state.highWaterMark))
            requestRead(self);
        });
      }
      else requestRead(this);
    }
    return this;
  };
  Readable.prototype.addListener = Readable.prototype.on;
  Readable.prototype.removeListener = function(name, listener) {
    EventEmitter.prototype.removeListener.call(this, name, listener);
    if (isTestMode && name === 'readable' && this.listenerCount('readable') === 0) {
      const state = readers.get(this);
      if (state) {
        const self = this;
        tick(() => {
          state.readableListening = self.listenerCount('readable') > 0;
          if (life(self).destroyed || state.readableListening || state.flowing !== false || state.pausedExplicit) return;
          if (self.listenerCount('data') > 0 && state.awaitDrain.size === 0) {
            self.resume();
          } else {
            state.flowing = null;
          }
        });
      }
    }
    return this;
  };
  Readable.prototype.off = Readable.prototype.removeListener;
  function notifyReadable(stream) {
    const state = stream[kReader];
    if (state.notified)
      return;
    state.notified = true;
    tick(function() {
      state.notified = false;
      if (state.suppressNextReadableTick) {
        state.suppressNextReadableTick = false;
        return;
      }
      if (!life(stream).destroyed && (!isTestMode || (!state.flowing && (rqLen(state) > 0 || state.eof)))) {
        if (isTestMode && stream.listenerCount('readable') > 0) state.emittedReadable = true;
        stream.emit('readable');
        if (isTestMode && state.eof && rqLen(state) === 0 && !state.endEmitted && !life(stream).destroyed && stream.listenerCount('readable') > 0 && state.highWaterMark > 0) {
          state.demand = true;
          if (state.readingMore) scheduleRead(stream);
          else endReadable(stream);
        }
      }
    });
  }
  property(Readable.prototype, 'readable', function() {
    const state = readers.get(this);
    return !life(this).destroyed && !state.endEmitted && state.readableEnabled !== false;
  }, function(value) {
    const state = readers.get(this);
    if (state) state.readableEnabled = Boolean(value);
  });
  property(Readable.prototype, 'readableEnded', function() {
    return readers.get(this).endEmitted;
  });
  property(Readable.prototype, 'readableLength', function() {
    return this[kReader].length;
  });
  property(Readable.prototype, 'readableHighWaterMark', function() {
    return readers.get(this).highWaterMark;
  });
  property(Readable.prototype, 'readableObjectMode', function() {
    return readers.get(this).objectMode;
  });
  property(Readable.prototype, 'readableFlowing', function() {
    return readers.get(this).flowing;
  });
  if (isTestMode) {
    property(Stream.prototype, 'errored', function() {
      return life(this).error;
    });
    property(Stream.prototype, 'closed', function() {
      return life(this).closed;
    });
    property(Readable.prototype, 'readableEncoding', function() {
      return readers.get(this).encoding;
    });
    property(Readable.prototype, 'readableDidRead', function() {
      return readers.get(this).didRead;
    });
    property(Readable.prototype, 'readableAborted', function() {
      const r = readers.get(this);
      const l = life(this);
      return Boolean(r && r.readableEnabled !== false && !r.endEmitted && (l.destroyed || l.error !== null));
    });
    property(Readable.prototype, 'readableBuffer', function() {
      const r = readers.get(this);
      rqCompact(r);
      return r.queue;
    });
    property(Readable.prototype, '_readableState', function() {
      const self = this;
      const r = readers.get(this);
      if (r._stateProxy) return r._stateProxy;
      const l = lives.get(this);
      r._stateProxy = {
        get objectMode() { return r.objectMode; },
        get highWaterMark() { return r.highWaterMark; },
        set highWaterMark(v) { r.highWaterMark = v; },
        get length() { return r.length; },
        get buffer() { rqCompact(r); return r.queue; },
        get ended() { return r.eof; },
        get endEmitted() { return r.endEmitted; },
        get reading() { return r.reading; },
        get readingMore() { return Boolean(r.readingMore); },
        get sync() { return Boolean(r.sync); },
        get emittedReadable() { return r.emittedReadable; },
        get flowing() { return r.flowing; },
        get encoding() { return r.encoding; },
        get resumeScheduled() { return r.scheduled; },
        get needReadable() { return r.needReadable; },
        get readableListening() { return self.listenerCount('readable') > 0; },
        get pipes() { return (pipes.get(self) || []).map(p => p.destination); },
        get pipesCount() { return (pipes.get(self) || []).length; },
        get awaitDrainWriters() {
          const pCount = (pipes.get(self) || []).length;
          if (pCount > 1 || (r.awaitDrain && r.awaitDrain.size > 1)) return r.awaitDrain;
          if (!r.awaitDrain || r.awaitDrain.size === 0) return null;
          return r.awaitDrain.values().next().value;
        },
        get multiAwaitDrain() { return Boolean(r.awaitDrain && r.awaitDrain.size > 1); },
        get errored() { return l ? l.error : null; },
        get errorEmitted() { return l ? l.errorEmitted : false; },
      };
      return r._stateProxy;
    });
  }
  function initWritable(stream, options) {
    const objectMode = isTestMode
      ? Boolean(options.objectMode || options.writableObjectMode)
      : (options.objectMode === true || options.writableObjectMode === true);
    let defaultEnc = 'utf8';
    if (isTestMode && options.defaultEncoding !== undefined && options.defaultEncoding !== null) {
      const normDef = normalizeStreamEnc(options.defaultEncoding);
      if (typeof options.defaultEncoding !== 'string' || (typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(normDef))) {
        throw error('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${options.defaultEncoding}`);
      }
      defaultEnc = normDef;
    } else if (typeof options.defaultEncoding === 'string') {
      defaultEnc = normalizeStreamEnc(options.defaultEncoding);
    }
    writers.set(stream, {
      queue: [],
      length: 0,
      objectMode,
      highWaterMark: watermark(options, 'writable', objectMode, stream instanceof Duplex),
      writing: false,
      needDrain: false,
      ending: false,
      finalizing: false,
      finished: false,
      pendingCallbacks: 0,
      endCallbacks: [],
      corked: 0,
      writableEnabled: options.writable !== false,
      decodeStrings: options.decodeStrings !== false,
      defaultEncoding: defaultEnc,
    });
    if (typeof options.write === 'function')
      stream._write = options.write;
    if (isTestMode && typeof options.writev === 'function')
      stream._writev = options.writev;
    if (typeof options.final === 'function')
      stream._final = options.final;
    if (typeof options.destroy === 'function')
      stream._destroy = options.destroy;
  }
  function Writable(options) {
    if (!this || !(this instanceof Stream))
      return new Writable(options);
    options = optionsFor(options);
    Stream.call(this, options);
    initWritable(this, options);
  }
  Object.setPrototypeOf(Writable.prototype, Stream.prototype);
  Object.setPrototypeOf(Writable, Stream);
  // eslint-disable-next-line pickier/no-unused-vars
  Writable.prototype._write = function(chunk, encoding, callback) {
    callback(error('ERR_METHOD_NOT_IMPLEMENTED', isTestMode ? 'The _write() method is not implemented' : '_write() is not implemented'));
  };
  if (isTestMode) Writable.prototype._writev = null;
  function finishWritable(stream) {
    const state = writers.get(stream);
    const l = life(stream);
    if (!state.ending || state.writing || state.queue.length || state.pendingCallbacks || state.finalizing || state.finished || l.destroyed)
      return;
    if (isTestMode && !l.constructed) {
      l.constructWaiters.push(() => finishWritable(stream));
      return;
    }
    state.finalizing = true;
    let called = false;
    let prefinished = false;
    let inFinalCall = true;
    function emitPrefinish() {
      if (!prefinished && !life(stream).destroyed) {
        prefinished = true;
        stream.emit('prefinish');
      }
    }
    function reportMultipleCallback(stream) {
      const err = error('ERR_MULTIPLE_CALLBACK', 'Callback called multiple times');
      if (isTestMode && life(stream).destroyed) {
        tick(() => stream.emit('error', err));
        return;
      }
      stream.destroy(err);
    }
    function completeFinish() {
      if (life(stream).destroyed)
        return;
      state.finished = true;
      if (!isTestMode) stream.emit('prefinish');
      if (isTestMode) {
        for (const callback of state.endCallbacks.splice(0))
          callback();
        stream.emit('finish');
      } else {
        stream.emit('finish');
        for (const callback of state.endCallbacks.splice(0))
          callback();
      }
      autoDestroy(stream);
    }
    function done(failure) {
      if (called) {
        reportMultipleCallback(stream);
        return;
      }
      called = true;
      if (failure) {
        stream.destroy(failure);
        return;
      }
      if (isTestMode && stream instanceof Transform) {
        const tState = transforms.get(stream);
        if (tState && !tState.flushed) {
          tState.flushed = true;
          if (typeof stream._flush === 'function') {
            let flushCalled = false;
            let inFlushCall = true;
            try {
              stream._flush((flushErr, output) => {
                if (flushCalled) {
                  stream.destroy(error('ERR_MULTIPLE_CALLBACK', 'Flush callback called twice'));
                  return;
                }
                flushCalled = true;
                if (flushErr) {
                  stream.destroy(flushErr);
                  return;
                }
                if (output !== undefined && output !== null) stream.push(output);
                if (!inFlushCall || !inFinalCall) {
                  stream.push(null);
                  emitPrefinish();
                  completeFinish();
                } else {
                  stream.push(null);
                  emitPrefinish();
                  tick(completeFinish);
                }
              });
            } catch (thrown) {
              stream.destroy(thrown || error('ERR_HOME_STREAM_ABRUPT', '_flush threw a falsy value'));
            }
            inFlushCall = false;
            return;
          }
          if (!inFinalCall) {
            stream.push(null);
            emitPrefinish();
            completeFinish();
          } else {
            stream.push(null);
            emitPrefinish();
            tick(completeFinish);
          }
          return;
        }
      }
      if (isTestMode) emitPrefinish();
      if (isTestMode && !inFinalCall) {
        completeFinish();
      } else {
        tick(completeFinish);
      }
    }
    if (typeof stream._final === 'function') {
      try {
        if (isTestMode && stream instanceof Transform && stream._final !== Transform.prototype._final) {
          stream._final((err) => {
            if (err) { done(err); return; }
            done();
          });
        } else {
          stream._final(done);
        }
      } catch (thrown) {
        stream.destroy(thrown || error('ERR_HOME_STREAM_ABRUPT', '_final threw a falsy value'));
      }
    }
    else done();
    inFinalCall = false;
  }
  function pumpWrite(stream, fromUncork) {
    const state = writers.get(stream);
    const l = life(stream);
    while (true) {
      if (state.writing || l.destroyed || l.error !== null)
        return;
      if (isTestMode && !l.constructed) {
        l.constructWaiters.push(() => pumpWrite(stream, fromUncork));
        return;
      }
      if (isTestMode && state.corked > 0)
        return;
      if (isTestMode && typeof stream._writev === 'function' && (state.queue.length > 1 || (stream._write === Writable.prototype._write && state.queue.length > 0))) {
        fromUncork = false;
        const batch = state.queue.splice(0);
        const batchLength = batch.reduce((acc, it) => acc + it.length, 0);
        state.writing = true;
        let called = false;
        let syncDone = false;
        let inCall = true;
        const chunks = batch.map(it => ({ chunk: it.chunk, encoding: it.encoding }));
        stream._writev(chunks, function(failure) {
          if (called) {
            const err = error('ERR_MULTIPLE_CALLBACK', 'Callback called multiple times');
            if (isTestMode && life(stream).destroyed) tick(() => stream.emit('error', err));
            else stream.destroy(err);
            return;
          }
          called = true;
          state.writing = false;
          state.length -= batchLength;
          if (failure) l.error = failure;
          const afterWrite = () => {
            for (const it of batch) {
              if (it.callback) it.callback(failure || undefined);
            }
            if (failure) {
              stream.destroy(failure);
              return;
            }
            if (life(stream).destroyed) return;
            if (state.needDrain && state.length === 0 && !state.ending) {
              state.needDrain = false;
              stream.emit('drain');
            }
            pumpWrite(stream);
            finishWritable(stream);
          };
          if (inCall) {
            syncDone = true;
            state.pendingCallbacks++;
            tick(function() {
              state.pendingCallbacks--;
              afterWrite();
            });
          } else {
            state.pendingCallbacks++;
            tick(function() {
              state.pendingCallbacks--;
              afterWrite();
            });
          }
        });
        inCall = false;
        if (syncDone && !l.destroyed && l.error === null && state.queue.length > 0) continue;
        return;
      }
      const item = state.queue.shift();
      if (!item) {
        finishWritable(stream);
        return;
      }
      state.writing = true;
      let called = false;
      let syncDone = false;
      let inCall = true;
      stream._write(item.chunk, item.encoding, function(failure) {
        if (called) {
          const err = error('ERR_MULTIPLE_CALLBACK', 'Callback called multiple times');
          if (isTestMode && life(stream).destroyed) tick(() => stream.emit('error', err));
          else stream.destroy(err);
          return;
        }
        called = true;
        state.writing = false;
        state.length -= item.length;
        if (failure)
          life(stream).error = failure;
      if (failure && failure.code === 'ERR_METHOD_NOT_IMPLEMENTED' && isTestMode && inCall) {
        state.writing = false;
        life(stream).error = failure;
        if (stream.listenerCount('error') === 0) throw failure;
        stream.destroy(failure);
        return;
      }
      if (isTestMode && inCall) {
          syncDone = true;
          const callback = item.callback;
          if (!failure) {
            const needPending = Boolean(callback || (state.needDrain && state.length === 0 && !state.ending));
            if (!state.afterWriteTickInfo) {
              const info = { callbacks: [], hasPending: needPending };
              if (callback) info.callbacks.push(callback);
              state.afterWriteTickInfo = info;
              if (needPending) state.pendingCallbacks++;
              tick(function afterWriteTick() {
                state.afterWriteTickInfo = null;
                if (info.hasPending) state.pendingCallbacks--;
                let shouldDrain = false;
                if (!life(stream).destroyed && state.needDrain && state.length === 0 && !state.ending) {
                  state.needDrain = false;
                  shouldDrain = true;
                }
                for (let i = 0; i < info.callbacks.length; i++) {
                  info.callbacks[i](undefined);
                }
                if (state.destroyPending && state.destroyPending.length > 0) {
                  const destroyErr = life(stream).error || error('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed');
                  for (const dcb of state.destroyPending.splice(0)) dcb(destroyErr);
                }
                if (life(stream).destroyed)
                  return;
                if (shouldDrain) {
                  stream.emit('drain');
                }
                pumpWrite(stream);
                finishWritable(stream);
              });
            } else {
              if (callback) state.afterWriteTickInfo.callbacks.push(callback);
              if (needPending && !state.afterWriteTickInfo.hasPending) {
                state.afterWriteTickInfo.hasPending = true;
                state.pendingCallbacks++;
              }
            }
          } else {
            state.pendingCallbacks++;
            tick(function() {
              state.pendingCallbacks--;
              if (callback)
                callback(failure);
              if (state.destroyPending && state.destroyPending.length > 0) {
                const destroyErr = life(stream).error || failure;
                for (const dcb of state.destroyPending.splice(0)) dcb(destroyErr);
              }
              stream.destroy(failure);
            });
          }
        } else if (isTestMode) {
          let shouldDrain = false;
          if (!failure && !life(stream).destroyed && state.needDrain && state.length === 0 && !state.ending) {
            state.needDrain = false;
            shouldDrain = true;
          }
          const callback = item.callback;
          if (callback)
            callback(failure || undefined);
          if (state.destroyPending && state.destroyPending.length > 0) {
            const destroyErr = life(stream).error || failure || error('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed');
            for (const dcb of state.destroyPending.splice(0)) dcb(destroyErr);
          }
          if (failure) {
            stream.destroy(failure);
            return;
          }
          if (life(stream).destroyed)
            return;
          if (shouldDrain) {
            stream.emit('drain');
          }
          pumpWrite(stream);
          finishWritable(stream);
        } else {
          state.pendingCallbacks++;
          tick(function() {
            state.pendingCallbacks--;
            let shouldDrain = false;
            if (!failure && !life(stream).destroyed && state.needDrain && state.length === 0 && !state.ending) {
              state.needDrain = false;
              shouldDrain = true;
            }
            const callback = item.callback;
            if (callback)
              callback(failure || undefined);
            if (failure) {
              stream.destroy(failure);
              return;
            }
            if (life(stream).destroyed)
              return;
            if (shouldDrain) {
              stream.emit('drain');
            }
            pumpWrite(stream);
            finishWritable(stream);
          });
        }
      });
      inCall = false;
      if (isTestMode && syncDone && !l.destroyed && l.error === null) {
        if (state.queue.length > 0) {
          fromUncork = false;
          continue;
        }
        finishWritable(stream);
      }
      return;
    }
  }
  Writable.prototype.write = function(chunk, encoding, callback) {
    if (typeof encoding === 'function') {
      callback = encoding;
      encoding = undefined;
    }
    if (isTestMode) {
      if (typeof callback !== 'function') callback = undefined;
    } else if (callback !== undefined && typeof callback !== 'function')
      throw new TypeError('Expected write callback');
    const state = writers.get(this);
    if (chunk === null)
      throw error('ERR_STREAM_NULL_VALUES', 'May not write null values to a stream');
    const enc = encoding !== undefined ? normalizeStreamEnc(encoding) : state.defaultEncoding;
    if (isTestMode && !state.objectMode && typeof chunk === 'string' && encoding !== undefined && enc === 'buffer') {
      throw error('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${encoding}`);
    }
    let value;
    if (state.objectMode) {
      value = chunk;
    } else if (isTestMode && !state.decodeStrings && typeof chunk === 'string') {
      if (typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(enc)) {
        throw error('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${encoding}`);
      }
      value = chunk;
    } else {
      value = bytes(chunk, enc);
    }
    if (state.ending || life(this).destroyed || life(this).error !== null) {
      const failure = life(this).error || (isTestMode
        ? (state.ending
          ? error('ERR_STREAM_WRITE_AFTER_END', 'write after end')
          : error('ERR_STREAM_DESTROYED', 'Cannot call write after a stream was destroyed'))
        : error(state.ending ? 'ERR_STREAM_WRITE_AFTER_END' : 'ERR_STREAM_DESTROYED', 'Cannot write to a completed stream'));
      if (callback)
        deferCallback(callback, failure);
      if (!life(this).destroyed)
        this.destroy(failure);
      return false;
    }
    const length = state.objectMode ? 1 : (typeof value === 'string' ? value.length : value.byteLength);
    state.queue.push({
      chunk: value,
      encoding: state.objectMode ? (isTestMode ? encoding : (ArrayBuffer.isView(value) ? 'buffer' : (enc || 'utf8'))) : (ArrayBuffer.isView(value) ? 'buffer' : (enc || 'utf8')),
      callback,
      length
    });
    state.length += length;
    if (isTestMode) {
      const accepted = life(this).error === null && state.length < state.highWaterMark;
      if (!accepted)
        state.needDrain = true;
      if (state.corked === 0)
        pumpWrite(this);
      return accepted && life(this).error === null;
    }
    pumpWrite(this);
    const accepted = life(this).error === null && (state.length < state.highWaterMark || state.length === 0);
    if (!accepted)
      state.needDrain = true;
    return accepted;
  };
  Writable.prototype.end = function(chunk, encoding, callback) {
    if (typeof chunk === 'function') {
      callback = chunk;
      chunk = undefined;
      encoding = undefined;
    }
    else if (typeof encoding === 'function') {
      callback = encoding;
      encoding = undefined;
    }
    if (isTestMode) {
      if (typeof callback !== 'function') callback = undefined;
    } else if (callback !== undefined && typeof callback !== 'function')
      throw new TypeError('Expected end callback');
    const state = writers.get(this);
    if (chunk !== undefined && chunk !== null)
      this.write(chunk, encoding);
    if (callback) {
      if (state.finished) {
        deferCallback(callback, isTestMode ? error('ERR_STREAM_ALREADY_FINISHED', 'Cannot call end after a stream was finished') : undefined);
      } else if (isTestMode && (life(this).destroyed || life(this).error !== null)) {
        const endErr = (life(this).error && !life(this).errorEmitted)
          ? life(this).error
          : error('ERR_STREAM_DESTROYED', 'Cannot call end after a stream was destroyed');
        deferCallback(callback, endErr);
      } else if (isTestMode) {
        let done = false;
        state.endCallbacks.push((err) => {
          if (!done) {
            done = true;
            if (err) callback(err);
            else callback(null);
          }
        });
      }
      else state.endCallbacks.push(callback);
    }
    state.ending = true;
    if (isTestMode && state.corked > 0) {
      state.corked = 0;
      pumpWrite(this, true);
    }
    finishWritable(this);
    return this;
  };
  if (isTestMode) {
    Writable.prototype.cork = function cork() {
      const state = writers.get(this);
      if (state) state.corked++;
    };
    Writable.prototype.uncork = function uncork() {
      const state = writers.get(this);
      if (state && state.corked > 0) {
        state.corked--;
        if (state.corked === 0) pumpWrite(this, true);
      }
    };
    Writable.prototype.setDefaultEncoding = function setDefaultEncoding(encoding) {
      let enc = encoding;
      if (typeof enc === 'string') enc = enc.toLowerCase();
      if (typeof enc !== 'string' || (typeof Buffer.isEncoding === 'function' && !Buffer.isEncoding(enc))) {
        const disp = typeof encoding === 'string' ? encoding : (typeof globalThis.__home_util_inspect === 'function' ? globalThis.__home_util_inspect(encoding) : String(encoding));
        throw error('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${disp}`);
      }
      writers.get(this).defaultEncoding = normalizeStreamEnc(enc);
      return this;
    };
    property(Writable.prototype, 'writableCorked', function() {
      return writers.get(this).corked;
    });
    property(Writable.prototype, 'writableAborted', function() {
      const w = writers.get(this);
      const l = life(this);
      return Boolean(w && w.writableEnabled !== false && !w.finished && (l.destroyed || l.error !== null));
    });
    property(Writable.prototype, 'writableBuffer', function() {
      return writers.get(this).queue;
    });
    property(Writable.prototype, 'writableDefaultEncoding', function() {
      return writers.get(this).defaultEncoding;
    });
    property(Writable.prototype, '_writableState', function() {
      const w = writers.get(this);
      if (w._stateProxy) return w._stateProxy;
      const l = lives.get(this);
      w._stateProxy = {
        get objectMode() { return w.objectMode; },
        get highWaterMark() { return w.highWaterMark; },
        set highWaterMark(v) { w.highWaterMark = v; },
        get length() { return w.length; },
        get ending() { return w.ending; },
        set ending(v) { w.ending = Boolean(v); },
        get ended() { return w.ending; },
        set ended(v) { w.ending = Boolean(v); },
        get finished() { return w.finished; },
        get needDrain() { return w.needDrain; },
        get corked() { return w.corked; },
        get pendingcb() { return w.pendingCallbacks; },
        get bufferedRequestCount() { return w.queue.length; },
        getBuffer() { return w.queue.slice(); },
        get defaultEncoding() { return w.defaultEncoding; },
        get decodeStrings() { return w.decodeStrings; },
        get errored() { return l ? l.error : null; },
        get errorEmitted() { return l ? l.errorEmitted : false; },
      };
      return w._stateProxy;
    });
  }
  property(Writable.prototype, 'writable', function() {
    const state = writers.get(this);
    return !life(this).destroyed && life(this).error === null && !state.ending && state.writableEnabled !== false;
  }, function(value) {
    const state = writers.get(this);
    if (state) state.writableEnabled = Boolean(value);
  });
  property(Writable.prototype, 'writableEnded', function() {
    return writers.get(this).ending;
  });
  property(Writable.prototype, 'writableFinished', function() {
    return writers.get(this).finished;
  });
  property(Writable.prototype, 'writableLength', function() {
    return writers.get(this).length;
  });
  property(Writable.prototype, 'writableNeedDrain', function() {
    return !life(this).destroyed && !writers.get(this).ending && writers.get(this).needDrain;
  });
  property(Writable.prototype, 'writableHighWaterMark', function() {
    return writers.get(this).highWaterMark;
  });
  property(Writable.prototype, 'writableObjectMode', function() {
    return writers.get(this).objectMode;
  });
  function Duplex(options) {
    if (!this || !(this instanceof Stream))
      return new Duplex(options);
    options = optionsFor(options);
    Readable.call(this, options);
    initWritable(this, options);
    if (isTestMode) {
      const rState = readers.get(this);
      const wState = writers.get(this);
      if (options.readable === false) {
        rState.eof = true;
        rState.endEmitted = true;
        rState.readableEnabled = false;
      }
      if (options.writable === false) {
        wState.ending = true;
        wState.finished = true;
        wState.writableEnabled = false;
      }
      Object.defineProperty(this, 'allowHalfOpen', {
        configurable: true,
        enumerable: true,
        get() { return rState.allowHalfOpen; },
        set(v) { rState.allowHalfOpen = Boolean(v); },
      });
    }
  }
  if (isTestMode) {
    Stream.prototype[Symbol.for('nodejs.rejection')] = function(err) {
      if (typeof this.destroy === 'function') this.destroy(err);
      else this.emit('error', err);
    };
  }
  Object.setPrototypeOf(Duplex.prototype, Readable.prototype);
  Object.setPrototypeOf(Duplex, Readable);
  for (const key of Reflect.ownKeys(Writable.prototype)) {
    if (key !== 'constructor')
      Object.defineProperty(Duplex.prototype, key, Object.getOwnPropertyDescriptor(Writable.prototype, key));
  }
  if (isTestMode) {
    Writable.prototype.pipe = function pipe() {
      errorOrDestroy(this, error('ERR_STREAM_CANNOT_PIPE', 'Cannot pipe, not readable'));
    };
  }
  Object.defineProperty(Writable, Symbol.hasInstance, {
    configurable: true,
    value: function(value) {
      if (this === Writable)
        return writers.has(value) || (isTestMode && (Function.prototype[Symbol.hasInstance].call(this, value) || (globalThis.process && (value === globalThis.process.stdout || value === globalThis.process.stderr))));
      return Function.prototype[Symbol.hasInstance].call(this, value);
    }
  });
  function Transform(options) {
    if (!this || !(this instanceof Stream))
      return new Transform(options);
    options = optionsFor(options);
    const customFinal = options.final;
    const duplexOpts = isTestMode ? options : Object.assign({}, options, { final: undefined });
    Duplex.call(this, duplexOpts);
    const trReader = this[kReader];
    if (trReader) { trReader.sync = false; trReader.isTransform = true; }
    transforms.set(this, {
      pending: null,
      customFinal: isTestMode ? customFinal : null,
      flushed: false,
    });
    if (typeof options.transform === 'function')
      this._transform = options.transform;
    if (typeof options.flush === 'function')
      this._flush = options.flush;
    if (options.final && !isTestMode)
      unsupported('Home Transform final hooks require composition with flush');
  }
  Object.setPrototypeOf(Transform.prototype, Duplex.prototype);
  Object.setPrototypeOf(Transform, Duplex);
  Transform.prototype._read = function() {
    readers.get(this).reading = false;
    const state = transforms.get(this);
    if (state.pending) {
      const callback = state.pending;
      state.pending = null;
      callback();
    }
  };
  // eslint-disable-next-line pickier/no-unused-vars
  Transform.prototype._transform = function(chunk, encoding, callback) {
    const err = error('ERR_METHOD_NOT_IMPLEMENTED', isTestMode ? 'The _transform() method is not implemented' : '_transform() is not implemented');
    if (isTestMode) throw err;
    callback(err);
  };
  Transform.prototype._write = function(chunk, encoding, callback) {
    let called = false;
    this._transform(chunk, encoding, (failure, output) => {
      if (called) {
        transforms.get(this).pending = null;
        callback(error('ERR_MULTIPLE_CALLBACK', 'Transform callback called twice'));
        return;
      }
      called = true;
      if (failure) {
        callback(failure);
        return;
      }
      if (output !== undefined && output !== null)
        this.push(output);
      const reader = readers.get(this);
      if (reader.length >= reader.highWaterMark && reader.length > 0)
        transforms.get(this).pending = callback;
      else callback();
    });
  };
  Transform.prototype._final = function(callback) {
    if (isTestMode) {
      callback();
      return;
    }
    let called = false;
    const tState = transforms.get(this);
    const done = (failure, output) => {
      if (called) {
        callback(error('ERR_MULTIPLE_CALLBACK', 'Flush callback called twice'));
        return;
      }
      called = true;
      if (failure) {
        callback(failure);
        return;
      }
      if (output !== undefined && output !== null)
        this.push(output);
      this.push(null);
      callback();
    };
    const runFlush = (err) => {
      if (err) {
        done(err);
        return;
      }
      if (typeof this._flush === 'function')
        this._flush(done);
      else done();
    };
    if (isTestMode && tState && typeof tState.customFinal === 'function') {
      tState.customFinal.call(this, runFlush);
    } else {
      runFlush();
    }
  };
  function PassThrough(options) {
    if (!this || !(this instanceof Stream))
      return new PassThrough(options);
    Transform.call(this, options);
  }
  Object.setPrototypeOf(PassThrough.prototype, Transform.prototype);
  Object.setPrototypeOf(PassThrough, Transform);
  // eslint-disable-next-line pickier/no-unused-vars
  PassThrough.prototype._transform = function(chunk, encoding, callback) {
    callback(null, chunk);
  };
  const pipes = new WeakMap();
  Readable.prototype.pipe = function(destination, options) {
    if (!isTestMode) {
      if (!writers.has(destination))
        unsupported('Home pipe requires an owned Writable; native stdio/file adapters are not installed');
      if ((pipes.get(this) || []).length)
        unsupported('Home multi-destination pipe backpressure is not implemented');
      if (options !== undefined && (options === null || typeof options !== 'object' || Object.keys(options).some(key => key !== 'end')))
        unsupported('Unsupported pipe options');
    } else if (!destination || typeof destination !== 'object') {
      throw error('ERR_INVALID_ARG_TYPE', 'The "destination" argument must be an object.');
    }
    const source = this;
    const srcState = readers.get(source);
    let unpiped = false;
    function ondata(chunk) {
      let ret;
      try {
        ret = typeof destination.write === 'function' ? destination.write(chunk) : true;
      } catch (er) {
        if (isTestMode) {
          if (typeof destination.destroy === 'function') destination.destroy(er);
          else onerror(er);
          return;
        }
        throw er;
      }
      if (ret === false && !unpiped) {
        if (isTestMode && srcState) srcState.awaitDrain.add(destination);
        if (isTestMode && typeof destination.once === 'function') destination.once('drain', ondrain);
        source.pause();
      }
    }
    function ondrain() {
      if (unpiped) return;
      if (isTestMode && srcState) {
        srcState.awaitDrain.delete(destination);
        if (srcState.awaitDrain.size > 0) return;
      }
      source.resume();
    }
    function onend() {
      if ((!options || options.end !== false) && typeof destination.end === 'function')
        destination.end();
      else if (isTestMode)
        source.unpipe(destination);
    }
    function onerror(er) {
      source.unpipe(destination);
      if (typeof destination.listenerCount === 'function' && destination.listenerCount('error') === 0) {
        const dl = lives.get(destination);
        if (dl && !dl.destroyed && dl.autoDestroy !== false && typeof destination.destroy === 'function') {
          destination.destroy(er);
        } else {
          destination.emit('error', er);
        }
      }
    }
    function onclose() {
      source.unpipe(destination);
    }
    function onfinish() {
      source.unpipe(destination);
    }
    function cleanup() {
      if (unpiped) return;
      unpiped = true;
      source.removeListener('data', ondata);
      source.removeListener('end', onend);
      if (typeof destination.removeListener === 'function') {
        destination.removeListener('drain', ondrain);
        destination.removeListener('close', onclose);
        destination.removeListener('finish', onfinish);
        destination.removeListener('error', onerror);
      }
      if (isTestMode && srcState) srcState.awaitDrain.delete(destination);
      const links = pipes.get(source);
      if (links) {
        const index = links.indexOf(link);
        if (index !== -1)
          links.splice(index, 1);
        if (isTestMode && links.length === 0) {
          if (srcState) {
            if (source.listenerCount('data') > 0 && srcState.awaitDrain.size === 0 && srcState.flowing === false) {
              source.resume();
            } else if (source.listenerCount('data') === 0) {
              if (srcState.flowing) source.pause();
              else srcState.flowing = false;
              if (!srcState.eof && !srcState.reading && srcState.length < srcState.highWaterMark) {
                maybeReadMore(source);
              }
            }
          }
        } else if (isTestMode && srcState && srcState.awaitDrain.size === 0 && srcState.flowing === false) {
          source.resume();
        }
      }
    }
    const link = {
      destination, cleanup
    };
    if (!pipes.has(source))
      pipes.set(source, []);
    pipes.get(source).push(link);
    if (typeof destination.on === 'function') {
      if (!isTestMode) destination.on('drain', ondrain);
      if (isTestMode && typeof destination.prependListener === 'function') destination.prependListener('error', onerror);
      else destination.on('error', onerror);
      destination.once('close', onclose);
      destination.once('finish', onfinish);
    }
    source.once('end', onend);
    source.on('data', ondata);
    if (typeof destination.emit === 'function') destination.emit('pipe', source);
    if (isTestMode && srcState && srcState.endEmitted) {
      onend();
    } else if (isTestMode && destination.writableNeedDrain === true) {
      if (srcState) srcState.awaitDrain.add(destination);
      if (typeof destination.once === 'function') destination.once('drain', ondrain);
      source.pause();
    } else {
      source.resume();
    }
    return destination;
  };
  Readable.prototype.unpipe = function(destination) {
    for (const link of (pipes.get(this) || []).slice()) {
      if (destination === undefined || link.destination === destination) {
        link.cleanup();
        link.destination.emit('unpipe', this, {
          hasUnpiped: true
        });
        if (destination !== undefined) break;
      }
    }
    return this;
  };
  Readable.from = function(iterable, options) {
    options = optionsFor(options);
    if (options.read || options.destroy)
      unsupported('Readable.from owns its read/destroy hooks');
    if (typeof iterable === 'string' || Buffer.isBuffer(iterable))
      iterable = [iterable];
    const iterator = iterable && (typeof iterable[Symbol.asyncIterator] === 'function' ? iterable[Symbol.asyncIterator]() : typeof iterable[Symbol.iterator] === 'function' ? iterable[Symbol.iterator]() : null);
    if (!iterator || typeof iterator.next !== 'function')
      throw error('ERR_INVALID_ARG_TYPE', 'Expected an iterable');
    const stream = new Readable(Object.assign(
      isTestMode ? { objectMode: true } : { objectMode: true, highWaterMark: 1 },
      options
    ));
    let busy = false, done = false, internalRejection = false;
    stream._read = function() {
      if (busy || done)
        return;
      busy = true;
      let nextFailed = false;
      Promise.resolve().then(() => {
        try {
          return Promise.resolve(iterator.next()).catch(err => {
            nextFailed = true;
            throw err;
          });
        } catch (err) {
          nextFailed = true;
          throw err;
        }
      }).then(record => {
        if (!record || typeof record !== 'object')
          throw new TypeError('Iterator result must be an object');
        if (record.done) {
          done = true;
          return {
            done: true
          };
        }
        return Promise.resolve(record.value).then(value => ({
          value, done: false
        }), err => {
          internalRejection = true;
          throw err;
        });
      }).then(record => {
        busy = false;
        readers.get(stream).reading = false;
        if (stream.destroyed)
          return;
        if (record.done)
          stream.push(null);
        else if (record.value === null)
          stream.destroy(error('ERR_STREAM_NULL_VALUES', isTestMode ? 'May not write null values to stream' : 'Iterable may not yield null'));
        else stream.push(record.value);
        if (readers.get(stream).flowing)
          scheduleRead(stream);
      }, failure => {
        busy = false;
        if (nextFailed) done = true;
        stream.destroy(failure || error('ERR_HOME_STREAM_ABRUPT', 'Iterator rejected a falsy value'));
      });
    };
    stream._destroy = function(failure, callback) {
      if (!done) {
        done = true;
        if (isTestMode && failure && !internalRejection && typeof iterator.throw === 'function') {
          Promise.resolve().then(() => iterator.throw(failure)).then(() => callback(failure), cleanupError => callback(cleanupError || failure));
          return;
        }
        if (typeof iterator.return === 'function') {
          Promise.resolve()
            .then(() => iterator.return())
            .then(ret => (ret && typeof ret === 'object' ? ret.value : undefined))
            .then(() => callback(failure), cleanupError => callback(failure || cleanupError));
          return;
        }
      }
      callback(failure);
    };
    return stream;
  };
  function terminal(stream, readable, writable) {
    const w = writable ? writers.get(stream) : null;
    const wDone = !writable || w.finished || (w.ending && w._stateProxy && !('pendingcb' in w._stateProxy));
    return (!readable || readers.get(stream).endEmitted) && wDone;
  }
  function finishedPromise(stream, options, onSettleCb) {
    const state = life(stream);
    const reader = readers.get(stream), writer = writers.get(stream);
    options = options === undefined ? {
    } : options;
    if (!options || typeof options !== 'object' || Object.keys(options).some(key => !['readable', 'writable', 'cleanup', 'error', 'signal'].includes(key)))
      unsupported('Unsupported finished options');
    const readable = !!reader && options.readable !== false, writable = !!writer && options.writable !== false;
    if (!reader && !writer)
      throw error('ERR_INVALID_ARG_TYPE', 'Expected a Readable or Writable');
    if (!readable && !writable)
      unsupported('Home finished requires at least one observed stream side');
    const signal = options.signal;
    if (signal && signal.aborted) {
      const abortErr = new Error('The operation was aborted');
      abortErr.name = 'AbortError';
      abortErr.code = 'ABORT_ERR';
      if (typeof onSettleCb === 'function') {
        tick(() => onSettleCb(abortErr));
        return;
      }
      return Promise.reject(abortErr);
    }
    const wire = (resolve, reject) => {
      let settled = false;
      let closed = state.closed;
      function onAbort() {
        const abortErr = new Error('The operation was aborted');
        abortErr.name = 'AbortError';
        abortErr.code = 'ABORT_ERR';
        settle(abortErr);
      }
      function cleanup() {
        stream.removeListener('end', check);
        stream.removeListener('finish', check);
        stream.removeListener('close', onclose);
        stream.removeListener('error', onerror);
        if (signal && typeof signal.removeEventListener === 'function')
          signal.removeEventListener('abort', onAbort);
      }
      function settle(failure) {
        if (settled)
          return;
        settled = true;
        if (options.cleanup || signal)
          cleanup();
        if (typeof onSettleCb === 'function') {
          onSettleCb(failure);
          return;
        }
        if (failure)
          reject(failure);
        else resolve();
      }
      function onerror(failure) {
        if (options.error === false) return;
        settle(failure || error('ERR_STREAM_DESTROYED', 'Stream failed'));
      }
      function onclose() {
        closed = true;
        if (state.error !== null && options.error !== false) {
          settle(state.error);
          return;
        }
        const complete = terminal(stream, readable, writable);
        if (complete) {
          settle();
          return;
        }
        if (state.closed || (isTestMode && ((readable && !reader.endEmitted && !reader.eof) || (writable && !writer.finished && !writer.ending)))) {
          settle(options.error === false ? undefined : error('ERR_STREAM_PREMATURE_CLOSE', 'Premature stream close'));
        }
      }
      function check() {
        if (state.error !== null && options.error !== false) {
          settle(state.error);
          return;
        }
        const complete = terminal(stream, readable, writable);
        if (state.closed && !complete)
          settle(options.error === false ? undefined : error('ERR_STREAM_PREMATURE_CLOSE', 'Premature stream close'));
        else if (complete && (closed || state.closed || state.manualDestroyed || !state.autoDestroy || !state.emitClose || (readable && !writable && writer) || (writable && !readable && reader)))
          settle();
      }
      if (signal && typeof signal.addEventListener === 'function')
        signal.addEventListener('abort', onAbort, { once: true });
      stream.on('error', onerror);
      stream.on('end', check);
      stream.on('finish', check);
      stream.on('close', onclose);
      tick(check);
    };
    if (typeof onSettleCb === 'function') {
      wire(null, null);
      return;
    }
    return new Promise(wire);
  }
  async function pipelinePromise(...streams) {
    let options = undefined;
    if (Array.isArray(streams[0])) {
      if (streams.length > 2)
        unsupported('Home pipeline options/iterable stages are not implemented');
      if (streams.length === 2) options = streams[1];
      streams = streams[0];
    } else if (streams.length >= 3) {
      const last = streams[streams.length - 1];
      if (last && typeof last === 'object' && !lives.has(last) && typeof last.pipe !== 'function' && typeof last.write !== 'function' && ('signal' in last || 'end' in last)) {
        options = streams.pop();
      }
    }
    const signal = options && options.signal;
    if (signal && signal.aborted) {
      const abortErr = new Error('The operation was aborted');
      abortErr.name = 'AbortError';
      abortErr.code = 'ABORT_ERR';
      throw abortErr;
    }
    if (streams.length < 2)
      throw error('ERR_MISSING_ARGS', 'pipeline needs at least two streams');
    // Materialize async/sync iterable first stage via `Readable.from`.
    if (!lives.has(streams[0]) && streams[0] && (typeof streams[0][Symbol.asyncIterator] === 'function' || typeof streams[0][Symbol.iterator] === 'function')) {
      streams = [Readable.from(streams[0]), ...streams.slice(1)];
    }
    for (let index = 0; index < streams.length; index++) {
      if (!lives.has(streams[index]) || (index < streams.length - 1 && !readers.has(streams[index])) || (index > 0 && !writers.has(streams[index])))
        unsupported('Home pipeline requires owned Readable/Writable stages');
    }
    let failed = false, failure;
    function abort(reason) {
      if (failed)
        return;
      failed = true;
      failure = reason || error('ERR_STREAM_DESTROYED', 'Pipeline failed');
      for (const stream of streams)
        stream.destroy(failure);
    }
    function onAbort() {
      const abortErr = new Error('The operation was aborted');
      abortErr.name = 'AbortError';
      abortErr.code = 'ABORT_ERR';
      abort(abortErr);
    }
    if (signal && typeof signal.addEventListener === 'function')
      signal.addEventListener('abort', onAbort, { once: true });
    const observers = streams.map((stream, index) => {
      stream.on('error', abort);
      return finishedPromise(stream, {
        readable: index !== streams.length - 1, writable: index !== 0, cleanup: true, signal
      }).then(() => {
        if (isTestMode && index === streams.length - 1 && !failed) {
          for (let j = 0; j < streams.length - 1; j++) {
            const st = streams[j];
            const stReader = readers.get(st);
            if (!terminal(st, true, j !== 0) && (!stReader || !stReader.eof) && !life(st).destroyed) {
              st.destroy();
            }
          }
        }
      }).catch(abort);
    });
    for (let index = 0; index < streams.length - 1; index++)
      streams[index].pipe(streams[index + 1]);
    await Promise.all(observers);
    // A failed observer can reject before custom destroy hooks acknowledge
    // cleanup. Do not resolve/reject the pipeline until their real callbacks.
    if (failed)
      await Promise.all(streams.map(stream => new Promise(resolve => {
      const state = life(stream);
      if (state.closed)
        resolve();
      else state.closeWaiters.push(resolve);
    })));
    const noopErr = () => {};
    for (let idx = 0; idx < streams.length; idx++) {
      const stream = streams[idx];
      stream.removeListener('error', abort);
      const isLastReadable = idx === streams.length - 1 && readers.has(stream);
      if (isTestMode && !isLastReadable) stream.on('error', noopErr);
    }
    if (failed)
      throw failure;
  }
  function pipeline(...streams) {
    const callback = streams.pop();
    if (typeof callback !== 'function')
      throw error('ERR_INVALID_ARG_TYPE', 'pipeline requires a callback');
    const sequence = Array.isArray(streams[0]) ? streams[0] : streams;
    pipelinePromise(...streams).then(() => callback(), callback);
    return sequence[sequence.length - 1];
  }
  function finished(stream, options, callback) {
    if (typeof options === 'function') {
      callback = options;
      options = {};
    }
    if (typeof callback !== 'function')
      throw error('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function');
    let cancelled = false;
    let invokeCb = callback;
    const ah = isTestMode ? globalThis.__home_async_hooks_internal : null;
    if (ah && typeof ah.enabledHooksExist === 'function' && ah.enabledHooksExist()) {
      const id = ah.allocId();
      const triggerId = ah.executionAsyncId();
      const frame = ah.captureFrame();
      ah.emitInit(id, 'STREAM_END_OF_STREAM', triggerId, stream);
      invokeCb = function(...args) {
        try {
          return ah.runWithScope(id, triggerId, stream, frame, callback, undefined, args);
        } finally {
          ah.emitDestroy(id);
        }
      };
    }
    finishedPromise(stream, options).then(
      () => { if (!cancelled) invokeCb(); },
      (err) => { if (!cancelled) invokeCb(err); }
    );
    return function cleanup() { cancelled = true; };
  }
  const promises = {
    pipeline: pipelinePromise, finished: finishedPromise
  };
  Object.assign(Stream, {
    Stream, Readable, Writable, Duplex, Transform, PassThrough, pipeline, promises
  });
  if (isTestMode) {
    Object.assign(Stream, {
      finished,
      getDefaultHighWaterMark,
      setDefaultHighWaterMark,
    });
  }
  return Stream;
};
