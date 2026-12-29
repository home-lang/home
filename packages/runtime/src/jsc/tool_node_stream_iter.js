// Lazy-loaded node:stream/iter and node:zlib/iter compatibility module.
globalThis.__home_tool_init_stream_iter = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr } = deps;
      const toStreamable = Symbol.for('Stream.toStreamable');
    const toAsyncStreamable = Symbol.for('Stream.toAsyncStreamable');
    const broadcastProtocol = Symbol.for('Stream.broadcastProtocol');
    const shareProtocol = Symbol.for('Stream.shareProtocol');
    const shareSyncProtocol = Symbol.for('Stream.shareSyncProtocol');
    const drainableProtocol = Symbol.for('Stream.drainableProtocol');

    const textEncoder = new TextEncoder();

    function siAbortErr(signal) {
      if (signal && signal.reason !== undefined) {
        return signal.reason;
      }
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      err.code = 'ABORT_ERR';
      return err;
    }

    function validateSiSignal(signal) {
      if (signal === undefined) return undefined;
      if (!signal || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      return signal;
    }

    function validateSiHwm(hwm, fallback = 4) {
      if (hwm === undefined) return fallback;
      if (typeof hwm !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.highWaterMark" property must be of type number.', TypeError);
      }
      if (!Number.isInteger(hwm) || hwm > Number.MAX_SAFE_INTEGER) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.highWaterMark" is out of range. Received ${hwm}`, RangeError);
      }
      return hwm < 1 ? 1 : hwm;
    }

    function validateSiBackpressure(bp) {
      if (bp === undefined) return 'strict';
      if (bp !== 'strict' && bp !== 'block' && bp !== 'drop-oldest' && bp !== 'drop-newest') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The property "options.backpressure" must be one of 'strict', 'block', 'drop-oldest', or 'drop-newest'. Received '${bp}'`, TypeError);
      }
      return bp;
    }

    function validateSiLimit(limit) {
      if (limit === undefined) return Infinity;
      if (typeof limit !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.limit" property must be of type number.', TypeError);
      }
      if (!Number.isFinite(limit) || limit < 0 || !Number.isInteger(limit)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.limit" is out of range. Received ${limit}`, RangeError);
      }
      return limit;
    }

    function isABLike(val) {
      if (!val || typeof val !== 'object') return false;
      const tag = Object.prototype.toString.call(val);
      return tag === '[object ArrayBuffer]' || tag === '[object SharedArrayBuffer]';
    }

    function isSharedAB(buf) {
      if (!buf || typeof buf !== 'object') return false;
      return Object.prototype.toString.call(buf) === '[object SharedArrayBuffer]';
    }

    function encodeSiChunk(val) {
      if (typeof val === 'string') return textEncoder.encode(val);
      if (ArrayBuffer.isView(val)) {
        if (Buffer.isBuffer(val) && !isSharedAB(val.buffer)) return val;
        const view = new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
        if (isSharedAB(val.buffer)) {
          const copy = new Uint8Array(view.byteLength);
          copy.set(view);
          return copy;
        }
        return view;
      }
      if (isABLike(val)) {
        const view = new Uint8Array(val);
        if (isSharedAB(val)) {
          const copy = new Uint8Array(view.byteLength);
          copy.set(view);
          return copy;
        }
        return view;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Chunk must be a string, Uint8Array, ArrayBuffer, or ArrayBufferView.', TypeError);
    }

    function encodeWriterChunk(val) {
      if (typeof val === 'string') return textEncoder.encode(val);
      if (ArrayBuffer.isView(val) && Object.prototype.toString.call(val) === '[object Uint8Array]') {
        const view = new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
        if (isSharedAB(val.buffer)) {
          const copy = new Uint8Array(view.byteLength);
          copy.set(view);
          return copy;
        }
        return view;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Chunk must be a string or Uint8Array.', TypeError);
    }

    function isTransformArg(arg) {
      return typeof arg === 'function' || (arg !== null && typeof arg === 'object' && typeof arg.transform === 'function');
    }

    function isOptionsObj(arg) {
      if (arg === null || typeof arg !== 'object' || Array.isArray(arg)) return false;
      if (isTransformArg(arg) || ArrayBuffer.isView(arg) || isABLike(arg)) return false;
      if (typeof arg[toStreamable] === 'function' || typeof arg[toAsyncStreamable] === 'function') return false;
      if (typeof arg[Symbol.asyncIterator] === 'function' || typeof arg[Symbol.iterator] === 'function') return false;
      return true;
    }

    function flattenSyncInput(input, out, depth = 0) {
      if (depth > 32) throw nodeErr('ERR_OUT_OF_RANGE', 'Maximum recursion depth exceeded', RangeError);
      if (input === null || input === undefined) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Input cannot be null or undefined.', TypeError);
      }
      if (typeof input === 'string' || ArrayBuffer.isView(input) || isABLike(input)) {
        const u8 = encodeSiChunk(input);
        if (u8.byteLength > 0) out.push(u8);
        return;
      }
      if (typeof input === 'object' && typeof input[toStreamable] === 'function') {
        flattenSyncInput(input[toStreamable](), out, depth + 1);
        return;
      }
      if (typeof input === 'object' && typeof input[Symbol.iterator] === 'function') {
        for (const item of input) {
          flattenSyncInput(item, out, depth + 1);
        }
        return;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Input must be a string, ArrayBuffer, ArrayBufferView, iterable, or implement Stream.toStreamable.', TypeError);
    }

    function fromSync(input) {
      if (input === null || input === undefined) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Input cannot be null or undefined.', TypeError);
      }
      if (typeof input !== 'string' && !ArrayBuffer.isView(input) && !isABLike(input) &&
          !(typeof input === 'object' && (typeof input[toStreamable] === 'function' || typeof input[Symbol.iterator] === 'function'))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid input for fromSync().', TypeError);
      }
      return {
        *[Symbol.iterator]() {
          const chunks = [];
          flattenSyncInput(input, chunks, 0);
          for (let i = 0; i < chunks.length; i += 128) {
            yield chunks.slice(i, i + 128);
          }
        },
      };
    }

    async function flattenAsyncInput(input, emitBatch, depth = 0) {
      if (depth > 32) throw nodeErr('ERR_OUT_OF_RANGE', 'Maximum recursion depth exceeded', RangeError);
      if (input === null || input === undefined) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Input cannot be null or undefined.', TypeError);
      }
      if (typeof input === 'object' && typeof input.then === 'function') {
        const resolved = await input;
        await flattenAsyncInput(resolved, emitBatch, depth + 1);
        return;
      }
      if (typeof input === 'string' || ArrayBuffer.isView(input) || isABLike(input)) {
        const u8 = encodeSiChunk(input);
        if (u8.byteLength > 0) await emitBatch([u8]);
        return;
      }
      if (typeof input === 'object' && typeof input[toAsyncStreamable] === 'function') {
        await flattenAsyncInput(await input[toAsyncStreamable](), emitBatch, depth + 1);
        return;
      }
      if (typeof input === 'object' && typeof input[toStreamable] === 'function') {
        await flattenAsyncInput(input[toStreamable](), emitBatch, depth + 1);
        return;
      }
      // Web ReadableStream
      if (typeof input === 'object' && typeof input.getReader === 'function') {
        const reader = input.getReader();
        try {
          while (true) {
            const { done, value } = await reader.read();
            if (done) break;
            if (value !== undefined) {
              const u8 = encodeSiChunk(value);
              if (u8.byteLength > 0) await emitBatch([u8]);
            }
          }
        } finally {
          try {
            reader.releaseLock();
            if (reader.closed && typeof reader.closed.catch === 'function') {
              reader.closed.catch(() => {});
            }
          } catch {}
        }
        return;
      }
      if (typeof input === 'object' && typeof input[Symbol.asyncIterator] === 'function') {
        for await (const item of input) {
          if (Array.isArray(item)) {
            const batch = [];
            for (const sub of item) {
              if (typeof sub === 'string' || ArrayBuffer.isView(sub) || isABLike(sub)) {
                const u8 = encodeSiChunk(sub);
                if (u8.byteLength > 0) batch.push(u8);
              } else {
                if (batch.length > 0) { await emitBatch(batch.splice(0)); }
                await flattenAsyncInput(sub, emitBatch, depth + 1);
              }
            }
            if (batch.length > 0) await emitBatch(batch);
          } else {
            await flattenAsyncInput(item, emitBatch, depth + 1);
          }
        }
        return;
      }
      if (typeof input === 'object' && typeof input[Symbol.iterator] === 'function') {
        const batch = [];
        for (const item of input) {
          if (typeof item === 'string' || ArrayBuffer.isView(item) || isABLike(item)) {
            const u8 = encodeSiChunk(item);
            if (u8.byteLength > 0) {
              batch.push(u8);
              if (batch.length >= 128) await emitBatch(batch.splice(0));
            }
          } else {
            if (batch.length > 0) { await emitBatch(batch.splice(0)); }
            await flattenAsyncInput(item, emitBatch, depth + 1);
          }
        }
        if (batch.length > 0) await emitBatch(batch);
        return;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid input for from().', TypeError);
    }

    const kValidatedSource = Symbol('kValidatedSource');
    function from(input) {
      if (input === null || input === undefined) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Input cannot be null or undefined.', TypeError);
      }
      if (typeof input === 'object' && input[kValidatedSource] === true) {
        return input;
      }
      if (typeof input === 'object' && typeof input[toAsyncStreamable] === 'function' && input[toAsyncStreamable].name === 'readableToAsyncStreamable') {
        const converted = input[toAsyncStreamable]();
        if (converted && typeof converted === 'object' && converted[kValidatedSource] === true) {
          return converted;
        }
      }
      if (typeof input !== 'string' && !ArrayBuffer.isView(input) && !isABLike(input) &&
          !(typeof input === 'object' && (typeof input.then === 'function' || typeof input.getReader === 'function' ||
            typeof input[toAsyncStreamable] === 'function' || typeof input[toStreamable] === 'function' ||
            typeof input[Symbol.asyncIterator] === 'function' || typeof input[Symbol.iterator] === 'function'))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid input for from().', TypeError);
      }
      return {
        async *[Symbol.asyncIterator]() {
          const queue = [];
          let resolveWait = null;
          let resolveDrain = null;
          let done = false;
          let cancelled = false;
          let err = null;
          const wake = () => { if (resolveWait) { const fn = resolveWait; resolveWait = null; fn(); } };
          const wakeDrain = () => { if (resolveDrain) { const fn = resolveDrain; resolveDrain = null; fn(); } };
          const producer = (async () => {
            try {
              await flattenAsyncInput(input, async (batch) => {
                if (cancelled) return;
                if (batch && batch.length > 0) {
                  queue.push(batch);
                  wake();
                  if (queue.length >= 2 && !cancelled) {
                    await new Promise((r) => { resolveDrain = r; });
                  }
                }
              }, 0);
            } catch (e) {
              err = e;
            } finally {
              done = true;
              wake();
            }
          })();
          producer.catch(() => {});
          try {
            while (true) {
              if (queue.length > 0) {
                const nextBatch = queue.shift();
                wakeDrain();
                yield nextBatch;
                continue;
              }
              if (err !== null) throw err;
              if (done) break;
              await new Promise((r) => { resolveWait = r; });
            }
          } finally {
            cancelled = true;
            wakeDrain();
          }
        },
      };
    }

    function normalizeTransformOutputSync(val) {
      if (val === null || val === undefined) return [];
      if (typeof val === 'string' || ArrayBuffer.isView(val) || isABLike(val)) {
        const u8 = encodeSiChunk(val);
        return u8.byteLength > 0 ? [u8] : [];
      }
      if (Array.isArray(val)) {
        const out = [];
        for (const item of val) {
          if (item === null || item === undefined) continue;
          const u8 = encodeSiChunk(item);
          if (u8.byteLength > 0) out.push(u8);
        }
        return out;
      }
      if (typeof val === 'object' && typeof val[Symbol.iterator] === 'function') {
        const out = [];
        for (const item of val) {
          const sub = normalizeTransformOutputSync(item);
          for (let i = 0; i < sub.length; i++) out.push(sub[i]);
        }
        return out;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid transform output chunk.', TypeError);
    }

    async function normalizeTransformOutputAsync(val, emit) {
      if (val === null || val === undefined) return;
      if (typeof val === 'string' || ArrayBuffer.isView(val) || isABLike(val)) {
        const u8 = encodeSiChunk(val);
        if (u8.byteLength > 0) emit([u8]);
        return;
      }
      if (Array.isArray(val)) {
        const out = [];
        for (const item of val) {
          if (item === null || item === undefined) continue;
          const u8 = encodeSiChunk(item);
          if (u8.byteLength > 0) out.push(u8);
        }
        if (out.length > 0) emit(out);
        return;
      }
      if (typeof val === 'object' && typeof val[Symbol.asyncIterator] === 'function') {
        for await (const item of val) {
          await normalizeTransformOutputAsync(item, emit);
        }
        return;
      }
      if (typeof val === 'object' && typeof val[Symbol.iterator] === 'function') {
        for (const item of val) {
          await normalizeTransformOutputAsync(item, emit);
        }
        return;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid transform output chunk.', TypeError);
    }

    function applyTransformSync(source, tr) {
      if (typeof tr === 'function') {
        return {
          *[Symbol.iterator]() {
            for (const batch of source) {
              const out = normalizeTransformOutputSync(tr(batch, {}));
              if (out.length > 0) yield out;
            }
            const flush = normalizeTransformOutputSync(tr(null, {}));
            if (flush.length > 0) yield flush;
          },
        };
      }
      // Stateful { transform(src, opts) }
      const srcWithNull = {
        *[Symbol.iterator]() {
          for (const batch of source) yield batch;
          yield null;
        },
      };
      return {
        *[Symbol.iterator]() {
          const res = tr.transform(srcWithNull, {});
          if (res && typeof res[Symbol.iterator] === 'function') {
            for (const item of res) {
              const out = normalizeTransformOutputSync(item);
              if (out.length > 0) yield out;
            }
          }
        },
      };
    }

    function pullSync(source, ...transforms) {
      if (!source || typeof source[Symbol.iterator] !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be a sync iterable.', TypeError);
      }
      for (let i = 0; i < transforms.length; i++) {
        if (!isTransformArg(transforms[i])) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `Transform at index ${i} must be a function or transform object.`, TypeError);
        }
      }
      let current = {
        *[Symbol.iterator]() {
          for (const batch of source) {
            const norm = normalizeTransformOutputSync(batch);
            if (norm.length > 0) yield norm;
          }
        },
      };
      for (let i = 0; i < transforms.length; i++) {
        current = applyTransformSync(current, transforms[i]);
      }
      return current;
    }

    function applyTransformAsync(source, tr, signal) {
      if (typeof tr === 'function') {
        return {
          async *[Symbol.asyncIterator]() {
            for await (const batch of source) {
              if (signal && signal.aborted) throw siAbortErr(signal);
              const res = await tr(batch, { signal });
              const outBatches = [];
              await normalizeTransformOutputAsync(res, (b) => outBatches.push(b));
              for (const b of outBatches) yield b;
            }
            if (signal && signal.aborted) throw siAbortErr(signal);
            const flush = await tr(null, { signal });
            const flushBatches = [];
            await normalizeTransformOutputAsync(flush, (b) => flushBatches.push(b));
            for (const b of flushBatches) yield b;
          },
        };
      }
      return {
        async *[Symbol.asyncIterator]() {
          const srcWithNull = {
            async *[Symbol.asyncIterator]() {
              for await (const batch of source) yield batch;
              yield null;
            },
          };
          const res = await tr.transform(srcWithNull, { signal });
          if (res && typeof res[Symbol.asyncIterator] === 'function') {
            for await (const item of res) {
              if (item === null || item === undefined) continue;
              const outBatches = [];
              await normalizeTransformOutputAsync(item, (b) => outBatches.push(b));
              for (const b of outBatches) yield b;
            }
          } else if (res && typeof res[Symbol.iterator] === 'function') {
            for (const item of res) {
              if (item === null || item === undefined) continue;
              const out = normalizeTransformOutputSync(item);
              if (out.length > 0) yield out;
            }
          }
        },
      };
    }

    function pull(source, ...rest) {
      if (!source || (typeof source[Symbol.asyncIterator] !== 'function' && typeof source[Symbol.iterator] !== 'function' && typeof source[toAsyncStreamable] !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be an iterable or async iterable.', TypeError);
      }
      const actualSource = (typeof source[toAsyncStreamable] === 'function' && typeof source[Symbol.asyncIterator] !== 'function')
        ? source[toAsyncStreamable]()
        : (typeof source[toAsyncStreamable] === 'function' ? source[toAsyncStreamable]() : source);
      let opts = {};
      let transforms = rest;
      if (rest.length > 0 && isOptionsObj(rest[rest.length - 1])) {
        opts = rest[rest.length - 1];
        transforms = rest.slice(0, -1);
      }
      const userSignal = validateSiSignal(opts.signal);
      for (let i = 0; i < transforms.length; i++) {
        if (!isTransformArg(transforms[i])) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `Transform at index ${i} must be a function or transform object.`, TypeError);
        }
      }
      return {
        async *[Symbol.asyncIterator]() {
          if (userSignal && userSignal.aborted) throw siAbortErr(userSignal);
          const ac = new AbortController();
          const safeAbort = (reason) => {
            try {
              ac.abort(reason);
            } catch (abortErr) {
              const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                ? globalThis.process.nextTick
                : queueMicrotask;
              sched(() => { throw abortErr; });
            }
          };
          const onUserAbort = () => safeAbort(siAbortErr(userSignal));
          if (userSignal) userSignal.addEventListener('abort', onUserAbort, { once: true });
          const baseSource = {
            async *[Symbol.asyncIterator]() {
              try {
                for await (const batch of actualSource) {
                  if (ac.signal.aborted) throw siAbortErr(ac.signal);
                  const norm = normalizeTransformOutputSync(batch);
                  if (norm.length > 0) yield norm;
                }
              } catch (err) {
                safeAbort(err);
                throw err;
              }
            },
          };
          let current = baseSource;
          for (let i = 0; i < transforms.length; i++) {
            current = applyTransformAsync(current, transforms[i], ac.signal);
          }
          let finished = false;
          try {
            for await (const batch of current) {
              if (ac.signal.aborted) throw siAbortErr(ac.signal);
              yield batch;
              if (ac.signal.aborted) throw siAbortErr(ac.signal);
            }
            if (ac.signal.aborted) throw siAbortErr(ac.signal);
            finished = true;
          } catch (err) {
            if (!ac.signal.aborted) {
              safeAbort(err);
            }
            throw err;
          } finally {
            if (!finished && !ac.signal.aborted) {
              safeAbort();
            }
            if (userSignal) userSignal.removeEventListener('abort', onUserAbort);
          }
        },
      };
    }

    function bytesSync(source, options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const limit = validateSiLimit(options ? options.limit : undefined);
      const chunks = [];
      let total = 0;
      let singleUnpooledBuf = null;
      for (const batch of source) {
        const list = Array.isArray(batch) ? batch : [batch];
        for (let i = 0; i < list.length; i++) {
          const rawItem = list[i];
          const u8 = encodeSiChunk(rawItem);
          total += u8.byteLength;
          if (total > limit) {
            throw nodeErr('ERR_OUT_OF_RANGE', `Stream exceeded byte limit of ${limit}`, RangeError);
          }
          if (chunks.length === 0 && Buffer.isBuffer(rawItem) && rawItem.byteLength >= 4096 && rawItem.byteOffset === 0 && rawItem.byteLength === rawItem.buffer.byteLength) {
            singleUnpooledBuf = rawItem;
          } else {
            singleUnpooledBuf = null;
          }
          chunks.push(u8);
        }
      }
      if (chunks.length === 1 && singleUnpooledBuf) return singleUnpooledBuf;
      const out = new Uint8Array(total);
      let off = 0;
      for (let i = 0; i < chunks.length; i++) {
        out.set(chunks[i], off);
        off += chunks[i].byteLength;
      }
      return out;
    }

    async function bytes(source, options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const limit = validateSiLimit(options ? options.limit : undefined);
      const signal = validateSiSignal(options ? options.signal : undefined);
      if (signal && signal.aborted) throw siAbortErr(signal);
      const chunks = [];
      let total = 0;
      for await (const batch of source) {
        if (signal && signal.aborted) throw siAbortErr(signal);
        const list = Array.isArray(batch) ? batch : [batch];
        for (let i = 0; i < list.length; i++) {
          const u8 = encodeSiChunk(list[i]);
          total += u8.byteLength;
          if (total > limit) {
            throw nodeErr('ERR_OUT_OF_RANGE', `Stream exceeded byte limit of ${limit}`, RangeError);
          }
          chunks.push(u8);
        }
      }
      if (signal && signal.aborted) throw siAbortErr(signal);
      const out = new Uint8Array(total);
      let off = 0;
      for (let i = 0; i < chunks.length; i++) {
        out.set(chunks[i], off);
        off += chunks[i].byteLength;
      }
      return out;
    }

    function arrayBufferSync(source, options) {
      const u8 = bytesSync(source, options);
      return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
    }

    async function arrayBuffer(source, options) {
      const u8 = await bytes(source, options);
      return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
    }

    function textSync(source, options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const enc = (options && options.encoding !== undefined) ? options.encoding : 'utf-8';
      if (typeof enc !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.encoding" property must be of type string.', TypeError);
      }
      let decoder;
      try {
        decoder = new TextDecoder(enc, { fatal: true });
      } catch {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.encoding' is invalid. Received '${enc}'`, RangeError);
      }
      const u8 = bytesSync(source, options);
      return decoder.decode(u8);
    }

    async function text(source, options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const enc = (options && options.encoding !== undefined) ? options.encoding : 'utf-8';
      if (typeof enc !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.encoding" property must be of type string.', TypeError);
      }
      let decoder;
      try {
        decoder = new TextDecoder(enc, { fatal: true });
      } catch {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.encoding' is invalid. Received '${enc}'`, RangeError);
      }
      const u8 = await bytes(source, options);
      return decoder.decode(u8);
    }

    function arraySync(source, options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const limit = validateSiLimit(options ? options.limit : undefined);
      const chunks = [];
      let total = 0;
      for (const batch of source) {
        const list = Array.isArray(batch) ? batch : [batch];
        for (let i = 0; i < list.length; i++) {
          const u8 = encodeSiChunk(list[i]);
          total += u8.byteLength;
          if (total > limit) {
            throw nodeErr('ERR_OUT_OF_RANGE', `Stream exceeded byte limit of ${limit}`, RangeError);
          }
          chunks.push(u8);
        }
      }
      return chunks;
    }

    async function array(source, options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const limit = validateSiLimit(options ? options.limit : undefined);
      const signal = validateSiSignal(options ? options.signal : undefined);
      if (signal && signal.aborted) throw siAbortErr(signal);
      const chunks = [];
      let total = 0;
      for await (const batch of source) {
        if (signal && signal.aborted) throw siAbortErr(signal);
        const list = Array.isArray(batch) ? batch : [batch];
        for (let i = 0; i < list.length; i++) {
          const u8 = encodeSiChunk(list[i]);
          total += u8.byteLength;
          if (total > limit) {
            throw nodeErr('ERR_OUT_OF_RANGE', `Stream exceeded byte limit of ${limit}`, RangeError);
          }
          chunks.push(u8);
        }
      }
      return chunks;
    }

    function tapSync(fn) {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      return function tapSyncTransform(chunks, opts) {
        fn(chunks, opts);
        return chunks;
      };
    }

    function tap(fn) {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      return async function tapAsyncTransform(chunks, opts) {
        await fn(chunks, opts);
        return chunks;
      };
    }

    function pipeToSync(source, ...rest) {
      if (rest.length === 0) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'A writer argument is required.', TypeError);
      }
      let opts = {};
      let endIdx = rest.length;
      if (rest.length >= 2 && isOptionsObj(rest[rest.length - 1]) &&
          typeof rest[rest.length - 1].writeSync !== 'function' && typeof rest[rest.length - 1].writevSync !== 'function') {
        opts = rest[rest.length - 1];
        endIdx--;
      }
      const writer = rest[endIdx - 1];
      const transforms = rest.slice(0, endIdx - 1);
      if (!writer || typeof writer !== 'object' || (typeof writer.writeSync !== 'function' && typeof writer.writevSync !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "writer" argument must implement writeSync or writevSync.', TypeError);
      }
      if (!source || typeof source[Symbol.iterator] !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be a sync iterable.', TypeError);
      }
      const hasWritev = typeof writer.writevSync === 'function';
      let totalBytes = 0;
      let sawEndSyncPending = false;
      try {
        if (transforms.length === 0 && hasWritev) {
          let pending = [];
          const flushPending = () => {
            if (pending.length === 0) return;
            const batch = pending;
            pending = [];
            writer.writevSync(batch);
          };
          for (const raw of source) {
            if (Array.isArray(raw)) {
              flushPending();
              const norm = normalizeTransformOutputSync(raw);
              if (norm.length === 0) continue;
              for (let i = 0; i < norm.length; i++) totalBytes += norm[i].byteLength;
              if (norm.length === 1 && typeof writer.writeSync === 'function') {
                writer.writeSync(norm[0]);
              } else {
                writer.writevSync(norm);
              }
            } else {
              const norm = normalizeTransformOutputSync(raw);
              for (let i = 0; i < norm.length; i++) {
                totalBytes += norm[i].byteLength;
                pending.push(norm[i]);
                if (pending.length >= 128) flushPending();
              }
            }
          }
          flushPending();
        } else {
          const stream = transforms.length > 0 ? pullSync(source, ...transforms) : pullSync(source);
          for (const batch of stream) {
            if (batch.length === 0) continue;
            for (let i = 0; i < batch.length; i++) totalBytes += batch[i].byteLength;
            if (hasWritev && (batch.length > 1 || typeof writer.writeSync !== 'function')) {
              writer.writevSync(batch);
            } else {
              for (let i = 0; i < batch.length; i++) writer.writeSync(batch[i]);
            }
          }
        }
        if (!opts.preventClose) {
          const endRes = typeof writer.endSync === 'function' ? writer.endSync() : -1;
          if ((typeof endRes !== 'number' || endRes < 0) && typeof writer.end === 'function') {
            writer.end();
          }
        }
        return totalBytes;
      } catch (err) {
        if (!opts.preventFail && typeof writer.fail === 'function') {
          try { writer.fail(err); } catch {}
        }
        throw err;
      }
    }

    const kPushWriterBlockSync = Symbol('kPushWriterBlockSync');
    async function pipeTo(source, ...rest) {
      if (rest.length === 0) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'A writer argument is required.', TypeError);
      }
      let opts = {};
      let endIdx = rest.length;
      if (rest.length >= 2 && isOptionsObj(rest[rest.length - 1]) &&
          typeof rest[rest.length - 1].write !== 'function' && typeof rest[rest.length - 1].writev !== 'function' &&
          typeof rest[rest.length - 1].writeSync !== 'function' && typeof rest[rest.length - 1].writevSync !== 'function') {
        opts = rest[rest.length - 1];
        endIdx--;
      }
      const signal = validateSiSignal(opts.signal);
      if (signal && signal.aborted) throw siAbortErr(signal);
      const writer = rest[endIdx - 1];
      const transforms = rest.slice(0, endIdx - 1);
      if (!writer || typeof writer !== 'object' ||
          (typeof writer.write !== 'function' && typeof writer.writev !== 'function' &&
           typeof writer.writeSync !== 'function' && typeof writer.writevSync !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "writer" argument must implement write or writev.', TypeError);
      }
      const writeBatchAsync = async (batch) => {
        if (batch.length === 0) return;
        const acceptsOnSyncFalse = Boolean(writer[kPushWriterBlockSync]);
        if (batch.length > 1 && typeof writer.writevSync === 'function') {
          if (writer.writevSync(batch) === true) return;
          if (acceptsOnSyncFalse) {
            await ondrain(writer);
            return;
          }
        }
        if (batch.length === 1 && typeof writer.writeSync === 'function') {
          if (writer.writeSync(batch[0]) === true) return;
          if (acceptsOnSyncFalse) {
            await ondrain(writer);
            return;
          }
        }
        if (batch.length > 1 && typeof writer.writev === 'function') {
          await writer.writev(batch);
          return;
        }
        if (typeof writer.write === 'function') {
          for (let i = 0; i < batch.length; i++) {
            if (typeof writer.writeSync === 'function') {
              if (writer.writeSync(batch[i]) === true) continue;
              if (acceptsOnSyncFalse) {
                await ondrain(writer);
                continue;
              }
            }
            await writer.write(batch[i]);
          }
          return;
        }
        if (typeof writer.writev === 'function') {
          await writer.writev(batch);
          return;
        }
        for (let i = 0; i < batch.length; i++) writer.writeSync(batch[i]);
      };
      let totalBytes = 0;
      let sawEndSyncPending = false;
      try {
        // Fast path for plain sync iterables without transforms: pull incrementally and try writeSync
        if (transforms.length === 0 && source && typeof source[Symbol.asyncIterator] !== 'function' &&
            typeof source[toAsyncStreamable] !== 'function' && typeof source[Symbol.iterator] === 'function') {
          for (const raw of source) {
            if (signal && signal.aborted) throw siAbortErr(signal);
            const resolved = (raw && (typeof raw === 'object' || typeof raw === 'function') && typeof raw.then === 'function') ? await raw : raw;
            if (signal && signal.aborted) throw siAbortErr(signal);
            const batch = normalizeTransformOutputSync(resolved);
            if (batch.length === 0) continue;
            for (let i = 0; i < batch.length; i++) totalBytes += batch[i].byteLength;
            await writeBatchAsync(batch);
          }
        } else {
          const stream = transforms.length > 0 ? pull(source, ...transforms, { signal }) : pull(source, { signal });
          for await (const batch of stream) {
            if (signal && signal.aborted) throw siAbortErr(signal);
            if (batch.length === 0) continue;
            for (let i = 0; i < batch.length; i++) totalBytes += batch[i].byteLength;
            await writeBatchAsync(batch);
          }
        }
        if (!opts.preventClose) {
          let closedSync = false;
          if (typeof writer.endSync === 'function') {
            const r = writer.endSync();
            if (typeof r === 'number' && r >= 0) closedSync = true;
          }
          if (!closedSync && typeof writer.end === 'function') {
            await writer.end();
          }
        }
        return totalBytes;
      } catch (err) {
        if (!opts.preventFail && typeof writer.fail === 'function') {
          try { await writer.fail(err); } catch {}
        }
        throw err;
      }
    }

    function push(...args) {
      let opts = {};
      let transforms = args;
      if (args.length > 0 && isOptionsObj(args[args.length - 1])) {
        opts = args[args.length - 1];
        transforms = args.slice(0, -1);
      }
      for (let i = 0; i < transforms.length; i++) {
        if (!isTransformArg(transforms[i])) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `Transform at index ${i} must be a function or transform object.`, TypeError);
        }
      }
      const hwm = validateSiHwm(opts.highWaterMark, 4);
      const backpressure = validateSiBackpressure(opts.backpressure);
      const signal = validateSiSignal(opts.signal);

      const slots = []; // each entry is Uint8Array[]
      const pendingWrites = []; // { batch, bytes, resolve, reject }
      const drainWaiters = []; // resolve(bool)
      let readerWait = null;
      let closed = false;
      let consumerClosed = false;
      let hasConsumerError = false;
      let consumerError = null;
      let failed = false;
      let failError = null;
      let totalBytes = 0;
      let sawEndSyncPending = false;

      const wakeReader = () => {
        if (readerWait) {
          const fn = readerWait;
          readerWait = null;
          fn();
        }
      };
      const flushPendingAndDrain = () => {
        while (pendingWrites.length > 0 && slots.length < hwm && !closed && !failed && !consumerClosed) {
          const pw = pendingWrites.shift();
          if (pw.cleanup) pw.cleanup();
          slots.push(pw.batch);
          totalBytes += pw.bytes;
          pw.resolve();
          wakeReader();
        }
        if (slots.length < hwm && pendingWrites.length === 0) {
          while (drainWaiters.length > 0) {
            drainWaiters.shift().resolve(true);
          }
        }
      };
      const failAll = (err) => {
        if (failed) return;
        failed = true;
        closed = true;
        failError = err !== undefined ? err : new Error('Stream failed');
        while (pendingWrites.length > 0) {
          const pw = pendingWrites.shift();
          if (pw.cleanup) pw.cleanup();
          pw.reject(failError);
        }
        while (drainWaiters.length > 0) drainWaiters.shift().reject(failError);
        wakeReader();
      };
      if (signal) {
        if (signal.aborted) failAll(siAbortErr(signal));
        else signal.addEventListener('abort', () => failAll(siAbortErr(signal)), { once: true });
      }

      const enqueueSyncBatch = (batch) => {
        if (closed || failed || consumerClosed) return false;
        let bBytes = 0;
        for (let i = 0; i < batch.length; i++) bBytes += batch[i].byteLength;
        if (slots.length < hwm) {
          slots.push(batch);
          totalBytes += bBytes;
          wakeReader();
          return true;
        }
        if (backpressure === 'strict') return false;
        if (backpressure === 'drop-newest') return true;
        if (backpressure === 'drop-oldest') {
          slots.shift();
          slots.push(batch);
          totalBytes += bBytes;
          wakeReader();
          return true;
        }
        // 'block': enqueue anyway, return false as backpressure signal
        slots.push(batch);
        totalBytes += bBytes;
        wakeReader();
        return false;
      };

      const enqueueAsyncBatch = (batch, writeOpts) => {
        const wSig = (writeOpts && typeof writeOpts === 'object' && writeOpts.signal !== undefined)
          ? validateSiSignal(writeOpts.signal)
          : undefined;
        if (wSig && wSig.aborted) return Promise.reject(siAbortErr(wSig));
        if (failed) return Promise.reject(failError);
        if (hasConsumerError) return Promise.reject(consumerError);
        if (closed || consumerClosed) return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Writer is closed'));
        let bBytes = 0;
        for (let i = 0; i < batch.length; i++) bBytes += batch[i].byteLength;
        if (slots.length < hwm && pendingWrites.length === 0) {
          slots.push(batch);
          totalBytes += bBytes;
          wakeReader();
          return Promise.resolve();
        }
        if (backpressure === 'drop-newest') return Promise.resolve();
        if (backpressure === 'drop-oldest') {
          slots.shift();
          slots.push(batch);
          totalBytes += bBytes;
          wakeReader();
          return Promise.resolve();
        }
        if (backpressure === 'strict' && pendingWrites.length >= hwm) {
          return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Backpressure queue limit exceeded', RangeError));
        }
        return new Promise((resolve, reject) => {
          const entry = { batch, bytes: bBytes, resolve, reject, cleanup: null };
          if (wSig) {
            const onAbort = () => {
              const idx = pendingWrites.indexOf(entry);
              if (idx >= 0) pendingWrites.splice(idx, 1);
              reject(siAbortErr(wSig));
            };
            entry.cleanup = () => wSig.removeEventListener('abort', onAbort);
            wSig.addEventListener('abort', onAbort, { once: true });
          }
          pendingWrites.push(entry);
        });
      };

      const writer = {
        [kPushWriterBlockSync]: backpressure === 'block',
        get desiredSize() {
          if (closed || failed || consumerClosed) return null;
          return Math.max(0, hwm - slots.length);
        },
        writeSync(chunk) {
          const u8 = encodeWriterChunk(chunk);
          return enqueueSyncBatch([u8]);
        },
        writevSync(chunks) {
          if (!Array.isArray(chunks)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
          }
          const batch = chunks.map((c) => encodeWriterChunk(c));
          return enqueueSyncBatch(batch);
        },
        write(chunk, writeOpts) {
          const u8 = encodeWriterChunk(chunk);
          return enqueueAsyncBatch([u8], writeOpts);
        },
        writev(chunks, writeOpts) {
          if (!Array.isArray(chunks)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
          }
          const batch = chunks.map((c) => encodeWriterChunk(c));
          return enqueueAsyncBatch(batch, writeOpts);
        },
        endSync() {
          if (failed) return -1;
          while (pendingWrites.length > 0) {
            const pw = pendingWrites.shift();
            if (pw.cleanup) pw.cleanup();
            pw.reject(nodeErr('ERR_INVALID_STATE', 'Writer is closed'));
          }
          closed = true;
          while (drainWaiters.length > 0) drainWaiters.shift().resolve(false);
          wakeReader();
          if (slots.length > 0) {
            sawEndSyncPending = true;
            return -1;
          }
          return totalBytes;
        },
        async end() {
          if (failed) throw failError;
          closed = true;
          wakeReader();
          while (pendingWrites.length > 0 || (sawEndSyncPending && slots.length > 0 && !consumerClosed)) {
            await new Promise((r) => setImmediate(r));
            if (failed) throw failError;
          }
          while (drainWaiters.length > 0) drainWaiters.shift().resolve(false);
          wakeReader();
          return totalBytes;
        },
        fail(reason) {
          failAll(reason);
        },
        [drainableProtocol]() {
          if (closed || failed || consumerClosed) return null;
          if (slots.length < hwm && pendingWrites.length === 0) return Promise.resolve(true);
          return new Promise((resolve, reject) => drainWaiters.push({ resolve, reject }));
        },
        [Symbol.asyncDispose]() { if (!closed && !failed) this.fail(); return Promise.resolve(); },
        [Symbol.dispose]() { if (!closed && !failed) this.fail(); },
      };

      const rawReadable = {
        [Symbol.asyncIterator]() {
          let iterDone = false;
          let pendingThrowSet = false;
          let pendingThrowErr = undefined;
          const closeConsumer = (throwErr, isThrow) => {
            if (iterDone) return;
            iterDone = true;
            consumerClosed = true;
            if (isThrow) {
              hasConsumerError = true;
              consumerError = throwErr;
              pendingThrowSet = true;
              pendingThrowErr = throwErr;
            }
            const err = isThrow ? throwErr : nodeErr('ERR_INVALID_STATE', 'Consumer closed');
            while (pendingWrites.length > 0) {
              const pw = pendingWrites.shift();
              if (pw.cleanup) pw.cleanup();
              pw.reject(err);
            }
            if (isThrow) {
              while (drainWaiters.length > 0) drainWaiters.shift().reject(throwErr);
            } else {
              while (drainWaiters.length > 0) drainWaiters.shift().resolve(false);
            }
            wakeReader();
          };
          return {
            async next() {
              while (true) {
                if (iterDone) {
                  if (pendingThrowSet) {
                    const e = pendingThrowErr;
                    pendingThrowSet = false;
                    throw e;
                  }
                  return { value: undefined, done: true };
                }
                if (failed) {
                  closeConsumer(undefined, false);
                  throw failError;
                }
                if (slots.length > 0) {
                  const allChunks = [];
                  while (slots.length > 0) {
                    const s = slots.shift();
                    for (let i = 0; i < s.length; i++) {
                      if (s[i].byteLength > 0) allChunks.push(s[i]);
                    }
                  }
                  flushPendingAndDrain();
                  if (allChunks.length > 0) return { value: allChunks, done: false };
                  continue;
                }
                if (failed) {
                  closeConsumer(undefined, false);
                  throw failError;
                }
                if (closed) {
                  closeConsumer(undefined, false);
                  return { value: undefined, done: true };
                }
                await new Promise((r) => { readerWait = r; });
              }
            },
            async return() {
              closeConsumer(undefined, false);
              return { value: undefined, done: true };
            },
            async throw(err) {
              closeConsumer(err, true);
              return { value: undefined, done: true };
            },
          };
        },
      };

      const readable = transforms.length > 0 ? pull(rawReadable, ...transforms, { signal }) : rawReadable;
      return { writer, readable };
    }

    function duplex(options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null || Array.isArray(options))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const opts = options || {};
      if (opts.a !== undefined && (typeof opts.a !== 'object' || opts.a === null || Array.isArray(opts.a))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.a" property must be of type object.', TypeError);
      }
      if (opts.b !== undefined && (typeof opts.b !== 'object' || opts.b === null || Array.isArray(opts.b))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.b" property must be of type object.', TypeError);
      }
      const baseOpts = {};
      if (opts.highWaterMark !== undefined) baseOpts.highWaterMark = opts.highWaterMark;
      if (opts.backpressure !== undefined) baseOpts.backpressure = opts.backpressure;
      if (opts.signal !== undefined) baseOpts.signal = opts.signal;

      const aToB = push(Object.assign({}, baseOpts, opts.a || {}));
      const bToA = push(Object.assign({}, baseOpts, opts.b || {}));

      const channelA = {
        writer: aToB.writer,
        readable: bToA.readable,
        close() { return aToB.writer.end(); },
        [Symbol.asyncDispose]() { return aToB.writer.end(); },
      };
      const channelB = {
        writer: bToA.writer,
        readable: aToB.readable,
        close() { return bToA.writer.end(); },
        [Symbol.asyncDispose]() { return bToA.writer.end(); },
      };
      return [channelA, channelB];
    }

    class Broadcast {
      constructor(options = {}) {
        if (options !== undefined && (typeof options !== 'object' || options === null || Array.isArray(options))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = options || {};
        this._hwm = validateSiHwm(opts.highWaterMark, 16);
        this._backpressure = validateSiBackpressure(opts.backpressure);
        this._signal = validateSiSignal(opts.signal);
        this._consumers = new Set();
        this._buffer = []; // array of batches
        this._baseIndex = 0;
        this._waiters = new Set();
        this._drainWaiters = [];
        this._closed = false;
        this._failed = false;
        this._failError = null;
        this._totalBytes = 0;
        if (this._signal) {
          if (this._signal.aborted) this.cancel(siAbortErr(this._signal));
          else this._signal.addEventListener('abort', () => this.cancel(siAbortErr(this._signal)), { once: true });
        }
      }
      get consumerCount() { return this._consumers.size; }
      get bufferSize() { return this._buffer.length; }
      _wakeAll() {
        for (const fn of Array.from(this._waiters)) {
          this._waiters.delete(fn);
          fn();
        }
      }
      _trimBuffer() {
        if (this._consumers.size === 0) return;
        let minCursor = Infinity;
        for (const c of this._consumers) {
          if (c.cursor < minCursor) minCursor = c.cursor;
        }
        const drop = minCursor - this._baseIndex;
        if (drop > 0) {
          this._buffer.splice(0, drop);
          this._baseIndex += drop;
          if (this._buffer.length < this._hwm) {
            while (this._drainWaiters.length > 0) this._drainWaiters.shift()(true);
          }
        }
      }
      _enqueueBatch(batch) {
        if (this._buffer.length >= this._hwm) {
          if (this._backpressure === 'drop-oldest') {
            this._buffer.shift();
            this._baseIndex++;
            for (const c of this._consumers) {
              if (c.cursor < this._baseIndex) c.cursor = this._baseIndex;
            }
          } else if (this._backpressure === 'drop-newest') {
            return;
          }
        }
        this._buffer.push(batch);
        this._wakeAll();
      }
      push(...args) {
        let opts = {};
        let transforms = args;
        if (args.length > 0 && isOptionsObj(args[args.length - 1])) {
          opts = args[args.length - 1];
          transforms = args.slice(0, -1);
        }
        const sig = validateSiSignal(opts.signal);
        const consumer = { cursor: this._baseIndex, detached: false };
        if (!this._failed) this._consumers.add(consumer);
        const self = this;
        const wrapped = {
          async *[Symbol.asyncIterator]() {
            if (sig && sig.aborted) throw siAbortErr(sig);
            let onAbort = null;
            if (sig) {
              onAbort = () => self._wakeAll();
              sig.addEventListener('abort', onAbort, { once: true });
            }
            try {
              while (true) {
                if (sig && sig.aborted) throw siAbortErr(sig);
                const idx = consumer.cursor - self._baseIndex;
                if (idx < self._buffer.length) {
                  const batch = self._buffer[idx];
                  consumer.cursor++;
                  self._trimBuffer();
                  yield batch;
                  continue;
                }
                if (self._failed) throw self._failError;
                if (self._closed || consumer.detached) break;
                if (self._lazySource && !self._lazyDone) {
                  await self._pullLazyNext();
                  continue;
                }
                await new Promise((r) => self._waiters.add(r));
              }
            } finally {
              if (sig && onAbort) sig.removeEventListener('abort', onAbort);
              self._consumers.delete(consumer);
              self._trimBuffer();
            }
          },
        };
        return transforms.length > 0 ? pull(wrapped, ...transforms, opts) : wrapped;
      }
      cancel(reason) {
        this._closed = true;
        this._buffer.length = 0;
        if (reason !== undefined && !this._failed) {
          this._failed = true;
          this._failError = reason;
        }
        for (const c of Array.from(this._consumers)) {
          c.detached = true;
          this._consumers.delete(c);
        }
        while (this._drainWaiters.length > 0) this._drainWaiters.shift()(false);
        if (this._lazyIter && typeof this._lazyIter.return === 'function') {
          const it = this._lazyIter;
          this._lazyIter = null;
          this._lazyDone = true;
          try { Promise.resolve(it.return()).catch(() => {}); } catch {}
        }
        this._wakeAll();
      }
      async _pullLazyNext() {
        if (this._closed || this._failed || this._lazyDone) return;
        if (this._lazyPulling) return this._lazyPulling;
        this._lazyPulling = (async () => {
          try {
            if (!this._lazyIter) {
              let src = this._lazySource;
              if (typeof src[toAsyncStreamable] === 'function' && typeof src[Symbol.asyncIterator] !== 'function') {
                src = src[toAsyncStreamable]();
              } else if (typeof src[toStreamable] === 'function' && typeof src[Symbol.iterator] !== 'function' && typeof src[Symbol.asyncIterator] !== 'function') {
                src = src[toStreamable]();
              }
              this._lazyIter = typeof src[Symbol.asyncIterator] === 'function'
                ? src[Symbol.asyncIterator]()
                : src[Symbol.iterator]();
            }
            const res = await this._lazyIter.next();
            if (this._closed || this._failed) return;
            if (res.done) {
              this._lazyDone = true;
              this._closed = true;
              this._wakeAll();
            } else {
              const norm = normalizeTransformOutputSync(res.value);
              if (norm.length > 0) {
                for (let i = 0; i < norm.length; i++) this._totalBytes += norm[i].byteLength;
                this._enqueueBatch(norm);
              }
            }
          } catch (err) {
            this._lazyDone = true;
            this.cancel(err);
          } finally {
            this._lazyPulling = null;
          }
        })();
        return this._lazyPulling;
      }
      [Symbol.dispose]() { this.cancel(); }
      [Symbol.asyncDispose]() { this.cancel(); return Promise.resolve(); }
      [broadcastProtocol]() { return this; }
      static from(source, options = {}) {
        if (source === null || source === undefined || typeof source !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be an iterable or implement Stream.broadcastProtocol.', TypeError);
        }
        if (typeof source[broadcastProtocol] === 'function') {
          const res = source[broadcastProtocol](options);
          if (!res || typeof res !== 'object' || (!(res instanceof Broadcast) && !(res.broadcast instanceof Broadcast))) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected Broadcast instance from broadcastProtocol.', TypeError);
          }
          return res instanceof Broadcast ? { writer: null, broadcast: res } : res;
        }
        if (typeof source[Symbol.asyncIterator] !== 'function' && typeof source[Symbol.iterator] !== 'function' &&
            typeof source[toAsyncStreamable] !== 'function' && typeof source[toStreamable] !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be an iterable.', TypeError);
        }
        const pair = broadcast(options);
        pair.broadcast._lazySource = source;
        pair.broadcast._lazyIter = null;
        pair.broadcast._lazyDone = false;
        pair.broadcast._lazyPulling = null;
        return pair;
      }
    }

    function broadcast(options = {}) {
      const bc = new Broadcast(options);
      const writer = {
        get desiredSize() {
          if (bc._closed || bc._failed) return null;
          return Math.max(0, bc._hwm - bc._buffer.length);
        },
        writeSync(chunk) {
          const u8 = encodeWriterChunk(chunk);
          if (bc._closed || bc._failed) return false;
          if (bc._buffer.length >= bc._hwm && bc._backpressure === 'strict') return false;
          if (bc._buffer.length >= bc._hwm && bc._backpressure === 'drop-newest') return true;
          bc._totalBytes += u8.byteLength;
          bc._enqueueBatch([u8]);
          return bc._buffer.length <= bc._hwm || bc._backpressure !== 'block';
        },
        writevSync(chunks) {
          if (!Array.isArray(chunks)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
          const batch = chunks.map((c) => encodeWriterChunk(c));
          if (bc._closed || bc._failed) return false;
          if (bc._buffer.length >= bc._hwm && bc._backpressure === 'strict') return false;
          if (bc._buffer.length >= bc._hwm && bc._backpressure === 'drop-newest') return true;
          for (const u of batch) bc._totalBytes += u.byteLength;
          bc._enqueueBatch(batch);
          return bc._buffer.length <= bc._hwm || bc._backpressure !== 'block';
        },
        write(chunk, writeOpts) {
          const wSig = (writeOpts && typeof writeOpts === 'object' && writeOpts.signal !== undefined)
            ? validateSiSignal(writeOpts.signal)
            : undefined;
          if (wSig && wSig.aborted) return Promise.reject(siAbortErr(wSig));
          const u8 = encodeWriterChunk(chunk);
          if (bc._failed) return Promise.reject(bc._failError);
          if (bc._closed) return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Broadcast writer is closed'));
          return (async () => {
            if (bc._buffer.length >= bc._hwm && bc._backpressure === 'block' && bc._consumers.size > 0) {
              await new Promise((resolve, reject) => {
                let onAbort = null;
                const onDrain = (ok) => {
                  if (wSig && onAbort) wSig.removeEventListener('abort', onAbort);
                  resolve(ok);
                };
                if (wSig) {
                  onAbort = () => {
                    const idx = bc._drainWaiters.indexOf(onDrain);
                    if (idx >= 0) bc._drainWaiters.splice(idx, 1);
                    reject(siAbortErr(wSig));
                  };
                  wSig.addEventListener('abort', onAbort, { once: true });
                }
                bc._drainWaiters.push(onDrain);
              });
              if (bc._failed) throw bc._failError;
              if (bc._closed) throw nodeErr('ERR_INVALID_STATE', 'Broadcast writer is closed');
            }
            if (bc._buffer.length >= bc._hwm && bc._backpressure === 'strict') {
              throw nodeErr('ERR_INVALID_STATE', 'Backpressure queue limit exceeded', RangeError);
            }
            if (bc._buffer.length >= bc._hwm && bc._backpressure === 'drop-newest') return;
            bc._totalBytes += u8.byteLength;
            bc._enqueueBatch([u8]);
          })();
        },
        writev(chunks, writeOpts) {
          const wSig = (writeOpts && typeof writeOpts === 'object' && writeOpts.signal !== undefined)
            ? validateSiSignal(writeOpts.signal)
            : undefined;
          if (wSig && wSig.aborted) return Promise.reject(siAbortErr(wSig));
          if (!Array.isArray(chunks)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
          const batch = chunks.map((c) => encodeWriterChunk(c));
          if (bc._failed) return Promise.reject(bc._failError);
          if (bc._closed) return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Broadcast writer is closed'));
          return (async () => {
            if (bc._buffer.length >= bc._hwm && bc._backpressure === 'block' && bc._consumers.size > 0) {
              await new Promise((resolve, reject) => {
                let onAbort = null;
                const onDrain = (ok) => {
                  if (wSig && onAbort) wSig.removeEventListener('abort', onAbort);
                  resolve(ok);
                };
                if (wSig) {
                  onAbort = () => {
                    const idx = bc._drainWaiters.indexOf(onDrain);
                    if (idx >= 0) bc._drainWaiters.splice(idx, 1);
                    reject(siAbortErr(wSig));
                  };
                  wSig.addEventListener('abort', onAbort, { once: true });
                }
                bc._drainWaiters.push(onDrain);
              });
              if (bc._failed) throw bc._failError;
              if (bc._closed) throw nodeErr('ERR_INVALID_STATE', 'Broadcast writer is closed');
            }
            if (bc._buffer.length >= bc._hwm && bc._backpressure === 'strict') {
              throw nodeErr('ERR_INVALID_STATE', 'Backpressure queue limit exceeded', RangeError);
            }
            if (bc._buffer.length >= bc._hwm && bc._backpressure === 'drop-newest') return;
            for (const u of batch) bc._totalBytes += u.byteLength;
            bc._enqueueBatch(batch);
          })();
        },
        endSync() {
          if (bc._failed) return -1;
          bc._closed = true;
          while (bc._drainWaiters.length > 0) bc._drainWaiters.shift()(false);
          bc._wakeAll();
          return bc._totalBytes;
        },
        async end() {
          if (bc._failed) throw bc._failError;
          bc._closed = true;
          while (bc._drainWaiters.length > 0) bc._drainWaiters.shift()(false);
          bc._wakeAll();
          return bc._totalBytes;
        },
        fail(reason) {
          bc.cancel(reason !== undefined ? reason : new Error('Broadcast failed'));
        },
        [drainableProtocol]() {
          if (bc._closed || bc._failed) return null;
          if (bc._buffer.length < bc._hwm) return Promise.resolve(true);
          return new Promise((r) => bc._drainWaiters.push(r));
        },
        [Symbol.dispose]() { this.endSync(); },
        [Symbol.asyncDispose]() { return this.end(); },
      };
      return { writer, broadcast: bc };
    }

    class Share {
      constructor(source, options = {}) {
        if (!source || (typeof source[Symbol.asyncIterator] !== 'function' && typeof source[Symbol.iterator] !== 'function')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be an iterable or async iterable.', TypeError);
        }
        if (options !== undefined && (typeof options !== 'object' || options === null || Array.isArray(options))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = options || {};
        this._hwm = validateSiHwm(opts.highWaterMark, 16);
        this._backpressure = validateSiBackpressure(opts.backpressure);
        this._signal = validateSiSignal(opts.signal);
        this._source = source;
        this._iterator = null;
        this._buffer = []; // array of batches
        this._baseIndex = 0;
        this._consumers = new Set();
        this._done = false;
        this._cancelled = false;
        this._error = null;
        this._pulling = null;
        if (this._signal) {
          if (this._signal.aborted) this.cancel(siAbortErr(this._signal));
          else this._signal.addEventListener('abort', () => this.cancel(siAbortErr(this._signal)), { once: true });
        }
      }
      get consumerCount() { return this._consumers.size; }
      _pruneBuffer() {
        if (this._consumers.size === 0) return;
        let minCursor = Infinity;
        for (const c of this._consumers) {
          if (c.cursor < minCursor) minCursor = c.cursor;
        }
        const drop = minCursor - this._baseIndex;
        if (drop > 0) {
          this._buffer.splice(0, drop);
          this._baseIndex += drop;
        }
      }
      async _pullNext() {
        if (this._done || this._cancelled) return;
        if (this._pulling) return this._pulling;
        this._pulling = (async () => {
          try {
            if (!this._iterator) {
              this._iterator = typeof this._source[Symbol.asyncIterator] === 'function'
                ? this._source[Symbol.asyncIterator]()
                : this._source[Symbol.iterator]();
            }
            const res = await this._iterator.next();
            if (this._cancelled) return;
            if (res.done) {
              this._done = true;
            } else {
              const norm = normalizeTransformOutputSync(res.value);
              if (norm.length > 0) {
                if (this._buffer.length >= this._hwm) {
                  if (this._backpressure === 'strict') {
                    this._error = nodeErr('ERR_OUT_OF_RANGE', 'Share buffer limit exceeded', RangeError);
                    this._done = true;
                    return;
                  }
                  if (this._backpressure === 'drop-newest') {
                    // Async share allows buffer growth under drop-newest so slow consumers still see items
                  } else if (this._backpressure === 'drop-oldest') {
                    const excess = this._buffer.length - this._hwm + 1;
                    this._buffer.splice(0, excess);
                    this._baseIndex += excess;
                    for (const c of this._consumers) {
                      if (c.cursor < this._baseIndex) c.cursor = this._baseIndex;
                    }
                  }
                }
                this._buffer.push(norm);
              } else if (!this._done) {
                this._pulling = null;
                return this._pullNext();
              }
            }
          } catch (err) {
            this._error = err instanceof Error ? err : nodeErr('ERR_OPERATION_FAILED', String(err), Error);
            this._done = true;
          } finally {
            this._pulling = null;
          }
        })();
        return this._pulling;
      }
      pull(...args) {
        let opts = {};
        let transforms = args;
        if (args.length > 0 && isOptionsObj(args[args.length - 1])) {
          opts = args[args.length - 1];
          transforms = args.slice(0, -1);
        }
        const consumer = { cursor: this._baseIndex + this._buffer.length, detached: false };
        if (!this._cancelled) this._consumers.add(consumer);
        const self = this;
        const readable = {
          [Symbol.asyncIterator]() {
            let doneIter = false;
            const detach = () => {
              doneIter = true;
              consumer.detached = true;
              self._consumers.delete(consumer);
              self._pruneBuffer();
            };
            return {
              async next() {
                if (doneIter) return { value: undefined, done: true };
                try {
                  while (true) {
                    if (consumer.detached) {
                      detach();
                      if (self._error) throw self._error;
                      return { value: undefined, done: true };
                    }
                    const idx = consumer.cursor - self._baseIndex;
                    if (idx < self._buffer.length) {
                      const batch = self._buffer[idx];
                      consumer.cursor++;
                      self._pruneBuffer();
                      return { value: batch, done: false };
                    }
                    if (self._error) { detach(); throw self._error; }
                    if (self._done || self._cancelled) { detach(); return { value: undefined, done: true }; }
                    await self._pullNext();
                  }
                } catch (err) {
                  detach();
                  throw err;
                }
              },
              async return() {
                detach();
                return { value: undefined, done: true };
              },
              async throw() {
                detach();
                return { value: undefined, done: true };
              },
            };
          },
        };
        return transforms.length > 0 ? pull(readable, ...transforms, opts) : readable;
      }
      cancel(reason) {
        this._cancelled = true;
        this._done = true;
        if (reason !== undefined) this._error = reason;
        for (const c of Array.from(this._consumers)) {
          c.detached = true;
          this._consumers.delete(c);
        }
        if (this._iterator && typeof this._iterator.return === 'function') {
          try { Promise.resolve(this._iterator.return()).catch(() => {}); } catch {}
        }
      }
      [Symbol.dispose]() { this.cancel(); }
      [Symbol.asyncDispose]() { this.cancel(); return Promise.resolve(); }
      [shareProtocol]() { return this; }
      static from(source, options) {
        if (source === null || source === undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument cannot be null or undefined.', TypeError);
        }
        if (typeof source === 'object' && typeof source[shareProtocol] === 'function') {
          const res = source[shareProtocol](options);
          if (!(res instanceof Share)) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected Share instance from shareProtocol.', TypeError);
          }
          return res;
        }
        return new Share(source, options);
      }
    }

    function share(source, options) { return new Share(source, options); }

    class SyncShare {
      constructor(source, options = {}) {
        if (!source || typeof source[Symbol.iterator] !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be a sync iterable.', TypeError);
        }
        if (options !== undefined && (typeof options !== 'object' || options === null || Array.isArray(options))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = options || {};
        this._hwm = validateSiHwm(opts.highWaterMark, 16);
        this._backpressure = validateSiBackpressure(opts.backpressure);
        this._source = source;
        this._iterator = null;
        this._buffer = [];
        this._baseIndex = 0;
        this._consumers = new Set();
        this._done = false;
        this._cancelled = false;
        this._error = null;
      }
      get consumerCount() { return this._consumers.size; }
      _pruneBuffer() {
        if (this._consumers.size === 0) return;
        let minCursor = Infinity;
        for (const c of this._consumers) {
          if (c.cursor < minCursor) minCursor = c.cursor;
        }
        const drop = minCursor - this._baseIndex;
        if (drop > 0) {
          this._buffer.splice(0, drop);
          this._baseIndex += drop;
        }
      }
      _pullNextSync() {
        if (this._done || this._cancelled) return;
        try {
          if (!this._iterator) this._iterator = this._source[Symbol.iterator]();
          while (true) {
            const res = this._iterator.next();
            if (res.done) { this._done = true; return; }
            const norm = normalizeTransformOutputSync(res.value);
            if (norm.length > 0) { this._buffer.push(norm); return; }
          }
        } catch (err) {
          this._error = err instanceof Error ? err : nodeErr('ERR_OPERATION_FAILED', String(err), Error);
          this._done = true;
        }
      }
      pull(...transforms) {
        const consumer = { cursor: this._baseIndex + this._buffer.length, detached: false };
        if (!this._cancelled) this._consumers.add(consumer);
        const self = this;
        const readable = {
          [Symbol.iterator]() {
            let doneIter = false;
            const detach = () => {
              doneIter = true;
              consumer.detached = true;
              self._consumers.delete(consumer);
              self._pruneBuffer();
            };
            return {
              next() {
                if (doneIter) return { value: undefined, done: true };
                while (true) {
                  if (consumer.detached) {
                    detach();
                    return { value: undefined, done: true };
                  }
                  const idx = consumer.cursor - self._baseIndex;
                  if (idx < self._buffer.length) {
                    const batch = self._buffer[idx];
                    consumer.cursor++;
                    self._pruneBuffer();
                    return { value: batch, done: false };
                  }
                  if (self._error) { detach(); throw self._error; }
                  if (self._done || self._cancelled) { detach(); return { value: undefined, done: true }; }
                  self._pullNextSync();
                }
              },
              return() {
                detach();
                return { value: undefined, done: true };
              },
              throw() {
                detach();
                return { value: undefined, done: true };
              },
            };
          },
        };
        return transforms.length > 0 ? pullSync(readable, ...transforms) : readable;
      }
      cancel(reason) {
        this._cancelled = true;
        this._done = true;
        if (reason !== undefined) this._error = reason;
        for (const c of Array.from(this._consumers)) {
          c.detached = true;
          this._consumers.delete(c);
        }
        if (this._iterator && typeof this._iterator.return === 'function') {
          try { this._iterator.return(); } catch {}
        }
      }
      [Symbol.dispose]() { this.cancel(); }
      [Symbol.asyncDispose]() { this.cancel(); return Promise.resolve(); }
      [shareSyncProtocol]() { return this; }
      static fromSync(source, options) {
        if (source === null || source === undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument cannot be null or undefined.', TypeError);
        }
        if (typeof source === 'object' && typeof source[shareSyncProtocol] === 'function') {
          const res = source[shareSyncProtocol](options);
          if (!(res instanceof SyncShare)) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected SyncShare instance from shareSyncProtocol.', TypeError);
          }
          return res;
        }
        return new SyncShare(source, options);
      }
      static from(source, options) { return SyncShare.fromSync(source, options); }
    }

    function shareSync(source, options) { return new SyncShare(source, options); }

    function merge(...args) {
      let opts = {};
      let sources = args;
      if (args.length > 0 && isOptionsObj(args[args.length - 1])) {
        opts = args[args.length - 1];
        sources = args.slice(0, -1);
      }
      const signal = validateSiSignal(opts.signal);
      return {
        async *[Symbol.asyncIterator]() {
          if (signal && signal.aborted) throw siAbortErr(signal);
          if (sources.length === 0) return;
          const iters = sources.map((s) => {
            if (s && typeof s === 'object' && typeof s[Symbol.asyncIterator] === 'function') {
              return s[Symbol.asyncIterator]();
            }
            if (s && typeof s === 'object' && typeof s[Symbol.iterator] === 'function' && !ArrayBuffer.isView(s)) {
              return s[Symbol.iterator]();
            }
            return from(s)[Symbol.asyncIterator]();
          });
          const pending = new Map();
          const startNext = (idx) => {
            const p = Promise.resolve().then(() => iters[idx].next()).then(
              (res) => ({ idx, res, err: null }),
              (err) => ({ idx, res: null, err })
            );
            pending.set(idx, p);
          };
          for (let i = 0; i < iters.length; i++) startNext(i);
          let abortPromise = null;
          let onAbort = null;
          if (signal) {
            abortPromise = new Promise((_, reject) => {
              onAbort = () => reject(siAbortErr(signal));
              signal.addEventListener('abort', onAbort, { once: true });
            });
          }
          try {
            while (pending.size > 0) {
              if (signal && signal.aborted) throw siAbortErr(signal);
              const racers = Array.from(pending.values());
              if (abortPromise) racers.push(abortPromise);
              const settled = await Promise.race(racers);
              pending.delete(settled.idx);
              if (settled.err !== null) throw settled.err;
              if (!settled.res.done) {
                const norm = normalizeTransformOutputSync(settled.res.value);
                startNext(settled.idx);
                if (norm.length > 0) yield norm;
              }
            }
          } finally {
            if (signal && onAbort) signal.removeEventListener('abort', onAbort);
            for (const it of iters) {
              if (it && typeof it.return === 'function') {
                try { Promise.resolve(it.return()).catch(() => {}); } catch {}
              }
            }
          }
        },
      };
    }

    function ondrain(drainable) {
      if (drainable === null || drainable === undefined || typeof drainable[drainableProtocol] !== 'function') {
        return null;
      }
      return drainable[drainableProtocol]();
    }

    function toReadable(source, options = {}) {
      if (!source || typeof source !== 'object' || (typeof source[Symbol.asyncIterator] !== 'function' && typeof source[toAsyncStreamable] !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be an async iterable.', TypeError);
      }
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const opts = options || {};
      if (opts.highWaterMark !== undefined) {
        if (typeof opts.highWaterMark !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.highWaterMark" property must be of type number.', TypeError);
        if (!Number.isInteger(opts.highWaterMark) || opts.highWaterMark < 0) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.highWaterMark" is out of range.', RangeError);
      }
      if (opts.signal !== undefined) validateSiSignal(opts.signal);
      const ReadableCtor = builtins.stream && builtins.stream.Readable;
      if (typeof ReadableCtor !== 'function') throw new Error('stream.Readable is not available');
      const iterable = typeof source[toAsyncStreamable] === 'function' ? source[toAsyncStreamable]() : source;
      let iter = null;
      let reading = false;
      const pendingChunks = [];
      const r = new ReadableCtor({
        highWaterMark: opts.highWaterMark,
        signal: opts.signal,
        objectMode: false,
        read() {
          if (pendingChunks.length > 0) {
            while (pendingChunks.length > 0) {
              if (!this.push(pendingChunks.shift())) return;
            }
          }
          if (reading) return;
          reading = true;
          (async () => {
            try {
              if (!iter) {
                iter = typeof iterable[Symbol.asyncIterator] === 'function'
                  ? iterable[Symbol.asyncIterator]()
                  : iterable[Symbol.iterator]();
              }
              while (!this.destroyed) {
                const res = await iter.next();
                if (this.destroyed) return;
                if (res.done) {
                  this.push(null);
                  return;
                }
                const norm = normalizeTransformOutputSync(res.value);
                if (norm.length === 0) continue;
                let keepGoing = true;
                for (let i = 0; i < norm.length; i++) {
                  const buf = Buffer.from(norm[i].buffer, norm[i].byteOffset, norm[i].byteLength);
                  if (keepGoing) keepGoing = this.push(buf);
                  else pendingChunks.push(buf);
                }
                if (!keepGoing) return;
              }
            } catch (err) {
              if (!this.destroyed) this.destroy(err);
            } finally {
              reading = false;
            }
          })();
        },
        destroy(err, cb) {
          if (iter && typeof iter.return === 'function') {
            const it = iter;
            iter = null;
            try {
              Promise.resolve(it.return()).then(() => cb(err), () => cb(err));
              return;
            } catch {}
          }
          cb(err);
        },
      });
      return r;
    }

    function toReadableSync(source, options = {}) {
      if (!source || (typeof source[Symbol.iterator] !== 'function' && typeof source[toStreamable] !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "source" argument must be a sync iterable.', TypeError);
      }
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const opts = options || {};
      if (opts.highWaterMark !== undefined) {
        if (typeof opts.highWaterMark !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.highWaterMark" property must be of type number.', TypeError);
        if (!Number.isInteger(opts.highWaterMark) || opts.highWaterMark < 0) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.highWaterMark" is out of range.', RangeError);
      }
      if (opts.signal !== undefined) validateSiSignal(opts.signal);
      const ReadableCtor = builtins.stream && builtins.stream.Readable;
      if (typeof ReadableCtor !== 'function') throw new Error('stream.Readable is not available');
      const iterable = typeof source[toStreamable] === 'function' ? fromSync(source) : source;
      let iter = null;
      const pendingChunks = [];
      return new ReadableCtor({
        highWaterMark: opts.highWaterMark,
        signal: opts.signal,
        objectMode: false,
        read() {
          try {
            while (pendingChunks.length > 0) {
              if (!this.push(pendingChunks.shift())) return;
            }
            if (!iter) iter = iterable[Symbol.iterator]();
            while (!this.destroyed) {
              const res = iter.next();
              if (res.done) { this.push(null); return; }
              const norm = normalizeTransformOutputSync(res.value);
              if (norm.length === 0) continue;
              let keepGoing = true;
              for (let i = 0; i < norm.length; i++) {
                const buf = Buffer.from(norm[i].buffer, norm[i].byteOffset, norm[i].byteLength);
                if (keepGoing) keepGoing = this.push(buf);
                else pendingChunks.push(buf);
              }
              if (!keepGoing) return;
            }
          } catch (err) {
            if (!this.destroyed) this.destroy(err);
          }
        },
        destroy(err, cb) {
          if (iter && typeof iter.return === 'function') {
            try { iter.return(); } catch {}
          }
          cb(err);
        },
      });
    }

    const fromWritableCache = new WeakMap();
    function fromWritable(writable, options = {}) {
      if (!writable || typeof writable !== 'object' || typeof writable.write !== 'function' || typeof writable.end !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "writable" argument must be a Writable stream.', TypeError);
      }
      if (options !== undefined && (typeof options !== 'object' || options === null || Array.isArray(options))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (writable.writableObjectMode === true) {
        throw nodeErr('ERR_INVALID_STATE', 'Object mode Writable streams are not supported');
      }
      const opts = options || {};
      const backpressure = validateSiBackpressure(opts.backpressure);
      if (backpressure === 'drop-oldest') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', "The property \"options.backpressure\" cannot be 'drop-oldest' for fromWritable()", TypeError);
      }
      const canCache = arguments.length === 1 || (opts.backpressure === undefined && Object.keys(opts).length === 0);
      if (canCache && fromWritableCache.has(writable)) return fromWritableCache.get(writable);
      let totalBytes = 0;
      let closed = false;
      let failed = false;
      let failError = null;
      let needDrain = false;
      const pendingWaiters = new Set();
      const rejectWaiters = (err) => {
        for (const w of Array.from(pendingWaiters)) {
          pendingWaiters.delete(w);
          w.cleanup();
          w.reject(err);
        }
      };
      const onError = (err) => { failed = true; failError = err; rejectWaiters(err); };
      if (typeof writable.on === 'function') {
        writable.on('error', onError);
        writable.on('drain', () => { needDrain = false; });
        writable.on('close', () => { closed = true; });
      }
      const waitDrain = () => new Promise((resolve, reject) => {
        if (failed) return reject(failError);
        if (closed || writable.destroyed || writable.writableEnded) return resolve(false);
        const onD = () => { pendingWaiters.delete(entry); cleanup(); resolve(true); };
        const onE = (e) => { pendingWaiters.delete(entry); cleanup(); reject(e); };
        const onC = () => { pendingWaiters.delete(entry); cleanup(); resolve(false); };
        const cleanup = () => {
          if (typeof writable.removeListener === 'function') {
            writable.removeListener('drain', onD);
            writable.removeListener('error', onE);
            writable.removeListener('close', onC);
          }
        };
        const entry = { reject, cleanup };
        pendingWaiters.add(entry);
        writable.once('drain', onD);
        writable.once('error', onE);
        writable.once('close', onC);
      });
      const wObj = {
        get desiredSize() {
          if (closed || failed || writable.destroyed || writable.writableEnded) return null;
          if (typeof writable.writableHighWaterMark === 'number' && typeof writable.writableLength === 'number') {
            return Math.max(0, writable.writableHighWaterMark - writable.writableLength);
          }
          return needDrain ? 0 : 1;
        },
        writeSync(chunk) {
          encodeWriterChunk(chunk);
          return false;
        },
        writevSync(chunks) {
          if (!Array.isArray(chunks)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
          for (let i = 0; i < chunks.length; i++) encodeWriterChunk(chunks[i]);
          return false;
        },
        async write(chunk) {
          const u8 = encodeWriterChunk(chunk);
          if (failed) throw failError;
          if (closed || writable.writableEnded) {
            throw nodeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
          }
          if (writable.destroyed) {
            throw nodeErr('ERR_INVALID_STATE', 'Writable stream is closed');
          }
          if (needDrain && backpressure === 'strict') {
            throw nodeErr('ERR_INVALID_STATE', 'Backpressure queue limit exceeded', RangeError);
          }
          if (needDrain && backpressure === 'drop-newest') {
            totalBytes += u8.byteLength;
            return;
          }
          totalBytes += u8.byteLength;
          const ok = writable.write(Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength));
          if (!ok) {
            needDrain = true;
            if (backpressure === 'block') await waitDrain();
          }
        },
        writev(chunks) {
          if (!Array.isArray(chunks)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunks" argument must be an instance of Array.', TypeError);
          const encoded = new Array(chunks.length);
          for (let i = 0; i < chunks.length; i++) encoded[i] = encodeWriterChunk(chunks[i]);
          return (async () => {
            if (failed) throw failError;
            if (closed || writable.writableEnded) {
              throw nodeErr('ERR_STREAM_WRITE_AFTER_END', 'write after end');
            }
            if (writable.destroyed) {
              throw nodeErr('ERR_INVALID_STATE', 'Writable stream is closed');
            }
            if (needDrain && backpressure === 'strict') {
              throw nodeErr('ERR_INVALID_STATE', 'Backpressure queue limit exceeded', RangeError);
            }
            if (needDrain && backpressure === 'drop-newest') {
              for (let i = 0; i < encoded.length; i++) totalBytes += encoded[i].byteLength;
              return;
            }
            const canCork = typeof writable.cork === 'function' && typeof writable.uncork === 'function';
            let ok = true;
            if (canCork) writable.cork();
            try {
              for (let i = 0; i < encoded.length; i++) {
                const u8 = encoded[i];
                totalBytes += u8.byteLength;
                if (!writable.write(Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength))) ok = false;
              }
            } finally {
              if (canCork) writable.uncork();
            }
            if (!ok) {
              needDrain = true;
              if (backpressure === 'block') await waitDrain();
            }
          })();
        },
        endSync() {
          return -1;
        },
        end() {
          if (failed) return Promise.reject(failError);
          if (closed || writable.writableEnded) return Promise.resolve(totalBytes);
          closed = true;
          return new Promise((resolve, reject) => {
            const onErr = (e) => reject(e);
            writable.once('error', onErr);
            writable.end(() => {
              if (typeof writable.removeListener === 'function') writable.removeListener('error', onErr);
              resolve(totalBytes);
            });
          });
        },
        fail(reason) {
          failed = true;
          closed = true;
          failError = reason !== undefined ? reason : new Error('Writable failed');
          rejectWaiters(failError);
          if (typeof writable.destroy === 'function') writable.destroy(failError);
        },
        [drainableProtocol]() {
          if (closed || failed || writable.destroyed || writable.writableEnded) return null;
          if (!needDrain) return Promise.resolve(true);
          return waitDrain();
        },
      };
      const disposeFn = () => {
        if (!closed) closed = true;
        rejectWaiters(siAbortErr());
        if (!writable.destroyed && typeof writable.destroy === 'function') writable.destroy();
      };
      if (typeof Symbol.dispose === 'symbol') wObj[Symbol.dispose] = disposeFn;
      if (typeof Symbol.asyncDispose === 'symbol') {
        wObj[Symbol.asyncDispose] = async () => { disposeFn(); };
      }
      if (canCache) fromWritableCache.set(writable, wObj);
      return wObj;
    }

    function toWritable(writer, options = {}) {
      if (!writer || typeof writer !== 'object' || typeof writer.write !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "writer" argument must be a Writer with a write() method.', TypeError);
      }
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const opts = options || {};
      const WritableCtor = builtins.stream && builtins.stream.Writable;
      if (typeof WritableCtor !== 'function') throw new Error('stream.Writable is not available');
      const acceptsOnSyncFalse = Boolean(writer[kPushWriterBlockSync]);
      const w = new WritableCtor({
        highWaterMark: opts.highWaterMark !== undefined ? opts.highWaterMark : Number.MAX_SAFE_INTEGER,
        signal: opts.signal,
        write(chunk, encoding, cb) {
          try {
            const u8 = typeof chunk === 'string'
              ? Buffer.from(chunk, encoding || 'utf8')
              : encodeSiChunk(chunk);
            const view = new Uint8Array(u8.buffer, u8.byteOffset, u8.byteLength);
            if (typeof writer.writeSync === 'function') {
              let syncOk = false;
              let syncThrew = false;
              try {
                syncOk = writer.writeSync(view) === true;
              } catch {
                syncThrew = true;
              }
              if (syncOk) {
                queueMicrotask(() => cb());
                return;
              }
              if (!syncThrew && acceptsOnSyncFalse) {
                Promise.resolve(ondrain(writer)).then(() => cb(), (err) => cb(err));
                return;
              }
            }
            const p = writer.write(view);
            Promise.resolve(p).then(() => cb(), (err) => { this._fromWriteErr = true; cb(err); });
          } catch (err) {
            this._fromWriteErr = true;
            cb(err);
          }
        },
        writev: typeof writer.writev === 'function' ? function(chunks, cb) {
          try {
            const list = chunks.map((entry) => {
              const c = entry.chunk;
              const u8 = typeof c === 'string'
                ? Buffer.from(c, entry.encoding || 'utf8')
                : encodeSiChunk(c);
              return new Uint8Array(u8.buffer, u8.byteOffset, u8.byteLength);
            });
            if (typeof writer.writevSync === 'function') {
              let syncOk = false;
              let syncThrew = false;
              try {
                syncOk = writer.writevSync(list) === true;
              } catch {
                syncThrew = true;
              }
              if (syncOk) {
                queueMicrotask(() => cb());
                return;
              }
              if (!syncThrew && acceptsOnSyncFalse) {
                Promise.resolve(ondrain(writer)).then(() => cb(), (err) => cb(err));
                return;
              }
            }
            Promise.resolve(writer.writev(list)).then(() => cb(), (err) => cb(err));
          } catch (err) {
            cb(err);
          }
        } : undefined,
        final(cb) {
          if (typeof writer.endSync === 'function') {
            try {
              const n = writer.endSync();
              if (typeof n === 'number' && n >= 0) {
                queueMicrotask(() => cb());
                return;
              }
            } catch {}
          }
          if (typeof writer.end === 'function') {
            try {
              Promise.resolve(writer.end()).then(() => cb(), (err) => cb(err));
              return;
            } catch (err) {
              cb(err);
              return;
            }
          }
          cb();
        },
        destroy(err, cb) {
          if (err && typeof writer.fail === 'function') {
            try { writer.fail(err); } catch {}
          }
          const suppress = Boolean(this._fromWriteErr && this.listenerCount('error') === 0);
          this._fromWriteErr = false;
          cb(suppress ? null : err);
        },
      });
      if (typeof writer.writev !== 'function') w._writev = null;
      return w;
    }

    const hasStreamIterFlag2 = Boolean(
      globalThis.process && Array.isArray(globalThis.process.execArgv) &&
      globalThis.process.execArgv.includes('--experimental-stream-iter')
    );
    if (builtins.stream && builtins.stream.Readable && builtins.stream.Readable.prototype) {
      if (typeof builtins.stream.Readable.prototype[toAsyncStreamable] !== 'function' || builtins.stream.Readable.prototype[toAsyncStreamable].__home_lazy) {
        builtins.stream.Readable.prototype[toAsyncStreamable] = function readableToAsyncStreamable() {
          if (!hasStreamIterFlag2) {
            throw nodeErr('ERR_STREAM_ITER_MISSING_FLAG', 'The --experimental-stream-iter flag is required to use Readable[Stream.toAsyncStreamable]', Error);
          }
          const self = this;
          return {
            [kValidatedSource]: true,
            stream: self,
            async *[Symbol.asyncIterator]() {
              if (self.readableEnded || self.destroyed) return;
              let sawEnd = false;
              let sawClose = false;
              let streamErr = null;
              let notify = null;
              const wake = () => { if (notify) { const fn = notify; notify = null; fn(); } };
              const onReadable = () => wake();
              const onEnd = () => { sawEnd = true; wake(); };
              const onClose = () => { sawClose = true; wake(); };
              const onError = (e) => { streamErr = e; wake(); };
              self.on('readable', onReadable);
              self.once('end', onEnd);
              self.once('close', onClose);
              self.once('error', onError);
              const encodeReadableChunk = (chunk) => {
                if (chunk && typeof chunk === 'object' && typeof chunk[toStreamable] === 'function') {
                  chunk = chunk[toStreamable]();
                }
                return encodeSiChunk(chunk);
              };
              try {
                while (true) {
                  const batch = [];
                  let chunk = self.read();
                  if (chunk !== null) {
                    const u8 = encodeReadableChunk(chunk);
                    if (u8.byteLength > 0) batch.push(u8);
                    // Only drain chunks already buffered; do not spin infinitely on sync producers
                    let drainBudget = self.readableLength;
                    let drainCount = 0;
                    while (self.readableHighWaterMark !== 0 && drainBudget > 0 && drainCount < 256 && self.readableLength > 0 && (chunk = self.read()) !== null) {
                      const u8b = encodeReadableChunk(chunk);
                      if (u8b.byteLength > 0) batch.push(u8b);
                      drainBudget -= (self.readableObjectMode ? 1 : Math.max(1, u8b.byteLength));
                      drainCount++;
                    }
                  }
                  if (batch.length > 0) {
                    yield batch;
                    continue;
                  }
                  if (streamErr) throw streamErr;
                  if (sawEnd || self.readableEnded) break;
                  if (sawClose || self.destroyed) {
                    throw nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close');
                  }
                  await new Promise((r) => { notify = r; });
                }
              } finally {
                if (typeof self.removeListener === 'function') {
                  self.removeListener('readable', onReadable);
                  self.removeListener('end', onEnd);
                  self.removeListener('close', onClose);
                  self.removeListener('error', onError);
                }
                if (!sawEnd && !self.readableEnded && !self.destroyed && typeof self.destroy === 'function') {
                  self.destroy();
                }
              }
            },
          };
        };
      }
    }

    const StreamNamespace = Object.freeze({
      push,
      duplex,
      from,
      fromSync,
      pull,
      pullSync,
      pipeTo,
      pipeToSync,
      bytes,
      bytesSync,
      text,
      textSync,
      arrayBuffer,
      arrayBufferSync,
      array,
      arraySync,
      merge,
      broadcast,
      Broadcast,
      share,
      Share,
      shareSync,
      SyncShare,
      tap,
      tapSync,
      ondrain,
      toReadable,
      toReadableSync,
      fromWritable,
      toWritable,
      toStreamable,
      toAsyncStreamable,
      broadcastProtocol,
      shareProtocol,
      shareSyncProtocol,
      drainableProtocol,
    });

    const streamIterMod = Object.assign({ Stream: StreamNamespace }, StreamNamespace);
    let zlibIterMod = null;
    // node:zlib/iter transforms backed by node:zlib
    if (builtins.zlib) {
      const zMod = builtins.zlib;
      const validateZlibIterOpts = (syncFnName, options) => {
        if (!options || typeof options !== 'object') return;
        const isBrotli = syncFnName.startsWith('brotli');
        const isZstd = syncFnName.startsWith('zstd');
        if (options.chunkSize !== undefined) {
          if (typeof options.chunkSize !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.chunkSize" property must be of type number.', TypeError);
          if (!Number.isFinite(options.chunkSize) || options.chunkSize < 64) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.chunkSize" is out of range. Received ${options.chunkSize}`, RangeError);
        }
        if (!isBrotli && !isZstd) {
          if (options.windowBits !== undefined) {
            if (typeof options.windowBits !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.windowBits" property must be of type number.', TypeError);
            if (!Number.isInteger(options.windowBits) || (options.windowBits !== 0 && (options.windowBits < 8 || options.windowBits > 15))) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.windowBits" is out of range. Received ${options.windowBits}`, RangeError);
            }
          }
          if (options.level !== undefined) {
            if (typeof options.level !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.level" property must be of type number.', TypeError);
            if (!Number.isInteger(options.level) || options.level < -1 || options.level > 9) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.level" is out of range. Received ${options.level}`, RangeError);
            }
          }
          if (options.memLevel !== undefined) {
            if (typeof options.memLevel !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.memLevel" property must be of type number.', TypeError);
            if (!Number.isInteger(options.memLevel) || options.memLevel < 1 || options.memLevel > 9) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.memLevel" is out of range. Received ${options.memLevel}`, RangeError);
            }
          }
          if (options.strategy !== undefined) {
            if (typeof options.strategy !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.strategy" property must be of type number.', TypeError);
            if (!Number.isInteger(options.strategy) || options.strategy < 0 || options.strategy > 4) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.strategy" is out of range. Received ${options.strategy}`, RangeError);
            }
          }
          if (options.dictionary !== undefined && !ArrayBuffer.isView(options.dictionary) && !(options.dictionary instanceof ArrayBuffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.dictionary" property must be an instance of Buffer, TypedArray, DataView, or ArrayBuffer.', TypeError);
          }
        }
        if (isBrotli && options.params !== undefined) {
          if (typeof options.params !== 'object' || options.params === null) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.params" property must be of type object.', TypeError);
          }
          for (const key of Object.keys(options.params)) {
            const kNum = Number(key);
            if (!/^\d+$/.test(key) || !Number.isInteger(kNum) || kNum < 0 || kNum > 6) {
              throw nodeErr('ERR_BROTLI_INVALID_PARAM', `${key} is not a valid Brotli parameter`, RangeError);
            }
            const v = options.params[key];
            if (typeof v !== 'number' && typeof v !== 'boolean') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.params[${key}]" property must be of type number or boolean.`, TypeError);
            }
          }
        }
        if (isZstd) {
          if (options.params !== undefined) {
            if (typeof options.params !== 'object' || options.params === null) {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.params" property must be of type object.', TypeError);
            }
            for (const key of Object.keys(options.params)) {
              const kNum = Number(key);
              if (!/^\d+$/.test(key) || !Number.isInteger(kNum) || kNum < 0 || kNum > 1000) {
                throw nodeErr('ERR_ZSTD_INVALID_PARAM', `${key} is not a valid Zstd parameter`, RangeError);
              }
              const v = options.params[key];
              if (typeof v !== 'number' && typeof v !== 'boolean') {
                throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.params[${key}]" property must be of type number or boolean.`, TypeError);
              }
            }
          }
          if (options.pledgedSrcSize !== undefined) {
            if (typeof options.pledgedSrcSize !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.pledgedSrcSize" property must be of type number.', TypeError);
            if (!Number.isInteger(options.pledgedSrcSize) || options.pledgedSrcSize < 0) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.pledgedSrcSize" is out of range. Received ${options.pledgedSrcSize}`, RangeError);
            }
          }
        }
      };
      const invokeZlibIter = (syncFnName, inputBuf, options) => {
        if (typeof zMod[syncFnName] !== 'function') throw new Error(`zlib.${syncFnName} is not available`);
        try {
          return zMod[syncFnName](inputBuf, options);
        } catch (err) {
          if (err && typeof err === 'object') {
            if (syncFnName === 'gunzipSync' || syncFnName === 'inflateSync' || syncFnName === 'inflateRawSync') {
              if (!err.code || err.code === 'Z_BUF_ERROR') err.code = 'Z_DATA_ERROR';
            } else if (syncFnName === 'brotliDecompressSync') {
              if (!err.code || String(err.code).startsWith('ERR_BROTLI_')) err.code = 'ERR__ERROR_FORMAT_PADDING_2';
            } else if (syncFnName === 'zstdDecompressSync') {
              if (!err.code || !String(err.code).startsWith('ZSTD_')) err.code = 'ZSTD_error_prefix_unknown';
            }
          }
          throw err;
        }
      };
      const makeZlibIterTransform = (syncFnName) => function zlibIterTransform(options = {}) {
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        return {
          transform(src, trOpts) {
            const sig = trOpts && trOpts.signal;
            if (src && typeof src[Symbol.asyncIterator] === 'function') {
              return (async function*() {
                validateZlibIterOpts(syncFnName, options);
                const chunks = [];
                for await (const batch of src) {
                  if (sig && sig.aborted) throw siAbortErr(sig);
                  if (batch === null) break;
                  const list = Array.isArray(batch) ? batch : [batch];
                  for (let i = 0; i < list.length; i++) {
                    const u8 = encodeSiChunk(list[i]);
                    if (u8.byteLength > 0) chunks.push(Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength));
                  }
                }
                if (sig && sig.aborted) throw siAbortErr(sig);
                const inputBuf = Buffer.concat(chunks);
                const out = invokeZlibIter(syncFnName, inputBuf, options);
                if (out && out.byteLength > 0) {
                  const resBuf = (Buffer.isBuffer(out) && out.byteOffset === 0 && out.byteLength === out.buffer.byteLength)
                    ? out
                    : Buffer.from(out.buffer, out.byteOffset, out.byteLength);
                  yield [resBuf];
                }
              })();
            }
            return (function*() {
              validateZlibIterOpts(syncFnName, options);
              const chunks = [];
              for (const batch of src) {
                if (batch === null) break;
                const list = Array.isArray(batch) ? batch : [batch];
                for (let i = 0; i < list.length; i++) {
                  const u8 = encodeSiChunk(list[i]);
                  if (u8.byteLength > 0) chunks.push(Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength));
                }
              }
              const inputBuf = Buffer.concat(chunks);
              const out = invokeZlibIter(syncFnName, inputBuf, options);
              if (out && out.byteLength > 0) {
                const resBuf = (Buffer.isBuffer(out) && out.byteOffset === 0 && out.byteLength === out.buffer.byteLength)
                  ? out
                  : Buffer.from(out.buffer, out.byteOffset, out.byteLength);
                yield [resBuf];
              }
            })();
          },
        };
      };
      zlibIterMod = {
        compressGzip: makeZlibIterTransform('gzipSync'),
        compressGzipSync: makeZlibIterTransform('gzipSync'),
        decompressGzip: makeZlibIterTransform('gunzipSync'),
        decompressGzipSync: makeZlibIterTransform('gunzipSync'),
        compressDeflate: makeZlibIterTransform('deflateSync'),
        compressDeflateSync: makeZlibIterTransform('deflateSync'),
        decompressDeflate: makeZlibIterTransform('inflateSync'),
        decompressDeflateSync: makeZlibIterTransform('inflateSync'),
        compressDeflateRaw: makeZlibIterTransform('deflateRawSync'),
        compressDeflateRawSync: makeZlibIterTransform('deflateRawSync'),
        decompressDeflateRaw: makeZlibIterTransform('inflateRawSync'),
        decompressDeflateRawSync: makeZlibIterTransform('inflateRawSync'),
        compressBrotli: makeZlibIterTransform('brotliCompressSync'),
        compressBrotliSync: makeZlibIterTransform('brotliCompressSync'),
        decompressBrotli: makeZlibIterTransform('brotliDecompressSync'),
        decompressBrotliSync: makeZlibIterTransform('brotliDecompressSync'),
        compressZstd: makeZlibIterTransform('zstdCompressSync'),
        compressZstdSync: makeZlibIterTransform('zstdCompressSync'),
        decompressZstd: makeZlibIterTransform('zstdDecompressSync'),
        decompressZstdSync: makeZlibIterTransform('zstdDecompressSync'),
      };
    }
  return { streamIterMod, zlibIterMod };
};
