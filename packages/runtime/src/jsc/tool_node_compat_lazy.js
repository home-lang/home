// Lazy-loaded cold sections of tool_node_compat_ext.js (timers/promises, stream/iter, Web Worker, MIMEType/MIMEParams, perf_hooks).
globalThis.__home_tool_init_compat_lazy = function(deps) {
  'use strict';
  const { nodeErr, builtins, Buffer } = deps;
  const out = {};

    const decodeUtf8Stream = (bytes, state, isFinal, fatal, ignoreBOM) => {
      const parts = [];
      const codes = [];
      const flush = () => {
        if (codes.length > 0) {
          parts.push(String.fromCharCode.apply(null, codes));
          codes.length = 0;
        }
      };
      const pushCode = (c) => {
        codes.push(c);
        if (codes.length >= 4096) flush();
      };
      let i = 0;
      const n = bytes.length;
      while (i < n) {
        const b = bytes[i++];
        if (state.needed === 0) {
          if (b <= 0x7f) {
            if (!state.bomSeen) state.bomSeen = true;
            pushCode(b);
          } else if (b >= 0xc2 && b <= 0xdf) {
            state.needed = 1;
            state.cp = b & 0x1f;
            state.lower = 0x80;
            state.upper = 0xbf;
          } else if (b >= 0xe0 && b <= 0xef) {
            state.needed = 2;
            state.cp = b & 0x0f;
            state.lower = b === 0xe0 ? 0xa0 : 0x80;
            state.upper = b === 0xed ? 0x9f : 0xbf;
          } else if (b >= 0xf0 && b <= 0xf4) {
            state.needed = 3;
            state.cp = b & 0x07;
            state.lower = b === 0xf0 ? 0x90 : 0x80;
            state.upper = b === 0xf4 ? 0x8f : 0xbf;
          } else {
            if (fatal) throw new TypeError('The encoded data was not valid for encoding utf-8');
            if (!state.bomSeen) state.bomSeen = true;
            pushCode(0xfffd);
          }
        } else {
          if (b < state.lower || b > state.upper) {
            state.needed = 0;
            state.cp = 0;
            state.lower = 0x80;
            state.upper = 0xbf;
            i--; // reprocess byte
            if (fatal) throw new TypeError('The encoded data was not valid for encoding utf-8');
            if (!state.bomSeen) state.bomSeen = true;
            pushCode(0xfffd);
          } else {
            state.lower = 0x80;
            state.upper = 0xbf;
            state.cp = (state.cp << 6) | (b & 0x3f);
            state.needed--;
            if (state.needed === 0) {
              const cp = state.cp;
              state.cp = 0;
              if (!state.bomSeen) {
                state.bomSeen = true;
                if (!ignoreBOM && cp === 0xfeff) continue;
              }
              if (cp <= 0xffff) pushCode(cp);
              else {
                const u = cp - 0x10000;
                pushCode(0xd800 | (u >> 10));
                pushCode(0xdc00 | (u & 0x3ff));
              }
            }
          }
        }
      }
      if (isFinal && state.needed > 0) {
        state.needed = 0;
        state.cp = 0;
        state.lower = 0x80;
        state.upper = 0xbf;
        if (fatal) throw new TypeError('The encoded data was not valid for encoding utf-8');
        pushCode(0xfffd);
      }
      flush();
      return parts.join('');
    };

    const chunkToBytes = (chunk) => {
      if (chunk instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && chunk instanceof SharedArrayBuffer)) {
        if (chunk.detached || chunk._homeDetached || chunk.byteLength === 0) return new Uint8Array(0);
        return new Uint8Array(chunk);
      }
      if (ArrayBuffer.isView(chunk)) {
        if ((chunk.buffer && (chunk.buffer.detached || chunk.buffer._homeDetached)) || chunk.byteLength === 0) return new Uint8Array(0);
        return new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      }
      throw new TypeError('The "chunk" argument must be an ArrayBuffer or ArrayBufferView.');
    };

  out.decodeUtf8Stream = decodeUtf8Stream;

  out.initTimersPromises = function initTimersPromises(timerFns) {
    const {
      wrappedSetTimeout, wrappedSetInterval, wrappedSetImmediate,
      wrappedClearTimeout, wrappedClearInterval, wrappedClearImmediate,
    } = timerFns;
    const promisifyCustomSym = Symbol.for('nodejs.util.promisify.custom');
    function makeAbortErr(signal, msg) {
      const e = new Error(msg || 'The operation was aborted');
      e.name = 'AbortError';
      e.code = 'ABORT_ERR';
      if (signal && signal.reason !== undefined && signal.reason !== null) {
        e.cause = signal.reason;
      }
      return e;
    }
    function validateTimersPromiseOpts(options) {
      if (options === undefined) return {};
      if (typeof options !== 'object' || options === null) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options.signal !== undefined) {
        const s = options.signal;
        if (typeof s !== 'object' || s === null || typeof s.aborted !== 'boolean' || typeof s.addEventListener !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
      }
      if (options.ref !== undefined && typeof options.ref !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.ref" property must be of type boolean.', TypeError);
      }
      return options;
    }
    function timersPromiseSetTimeout(delay = 1, value, options) {
      if (typeof delay !== 'number') {
        return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "delay" argument must be of type number.', TypeError));
      }
      let opts;
      try { opts = validateTimersPromiseOpts(options); }
      catch (err) { return Promise.reject(err); }
      const signal = opts.signal;
      if (signal && signal.aborted) return Promise.reject(makeAbortErr(signal));
      return new Promise((resolve, reject) => {
        let onAbort = null;
        const t = wrappedSetTimeout(() => {
          if (signal && onAbort && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
          resolve(value);
        }, delay);
        if (opts.ref === false && t && typeof t.unref === 'function') t.unref();
        if (signal && typeof signal.addEventListener === 'function') {
          onAbort = () => {
            wrappedClearTimeout(t);
            reject(makeAbortErr(signal));
          };
          signal.addEventListener('abort', onAbort, { once: true });
        }
      });
    }
    function timersPromiseSetImmediate(value, options) {
      let opts;
      try { opts = validateTimersPromiseOpts(options); }
      catch (err) { return Promise.reject(err); }
      const signal = opts.signal;
      if (signal && signal.aborted) return Promise.reject(makeAbortErr(signal));
      return new Promise((resolve, reject) => {
        let onAbort = null;
        const t = wrappedSetImmediate(() => {
          if (signal && onAbort && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
          resolve(value);
        });
        if (opts.ref === false && t && typeof t.unref === 'function') t.unref();
        if (signal && typeof signal.addEventListener === 'function') {
          onAbort = () => {
            wrappedClearImmediate(t);
            reject(makeAbortErr(signal));
          };
          signal.addEventListener('abort', onAbort, { once: true });
        }
      });
    }
    function timersPromiseSetInterval(delay = 1, value, options) {
      return (async function*() {
        if (typeof delay !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "delay" argument must be of type number.', TypeError);
        }
        const opts = validateTimersPromiseOpts(options);
        const signal = opts.signal;
        if (signal && signal.aborted) throw makeAbortErr(signal);
        let notYielded = 0;
        let waitingResolve = null;
        let waitingReject = null;
        let aborted = false;
        let abortError = null;
        const timer = wrappedSetInterval(() => {
          notYielded++;
          if (waitingResolve) {
            const r = waitingResolve;
            waitingResolve = null;
            waitingReject = null;
            notYielded--;
            r();
          }
        }, delay);
        if (opts.ref === false && timer && typeof timer.unref === 'function') timer.unref();
        const onAbort = () => {
          aborted = true;
          abortError = makeAbortErr(signal);
          wrappedClearInterval(timer);
          if (waitingReject) {
            const rj = waitingReject;
            waitingResolve = null;
            waitingReject = null;
            rj(abortError);
          }
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', onAbort, { once: true });
        }
        try {
          while (notYielded > 0 || !aborted) {
            if (notYielded > 0) {
              notYielded--;
              yield value;
            } else {
              await new Promise((res, rej) => { waitingResolve = res; waitingReject = rej; });
              if (aborted && notYielded === 0) throw abortError;
              if (notYielded > 0) {
                notYielded--;
                yield value;
              } else {
                yield value;
              }
            }
          }
          throw abortError;
        } finally {
          wrappedClearInterval(timer);
          if (signal && typeof signal.removeEventListener === 'function') {
            signal.removeEventListener('abort', onAbort);
          }
        }
      })();
    }
    Object.defineProperty(timersPromiseSetTimeout, 'name', { value: 'setTimeout', configurable: true });
    Object.defineProperty(timersPromiseSetImmediate, 'name', { value: 'setImmediate', configurable: true });
    Object.defineProperty(timersPromiseSetInterval, 'name', { value: 'setInterval', configurable: true });
    const timersPromisesMod = {
      setTimeout: timersPromiseSetTimeout,
      setImmediate: timersPromiseSetImmediate,
      setInterval: timersPromiseSetInterval,
      scheduler: {
        wait: (delay = 0, options) => {
          if (typeof delay !== 'number') {
            return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "delay" argument must be of type number.', TypeError));
          }
          if (delay < 0 || Number.isNaN(delay)) {
            return Promise.reject(nodeErr('ERR_OUT_OF_RANGE', `The value of "delay" is out of range. Received ${delay}`, RangeError));
          }
          return timersPromiseSetTimeout(delay, undefined, options).catch((e) => {
            if (e && e.code === 'ABORT_ERR' && e.message === 'The operation was aborted') {
              e.message = 'The operation was aborted.';
            }
            throw e;
          });
        },
        yield: () => timersPromiseSetImmediate(undefined),
      },
    };
    return timersPromisesMod;
  };

  out.initStreamIter = function initStreamIter() {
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

    const hasStreamIterFlag = Boolean(
      globalThis.process && Array.isArray(globalThis.process.execArgv) &&
      globalThis.process.execArgv.includes('--experimental-stream-iter')
    );
    const streamIter = {
      from, fromSync, pull, pullSync, pipeTo, pipeToSync,
      bytes, bytesSync, text, textSync, arrayBuffer, arrayBufferSync,
      array, arraySync, push, broadcast, tap, tapSync, merge,
      toStreamable, toAsyncStreamable,
      ondrain: () => Promise.resolve(true),
    };
    globalThis.__home_stream_iter_internal = streamIter;
    if (hasStreamIterFlag) {
      builtins['stream/iter'] = streamIter;
      builtins['node:stream/iter'] = streamIter;
    }
    return streamIter;
  };

  out.initWebWorker = function initWebWorker() {
      const BaseBC = globalThis.BroadcastChannel;
      globalThis.Worker = class WebWorker extends globalThis.EventTarget {
        constructor(scriptURL, _options = {}) {
          super();
          this.onmessage = null;
          this.onerror = null;
          this._terminated = false;
          this._channels = new Set();
          this._workerSelf = null;
          this._pendingMessages = [];
          const rawUrl = scriptURL instanceof URL ? scriptURL.href : String(scriptURL);

          const runWorkerCode = (sourceCode) => {
            if (this._terminated) return;
            const workerInstance = this;
            const ScopedBroadcastChannel = typeof BaseBC === 'function'
              ? class WorkerBroadcastChannel extends BaseBC {
                  constructor(name) {
                    super(name);
                    workerInstance._channels.add(this);
                  }
                  close() {
                    workerInstance._channels.delete(this);
                    super.close();
                  }
                }
              : BaseBC;

            const workerPostMessage = (msg) => {
              if (workerInstance._terminated) return;
              queueMicrotask(() => {
                if (workerInstance._terminated) return;
                const ev = new globalThis.MessageEvent('message', { data: msg });
                try { Object.defineProperty(ev, 'target', { value: workerInstance, configurable: true }); } catch {}
                if (typeof workerInstance.onmessage === 'function') workerInstance.onmessage(ev);
                if (!workerInstance._terminated) workerInstance.dispatchEvent(ev);
              });
            };

            const workerSelf = {
              onmessage: null,
              onerror: null,
              postMessage: workerPostMessage,
              close: () => workerInstance.terminate(),
              BroadcastChannel: ScopedBroadcastChannel,
              addEventListener: () => {},
              removeEventListener: () => {},
            };
            this._workerSelf = workerSelf;

            try {
              const fn = new Function(
                'self',
                'postMessage',
                'close',
                'BroadcastChannel',
                'addEventListener',
                'removeEventListener',
                sourceCode,
              );
              fn.call(
                workerSelf,
                workerSelf,
                workerPostMessage,
                workerSelf.close,
                ScopedBroadcastChannel,
                workerSelf.addEventListener,
                workerSelf.removeEventListener,
              );
              const queued = workerInstance._pendingMessages.splice(0);
              for (let i = 0; i < queued.length; i++) {
                workerInstance._deliverToWorker(queued[i].data, queued[i].ports);
              }
            } catch (err) {
              const ev = typeof globalThis.ErrorEvent === 'function'
                ? new globalThis.ErrorEvent('error', { message: err && err.message ? err.message : String(err), error: err })
                : Object.assign(new globalThis.Event('error'), { message: String(err), error: err });
              if (typeof workerInstance.onerror === 'function') workerInstance.onerror(ev);
              workerInstance.dispatchEvent(ev);
            }
          };

          if (rawUrl.startsWith('blob:')) {
            queueMicrotask(async () => {
              if (this._terminated) return;
              try {
                const blob = builtins.buffer && typeof builtins.buffer.resolveObjectURL === 'function'
                  ? builtins.buffer.resolveObjectURL(rawUrl)
                  : null;
                if (!blob) throw new Error(`Cannot resolve blob URL: ${rawUrl}`);
                const sourceCode = await blob.text();
                runWorkerCode(sourceCode);
              } catch (err) {
                const ev = typeof globalThis.ErrorEvent === 'function'
                  ? new globalThis.ErrorEvent('error', { message: err && err.message ? err.message : String(err), error: err })
                  : Object.assign(new globalThis.Event('error'), { message: String(err), error: err });
                if (typeof this.onerror === 'function') this.onerror(ev);
                this.dispatchEvent(ev);
              }
            });
          } else {
            try {
              const fsPath = rawUrl.startsWith('file://') && builtins.url && typeof builtins.url.fileURLToPath === 'function'
                ? builtins.url.fileURLToPath(rawUrl)
                : rawUrl;
              const sourceCode = builtins.fs.readFileSync(fsPath, 'utf8');
              runWorkerCode(sourceCode);
            } catch (err) {
              queueMicrotask(() => {
                const ev = typeof globalThis.ErrorEvent === 'function'
                  ? new globalThis.ErrorEvent('error', { message: err && err.message ? err.message : String(err), error: err })
                  : Object.assign(new globalThis.Event('error'), { message: String(err), error: err });
                if (typeof this.onerror === 'function') this.onerror(ev);
                this.dispatchEvent(ev);
              });
            }
          }
        }
        _deliverToWorker(data, ports) {
          queueMicrotask(() => {
            if (this._terminated || !this._workerSelf) return;
            const ev = new globalThis.MessageEvent('message', { data, ports: Array.isArray(ports) ? ports : [] });
            if (typeof this._workerSelf.onmessage === 'function') this._workerSelf.onmessage(ev);
          });
        }
        postMessage(data, transfer) {
          if (this._terminated) return;
          const transferList = Array.isArray(transfer)
            ? transfer
            : (transfer && typeof transfer === 'object' && Array.isArray(transfer.transfer) ? transfer.transfer : null);
          const transferredPorts = [];
          const nonPortTransfers = [];
          if (transferList) {
            for (let i = 0; i < transferList.length; i++) {
              const item = transferList[i];
              if (typeof globalThis.MessagePort === 'function' && item instanceof globalThis.MessagePort) {
                transferredPorts.push(item);
              } else {
                nonPortTransfers.push(item);
              }
            }
          }
          let cloned;
          if (typeof globalThis.structuredClone === 'function') {
            try {
              cloned = nonPortTransfers.length > 0
                ? globalThis.structuredClone(data, { transfer: nonPortTransfers })
                : globalThis.structuredClone(data);
            } catch {
              cloned = data;
            }
          } else {
            cloned = data;
          }
          if (!this._workerSelf) {
            this._pendingMessages.push({ data: cloned, ports: transferredPorts });
            return;
          }
          this._deliverToWorker(cloned, transferredPorts);
        }
        terminate() {
          if (this._terminated) return;
          this._terminated = true;
          for (const ch of Array.from(this._channels)) {
            try { ch.close(); } catch {}
          }
          this._channels.clear();
        }
        ref() { return this; }
        unref() { return this; }
      };
    return globalThis.Worker;
  };

  out.initMime = function initMime(utilMod) {
      const HTTP_TOKEN_RE = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
      const HTTP_QUOTED_VALUE_RE = /^[\t \x21-\x7e\x80-\xff]*$/;
      const mimeParamMap = new WeakMap();
      const mimeTypeMap = new WeakMap();
      function checkMimeParamRecv(self) {
        const st = mimeParamMap.get(self);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Invalid receiver for MIMEParams', TypeError);
        return st;
      }
      function checkMimeTypeRecv(self) {
        const st = mimeTypeMap.get(self);
        if (!st) throw nodeErr('ERR_INVALID_THIS', 'Invalid receiver for MIMEType', TypeError);
        return st;
      }
      class MIMEParams {
        constructor() {
          mimeParamMap.set(this, new Map());
        }
        get(name) {
          const m = checkMimeParamRecv(this);
          const k = String(name);
          return m.has(k) ? m.get(k) : null;
        }
        has(name) {
          const m = checkMimeParamRecv(this);
          return m.has(String(name));
        }
        set(name, value) {
          const m = checkMimeParamRecv(this);
          const n = String(name);
          const v = String(value);
          if (!n || !HTTP_TOKEN_RE.test(n)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a parameter name in "${name}" is not valid`, TypeError);
          }
          if (!HTTP_QUOTED_VALUE_RE.test(v)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a parameter value in "${value}" is not valid`, TypeError);
          }
          m.set(n, v);
        }
        delete(name) {
          const m = checkMimeParamRecv(this);
          m.delete(String(name));
        }
        *entries() {
          const m = checkMimeParamRecv(this);
          for (const pair of m.entries()) yield pair;
        }
        *keys() {
          const m = checkMimeParamRecv(this);
          for (const k of m.keys()) yield k;
        }
        *values() {
          const m = checkMimeParamRecv(this);
          for (const v of m.values()) yield v;
        }
        [Symbol.iterator]() { return this.entries(); }
        toString() {
          const m = checkMimeParamRecv(this);
          let out = '';
          for (const [k, v] of m.entries()) {
            if (out.length > 0) out += ';';
            const encoded = (!v || !HTTP_TOKEN_RE.test(v))
              ? '"' + v.replace(/["\\]/g, '\\$&') + '"'
              : v;
            out += `${k}=${encoded}`;
          }
          return out;
        }
        toJSON() { return this.toString(); }
      }
      class MIMEType {
        constructor(input) {
          const raw = String(input).replace(/^[\t\n\r ]+|[\t\n\r ]+$/g, '');
          const slashIdx = raw.indexOf('/');
          if (slashIdx <= 0) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a type in "${input}" is not valid`, TypeError);
          }
          const type = raw.slice(0, slashIdx).toLowerCase();
          if (!HTTP_TOKEN_RE.test(type)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a type in "${input}" is not valid`, TypeError);
          }
          const rest = raw.slice(slashIdx + 1);
          const semiIdx = rest.indexOf(';');
          const rawSub = (semiIdx === -1 ? rest : rest.slice(0, semiIdx)).replace(/[\t\n\r ]+$/, '');
          const subtype = rawSub.toLowerCase();
          if (!subtype || !HTTP_TOKEN_RE.test(subtype)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a subtype in "${input}" is not valid`, TypeError);
          }
          const params = new MIMEParams();
          const pm = mimeParamMap.get(params);
          if (semiIdx !== -1) {
            let pos = semiIdx + 1;
            const pstr = rest;
            while (pos < pstr.length) {
              while (pos < pstr.length && (pstr[pos] === ' ' || pstr[pos] === '\t' || pstr[pos] === '\n' || pstr[pos] === '\r')) pos++;
              let nameStart = pos;
              while (pos < pstr.length && pstr[pos] !== ';' && pstr[pos] !== '=') pos++;
              const pName = pstr.slice(nameStart, pos).toLowerCase();
              if (pos >= pstr.length) break;
              if (pstr[pos] === ';') { pos++; continue; }
              pos++; // skip '='
              let pVal = '';
              let wasQuoted = false;
              if (pos < pstr.length && pstr[pos] === '"') {
                wasQuoted = true;
                pos++;
                while (pos < pstr.length) {
                  const ch = pstr[pos++];
                  if (ch === '"') break;
                  if (ch === '\\' && pos < pstr.length) pVal += pstr[pos++];
                  else pVal += ch;
                }
                while (pos < pstr.length && pstr[pos] !== ';') pos++;
              } else {
                const vStart = pos;
                while (pos < pstr.length && pstr[pos] !== ';') pos++;
                pVal = pstr.slice(vStart, pos).replace(/[\t\n\r ]+$/, '');
              }
              if (pos < pstr.length && pstr[pos] === ';') pos++;
              if (pName && (wasQuoted || pVal.length > 0) && HTTP_TOKEN_RE.test(pName) && HTTP_QUOTED_VALUE_RE.test(pVal) && !pm.has(pName)) {
                pm.set(pName, pVal);
              }
            }
          }
          mimeTypeMap.set(this, { type, subtype, params });
        }
        get type() { return checkMimeTypeRecv(this).type; }
        set type(v) {
          const st = checkMimeTypeRecv(this);
          const s = String(v).toLowerCase();
          if (!s || !HTTP_TOKEN_RE.test(s)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a type in "${v}" is not valid`, TypeError);
          }
          st.type = s;
        }
        get subtype() { return checkMimeTypeRecv(this).subtype; }
        set subtype(v) {
          const st = checkMimeTypeRecv(this);
          const s = String(v).toLowerCase();
          if (!s || !HTTP_TOKEN_RE.test(s)) {
            throw nodeErr('ERR_INVALID_MIME_SYNTAX', `The MIME syntax for a subtype in "${v}" is not valid`, TypeError);
          }
          st.subtype = s;
        }
        get essence() {
          const st = checkMimeTypeRecv(this);
          return `${st.type}/${st.subtype}`;
        }
        get params() { return checkMimeTypeRecv(this).params; }
        toString() {
          const st = checkMimeTypeRecv(this);
          const ps = st.params.toString();
          return ps ? `${st.type}/${st.subtype};${ps}` : `${st.type}/${st.subtype}`;
        }
        toJSON() { return this.toString(); }
      }
      utilMod.MIMEType = MIMEType;
      utilMod.MIMEParams = MIMEParams;
    return { MIMEType, MIMEParams };
  };

  out.initPerfHooks = function initPerfHooks(perf, perfProto, nativeMonotonicNs, nativeRusageMs) {
    let perfEntries = [];
    let resourceTimingBufferSize = 250;
    let resourceTimingBufferFullHandler = null;
    const activeObservers = new Set();
    const PerfEntryBase = globalThis.PerformanceEntry || class PerformanceEntry {
      toJSON() {
        return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration };
      }
    };

    function defineEntryFields(target, name, entryType, startTime, duration) {
      Object.defineProperties(target, {
        name: { value: String(name), enumerable: true, configurable: true },
        entryType: { value: String(entryType), enumerable: true, configurable: true },
        startTime: { value: Number(startTime) || 0, enumerable: true, configurable: true },
        duration: { value: Number(duration) || 0, enumerable: true, configurable: true },
      });
    }

    class PerformanceMeasure {
      constructor(name, startTime, duration, detail) {
        defineEntryFields(this, name, 'measure', startTime, duration);
        this.detail = detail;
      }
      toJSON() {
        return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration, detail: this.detail };
      }
    }
    Object.setPrototypeOf(PerformanceMeasure.prototype, PerfEntryBase.prototype);
    globalThis.PerformanceMeasure = PerformanceMeasure;

    class PerformanceResourceTiming {
      constructor(init) {
        const startTime = Number(init.startTime) || 0;
        const duration = Math.max(0, Number(init.duration) || 0);
        defineEntryFields(this, init.name || '', 'resource', startTime, duration);
        this.initiatorType = String(init.initiatorType || 'fetch');
        this.deliveryType = String(init.deliveryType || '');
        this.nextHopProtocol = String(init.nextHopProtocol || 'http/1.1');
        this.workerStart = Number(init.workerStart) || 0;
        this.redirectStart = Number(init.redirectStart) || 0;
        this.redirectEnd = Number(init.redirectEnd) || 0;
        this.fetchStart = Number(init.fetchStart !== undefined ? init.fetchStart : startTime);
        this.domainLookupStart = Number(init.domainLookupStart !== undefined ? init.domainLookupStart : this.fetchStart);
        this.domainLookupEnd = Number(init.domainLookupEnd !== undefined ? init.domainLookupEnd : this.domainLookupStart);
        this.connectStart = Number(init.connectStart !== undefined ? init.connectStart : this.domainLookupEnd);
        this.connectEnd = Number(init.connectEnd !== undefined ? init.connectEnd : this.connectStart);
        this.secureConnectionStart = Number(init.secureConnectionStart) || 0;
        this.requestStart = Number(init.requestStart !== undefined ? init.requestStart : this.connectEnd);
        this.responseStart = Number(init.responseStart !== undefined ? init.responseStart : this.requestStart);
        this.responseEnd = Number(init.responseEnd !== undefined ? init.responseEnd : (startTime + duration));
        this.transferSize = Number(init.transferSize) || 0;
        this.encodedBodySize = Number(init.encodedBodySize) || 0;
        this.decodedBodySize = Number(init.decodedBodySize) || 0;
        this.responseStatus = Number(init.responseStatus) || 0;
        this.serverTiming = Array.isArray(init.serverTiming) ? init.serverTiming : [];
      }
      toJSON() {
        return {
          name: this.name,
          entryType: this.entryType,
          startTime: this.startTime,
          duration: this.duration,
          initiatorType: this.initiatorType,
          nextHopProtocol: this.nextHopProtocol,
          fetchStart: this.fetchStart,
          requestStart: this.requestStart,
          responseStart: this.responseStart,
          responseEnd: this.responseEnd,
          transferSize: this.transferSize,
          encodedBodySize: this.encodedBodySize,
          decodedBodySize: this.decodedBodySize,
          responseStatus: this.responseStatus,
        };
      }
    }
    Object.setPrototypeOf(PerformanceResourceTiming.prototype, PerfEntryBase.prototype);
    globalThis.PerformanceResourceTiming = PerformanceResourceTiming;

    class PerformanceObserverEntryList {
      constructor(entries = []) { this._entries = entries.slice(); }
      getEntries() { return this._entries.slice(); }
      getEntriesByType(t) { return this._entries.filter(e => e.entryType === String(t)); }
      getEntriesByName(n, t) { return this._entries.filter(e => e.name === String(n) && (t === undefined || e.entryType === String(t))); }
    }
    globalThis.PerformanceObserverEntryList = PerformanceObserverEntryList;

    function notifyPerfObservers(entry) {
      if (activeObservers.size === 0) return;
      for (const obs of activeObservers) {
        if (!obs._types.has(entry.entryType)) continue;
        obs._queue.push(entry);
        if (!obs._scheduled) {
          obs._scheduled = true;
          queueMicrotask(() => {
            obs._scheduled = false;
            if (!obs._connected || obs._queue.length === 0) return;
            const batch = obs._queue.splice(0, obs._queue.length);
            const list = new PerformanceObserverEntryList(batch);
            try { obs._cb(list, obs); } catch {}
          });
        }
      }
    }

    class PerformanceObserver {
      constructor(callback) {
        if (typeof callback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        this._cb = callback;
        this._types = new Set();
        this._queue = [];
        this._connected = false;
        this._scheduled = false;
      }
      observe(options) {
        if (!options || typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options.entryTypes !== undefined && options.type !== undefined) {
          throw new TypeError('Cannot specify both "entryTypes" and "type" in PerformanceObserver.observe()');
        }
        if (Array.isArray(options.entryTypes)) {
          if (options.entryTypes.length === 0) throw new TypeError('entryTypes must not be empty');
          this._types = new Set(options.entryTypes.map(String));
        } else if (typeof options.type === 'string') {
          this._types.add(options.type);
          if (options.buffered) {
            const existing = perfEntries.filter(e => e.entryType === options.type);
            if (existing.length > 0) {
              this._queue.push(...existing);
              if (!this._scheduled) {
                this._scheduled = true;
                queueMicrotask(() => {
                  this._scheduled = false;
                  if (!this._connected || this._queue.length === 0) return;
                  const batch = this._queue.splice(0, this._queue.length);
                  try { this._cb(new PerformanceObserverEntryList(batch), this); } catch {}
                });
              }
            }
          }
        } else {
          throw new TypeError('PerformanceObserver.observe() requires "entryTypes" or "type"');
        }
        this._connected = true;
        activeObservers.add(this);
      }
      disconnect() {
        this._connected = false;
        this._queue.length = 0;
        this._types.clear();
        activeObservers.delete(this);
      }
      takeRecords() {
        return this._queue.splice(0, this._queue.length);
      }
    }
    PerformanceObserver.supportedEntryTypes = Object.freeze(['mark', 'measure', 'resource', 'function', 'http', 'http2', 'net', 'dns', 'gc']);
    globalThis.PerformanceObserver = PerformanceObserver;

    perfProto.clearResourceTimings = function clearResourceTimings() {
      perfEntries = perfEntries.filter(e => e.entryType !== 'resource');
    };
    perfProto.setResourceTimingBufferSize = function setResourceTimingBufferSize(maxSize) {
      // WebIDL unsigned long conversion (ToUint32) (#873)
      const n = Number(maxSize);
      resourceTimingBufferSize = Number.isFinite(n) && n > 0 ? (n >>> 0) : 0;
    };
    if (!('onresourcetimingbufferfull' in perfProto)) {
      Object.defineProperty(perfProto, 'onresourcetimingbufferfull', {
        get() { return resourceTimingBufferFullHandler; },
        set(fn) { resourceTimingBufferFullHandler = typeof fn === 'function' ? fn : null; },
        configurable: true,
        enumerable: true,
      });
    }

    perfProto.markResourceTiming = function markResourceTiming(timingInfo, requestedUrl, initiatorType, _global, _cacheMode, bodyInfo, responseStatus) {
      const ti = timingInfo && typeof timingInfo === 'object' ? timingInfo : {};
      const bi = bodyInfo && typeof bodyInfo === 'object' ? bodyInfo : {};
      const startTime = typeof ti.startTime === 'number' ? ti.startTime : perf.now();
      const endTime = typeof ti.endTime === 'number' ? ti.endTime : perf.now();
      const entry = new PerformanceResourceTiming({
        name: String(requestedUrl || ti.name || ''),
        startTime,
        duration: Math.max(0, endTime - startTime),
        initiatorType: String(initiatorType || 'fetch'),
        fetchStart: typeof ti.startTime === 'number' ? ti.startTime : startTime,
        requestStart: typeof ti.finalConnectionTimingInfo?.domainLookupStartTime === 'number' ? ti.finalConnectionTimingInfo.domainLookupStartTime : startTime,
        responseStart: typeof ti.postRedirectStartTime === 'number' ? ti.postRedirectStartTime : endTime,
        responseEnd: endTime,
        encodedBodySize: Number(bi.encodedBodySize) || 0,
        decodedBodySize: Number(bi.decodedBodySize) || 0,
        transferSize: Number(bi.encodedBodySize) || 0,
        responseStatus: Number(responseStatus) || 0,
      });
      const currentResources = perfEntries.reduce((acc, e) => acc + (e.entryType === 'resource' ? 1 : 0), 0);
      if (currentResources < resourceTimingBufferSize) {
        perfEntries.push(entry);
      } else if (typeof resourceTimingBufferFullHandler === 'function') {
        try { resourceTimingBufferFullHandler({ type: 'resourcetimingbufferfull', target: perf }); } catch {}
      }
      notifyPerfObservers(entry);
      return entry;
    };

    perfProto.mark = function mark(name, options) {
      const startTime = (options && typeof options.startTime === 'number') ? options.startTime : perf.now();
      const entry = {
        name: String(name),
        entryType: 'mark',
        startTime,
        duration: 0,
        detail: options && 'detail' in options ? options.detail : null,
        toJSON() { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration, detail: this.detail }; },
      };
      Object.setPrototypeOf(entry, (globalThis.PerformanceMark || PerfEntryBase).prototype);
      perfEntries.push(entry);
      notifyPerfObservers(entry);
      return entry;
    };
    perfProto.measure = function measure(name, startOrOptions, endMark) {
      let startTime = 0;
      let endTime = perf.now();
      let detail = null;
      const findMarkTime = (markName) => {
        for (let i = perfEntries.length - 1; i >= 0; i--) {
          if (perfEntries[i].entryType === 'mark' && perfEntries[i].name === markName) {
            return perfEntries[i].startTime;
          }
        }
        return 0;
      };
      if (startOrOptions && typeof startOrOptions === 'object') {
        detail = 'detail' in startOrOptions ? startOrOptions.detail : null;
        if (typeof startOrOptions.start === 'number') startTime = startOrOptions.start;
        else if (typeof startOrOptions.start === 'string') startTime = findMarkTime(startOrOptions.start);
        if (typeof startOrOptions.end === 'number') endTime = startOrOptions.end;
        else if (typeof startOrOptions.end === 'string') endTime = findMarkTime(startOrOptions.end);
        else if (typeof startOrOptions.duration === 'number') endTime = startTime + startOrOptions.duration;
      } else {
        if (typeof startOrOptions === 'string') startTime = findMarkTime(startOrOptions);
        if (typeof endMark === 'string') endTime = findMarkTime(endMark);
      }
      const entry = new PerformanceMeasure(name, startTime, endTime - startTime, detail);
      perfEntries.push(entry);
      notifyPerfObservers(entry);
      return entry;
    };
    perfProto.timerify = function timerify(fn, _options) {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
      }
      const wrapped = function timerified(...args) {
        const startTime = perf.now();
        try {
          return Reflect.apply(fn, this, args);
        } finally {
          const duration = Math.max(0, perf.now() - startTime);
          const entry = {
            name: fn.name || 'anonymous',
            entryType: 'function',
            startTime,
            duration,
            detail: args,
            toJSON() { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration }; },
          };
          Object.setPrototypeOf(entry, PerfEntryBase.prototype);
          perfEntries.push(entry);
          notifyPerfObservers(entry);
        }
      };
      Object.defineProperty(wrapped, 'name', { value: `timerified ${fn.name}`, configurable: true });
      Object.defineProperty(wrapped, 'length', { value: fn.length, configurable: true });
      return wrapped;
    };
    if (!perf.nodeTiming) {
      Object.defineProperty(perf, 'nodeTiming', {
        configurable: true,
        enumerable: true,
        get() {
          const nowMs = Math.max(0, perf.now());
          return {
            name: 'node',
            entryType: 'node',
            startTime: 0,
            duration: nowMs,
            nodeStart: 0,
            v8Start: 0,
            bootstrapComplete: Math.min(nowMs, 1),
            environment: 0,
            loopStart: 0,
            loopExit: -1,
            idleTime: 0,
          };
        },
      });
    }
    perfProto.eventLoopUtilization = function eventLoopUtilization(u1, u2) {
      const wallMs = Math.max(0, perf.now());
      const ru = typeof nativeRusageMs === 'function' ? nativeRusageMs() : null;
      const activeMs = ru ? Math.min(wallMs, Math.max(0, ru.totalMs)) : 0;
      const idleMs = Math.max(0, wallMs - activeMs);
      if (u1 !== undefined) {
        const base = u2 !== undefined ? u2 : { idle: idleMs, active: activeMs };
        const dIdle = Math.max(0, (u2 !== undefined ? u1.idle - u2.idle : base.idle - u1.idle));
        const dActive = Math.max(0, (u2 !== undefined ? u1.active - u2.active : base.active - u1.active));
        const sum = dIdle + dActive;
        return { idle: dIdle, active: dActive, utilization: sum > 0 ? dActive / sum : 0 };
      }
      const sum = idleMs + activeMs;
      return { idle: idleMs, active: activeMs, utilization: sum > 0 ? activeMs / sum : 0 };
    };
    perfProto._hasObserversFor = function _hasObserversFor(type) {
      if (activeObservers.size === 0) return false;
      for (const obs of activeObservers) {
        if (obs._types && obs._types.has(type)) return true;
      }
      return false;
    };
    perfProto._recordEntry = function _recordEntry(entry) {
      const t = entry && entry.entryType;
      if (t === 'mark' || t === 'measure' || t === 'resource') {
        perfEntries.push(entry);
      }
      notifyPerfObservers(entry);
      return entry;
    };
    perfProto.getEntries = function getEntries() { return perfEntries.slice(); };
    perfProto.getEntriesByType = function getEntriesByType(type) { return perfEntries.filter(e => e.entryType === String(type)); };
    perfProto.getEntriesByName = function getEntriesByName(name, type) {
      return perfEntries.filter(e => e.name === String(name) && (type === undefined || e.entryType === String(type)));
    };
    perfProto.clearMarks = function clearMarks(name) {
      perfEntries = perfEntries.filter(e => e.entryType !== 'mark' || (name !== undefined && e.name !== String(name)));
    };
    perfProto.clearMeasures = function clearMeasures(name) {
      perfEntries = perfEntries.filter(e => e.entryType !== 'measure' || (name !== undefined && e.name !== String(name)));
    };

    // #869: Independent EventLoopDelayMonitor histograms backed by native monotonic nanoseconds
    class IntervalHistogram {
      constructor(resolutionMs) {
        this._resolutionMs = resolutionMs;
        this._resolutionNs = resolutionMs * 1_000_000;
        this._enabled = false;
        this._timer = null;
        this._lastNs = 0;
        this._samples = [];
        this._sorted = null;
        this._exceeds = 0;
      }
      _nowNs() {
        return typeof nativeMonotonicNs === 'function' ? nativeMonotonicNs() : perf.now() * 1_000_000;
      }
      enable() {
        if (this._enabled) return false;
        this._enabled = true;
        this._lastNs = this._nowNs();
        this._timer = setInterval(() => {
          if (!this._enabled) return;
          const now = this._nowNs();
          const elapsed = now - this._lastNs;
          this._lastNs = now;
          const delay = Math.max(1, Math.round(elapsed - this._resolutionNs));
          if (delay > 3_600_000_000_000) this._exceeds++;
          else { this._samples.push(delay); this._sorted = null; }
        }, this._resolutionMs);
        if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        return true;
      }
      disable() {
        if (!this._enabled) return false;
        this._enabled = false;
        if (this._timer !== null) {
          clearInterval(this._timer);
          this._timer = null;
        }
        if (this._samples.length === 0) {
          const now = this._nowNs();
          const elapsed = now - this._lastNs;
          if (elapsed > 0) {
            const delay = Math.max(1, Math.round(elapsed - this._resolutionNs));
            if (delay > 3_600_000_000_000) this._exceeds++;
            else { this._samples.push(delay); this._sorted = null; }
          }
        }
        return true;
      }
      reset() {
        this._samples.length = 0;
        this._sorted = null;
        this._exceeds = 0;
        this._lastNs = this._nowNs();
      }
      get count() { return this._samples.length; }
      get countBigInt() { return BigInt(this._samples.length); }
      get exceeds() { return this._exceeds; }
      get exceedsBigInt() { return BigInt(this._exceeds); }
      get min() {
        if (this._samples.length === 0) return 9223372036854776000;
        let m = this._samples[0];
        for (let i = 1; i < this._samples.length; i++) if (this._samples[i] < m) m = this._samples[i];
        return m;
      }
      get minBigInt() {
        if (this._samples.length === 0) return 9223372036854775807n;
        return BigInt(Math.trunc(this.min));
      }
      get max() {
        if (this._samples.length === 0) return 0;
        let m = this._samples[0];
        for (let i = 1; i < this._samples.length; i++) if (this._samples[i] > m) m = this._samples[i];
        return m;
      }
      get maxBigInt() { return BigInt(Math.trunc(this.max)); }
      get mean() {
        if (this._samples.length === 0) return NaN;
        let s = 0;
        for (let i = 0; i < this._samples.length; i++) s += this._samples[i];
        return s / this._samples.length;
      }
      get stddev() {
        if (this._samples.length === 0) return NaN;
        const m = this.mean;
        let sumSq = 0;
        for (let i = 0; i < this._samples.length; i++) {
          const d = this._samples[i] - m;
          sumSq += d * d;
        }
        return Math.sqrt(sumSq / this._samples.length);
      }
      percentile(p) {
        if (typeof p !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "percentile" argument must be of type number.', TypeError);
        }
        if (Number.isNaN(p) || p <= 0 || p > 100) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "percentile" is out of range. It must be > 0 and <= 100.', RangeError);
        }
        if (this._samples.length === 0) return 0;
        if (this._sorted === null) {
          this._sorted = this._samples.slice().sort((a, b) => a - b);
        }
        const sorted = this._sorted;
        const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1));
        return sorted[idx];
      }
      percentileBigInt(p) { return BigInt(Math.trunc(this.percentile(p))); }
      get percentiles() {
        if (this._samples.length === 0) return new Map([[100, 0]]);
        const map = new Map();
        for (const p of [50, 75, 90, 99, 99.9, 100]) {
          map.set(p, this.percentile(p));
        }
        return map;
      }
      get percentilesBigInt() {
        if (this._samples.length === 0) return new Map([[100, 0n]]);
        const map = new Map();
        for (const p of [50, 75, 90, 99, 99.9, 100]) {
          map.set(p, this.percentileBigInt(p));
        }
        return map;
      }
      ref() {
        if (this._timer && typeof this._timer.ref === 'function') this._timer.ref();
        return this;
      }
      unref() {
        if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
        return this;
      }
    }

    class RecordableHistogram extends IntervalHistogram {
      constructor(lowest = 1, highest = Number.MAX_SAFE_INTEGER, figures = 3) {
        super(10);
        this._lowest = lowest;
        this._highest = highest;
        this._figures = figures;
        this._prevDeltaNs = null;
      }
      record(val) {
        let num;
        if (typeof val === 'bigint') {
          if (val < 1n) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "val" is out of range. It must be >= 1.', RangeError);
          num = Number(val);
        } else if (typeof val === 'number') {
          if (!Number.isInteger(val) || val < 1) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "val" is out of range. It must be >= 1.', RangeError);
          num = val;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "val" argument must be of type number or bigint.', TypeError);
        }
        if (num > this._highest) {
          this._exceeds++;
          return;
        }
        this._samples.push(Math.max(this._lowest, num));
        this._sorted = null;
      }
      recordDelta() {
        const now = this._nowNs();
        if (this._prevDeltaNs !== null) {
          const delta = Math.max(1, now - this._prevDeltaNs);
          this.record(delta);
        }
        this._prevDeltaNs = now;
      }
      add(other) {
        if (!(other instanceof IntervalHistogram)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "other" argument must be an instance of Histogram.', TypeError);
        }
        for (let i = 0; i < other._samples.length; i++) {
          this._samples.push(other._samples[i]);
        }
        this._sorted = null;
        this._exceeds += other._exceeds;
      }
    }

    function createHistogram(options = {}) {
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const o = options || {};
      if (o.lowest !== undefined && typeof o.lowest !== 'number' && typeof o.lowest !== 'bigint') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.lowest" property must be of type number or bigint.', TypeError);
      }
      if (o.highest !== undefined && typeof o.highest !== 'number' && typeof o.highest !== 'bigint') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.highest" property must be of type number or bigint.', TypeError);
      }
      if (o.figures !== undefined && typeof o.figures !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.figures" property must be of type number.', TypeError);
      }
      const lowest = o.lowest !== undefined ? Number(o.lowest) : 1;
      const highest = o.highest !== undefined ? Number(o.highest) : Number.MAX_SAFE_INTEGER;
      const figures = o.figures !== undefined ? o.figures : 3;
      if (!Number.isFinite(lowest) || lowest < 1) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.lowest" is out of range.', RangeError);
      }
      if (!Number.isFinite(highest) || highest < 2 * lowest) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.highest" is out of range.', RangeError);
      }
      if (!Number.isInteger(figures) || figures < 1 || figures > 5) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.figures" is out of range.', RangeError);
      }
      return new RecordableHistogram(lowest, highest, figures);
    }

    function monitorEventLoopDelay(options = {}) {
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const res = options && options.resolution !== undefined ? options.resolution : 10;
      if (typeof res !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.resolution" property must be of type number.', TypeError);
      }
      if (!Number.isInteger(res) || res < 1 || res > 2147483647) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.resolution" is out of range.', RangeError);
      }
      return new IntervalHistogram(res);
    }

    if (builtins.perf_hooks) {
      builtins.perf_hooks.performance = perf;
      if (typeof builtins.perf_hooks.Performance !== 'function' && perf && typeof perf.constructor === 'function') {
        builtins.perf_hooks.Performance = perf.constructor;
      }
      if (typeof builtins.perf_hooks.eventLoopUtilization !== 'function' && typeof perf.eventLoopUtilization === 'function') {
        builtins.perf_hooks.eventLoopUtilization = perf.eventLoopUtilization.bind(perf);
      }
      if (typeof builtins.perf_hooks.timerify !== 'function' && typeof perf.timerify === 'function') {
        builtins.perf_hooks.timerify = perf.timerify.bind(perf);
      }
      builtins.perf_hooks.PerformanceEntry = PerfEntryBase;
      builtins.perf_hooks.PerformanceMark = globalThis.PerformanceMark;
      builtins.perf_hooks.PerformanceMeasure = PerformanceMeasure;
      builtins.perf_hooks.PerformanceResourceTiming = PerformanceResourceTiming;
      builtins.perf_hooks.PerformanceObserver = PerformanceObserver;
      builtins.perf_hooks.PerformanceObserverEntryList = PerformanceObserverEntryList;
      builtins.perf_hooks.monitorEventLoopDelay = monitorEventLoopDelay;
      builtins.perf_hooks.createHistogram = createHistogram;
      builtins.perf_hooks.createSlidingWindowHistogram = function createSlidingWindowHistogram(options = {}) {
        return createHistogram(options);
      };
      builtins.perf_hooks.importHistogram = function importHistogram(data) {
        const h = createHistogram();
        if (Array.isArray(data)) {
          for (let i = 0; i < data.length; i++) if (typeof data[i] === 'number' && data[i] >= 1) h.record(data[i]);
        }
        return h;
      };
      builtins.perf_hooks.Histogram = IntervalHistogram;
      builtins.perf_hooks.IntervalHistogram = IntervalHistogram;
      builtins.perf_hooks.RecordableHistogram = RecordableHistogram;
      builtins.perf_hooks.constants = Object.freeze({
        NODE_PERFORMANCE_GC_MAJOR: 4,
        NODE_PERFORMANCE_GC_MINOR: 1,
        NODE_PERFORMANCE_GC_MINOR_MARK_SWEEP: 2,
        NODE_PERFORMANCE_GC_INCREMENTAL: 8,
        NODE_PERFORMANCE_GC_WEAKCB: 16,
        NODE_PERFORMANCE_GC_FLAGS_NO: 0,
        NODE_PERFORMANCE_GC_FLAGS_CONSTRUCT_RETAINED: 2,
        NODE_PERFORMANCE_GC_FLAGS_FORCED: 4,
        NODE_PERFORMANCE_GC_FLAGS_SYNCHRONOUS_PHANTOM_PROCESSING: 8,
        NODE_PERFORMANCE_GC_FLAGS_ALL_AVAILABLE_GARBAGE: 16,
        NODE_PERFORMANCE_GC_FLAGS_ALL_EXTERNAL_MEMORY: 32,
        NODE_PERFORMANCE_GC_FLAGS_SCHEDULE_IDLE: 64,
      });
      if (builtins['node:perf_hooks'] && builtins['node:perf_hooks'] !== builtins.perf_hooks) {
        Object.assign(builtins['node:perf_hooks'], builtins.perf_hooks);
      }
    }
  };

    out.initCompressionStreams = function initCompressionStreams() {
  if (typeof globalThis.TransformStream === 'function') {
    const FORMATS = {
      gzip: [() => builtins.zlib.gzipSync, () => builtins.zlib.gunzipSync],
      deflate: [() => builtins.zlib.deflateSync, () => builtins.zlib.inflateSync],
      'deflate-raw': [() => builtins.zlib.deflateRawSync, () => builtins.zlib.inflateRawSync],
      brotli: [() => builtins.zlib.brotliCompressSync, () => builtins.zlib.brotliDecompressSync],
      zstd: [() => builtins.zlib.zstdCompressSync, () => builtins.zlib.zstdDecompressSync],
    };
    const compState = new WeakMap();
    const decompState = new WeakMap();
    const toStreamChunkBuf = (chunk) => {
      if (chunk === null) {
        throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not write null values to stream', TypeError);
      }
      if (typeof chunk === 'string') return Buffer.from(chunk, 'utf8');
      if (Buffer.isBuffer(chunk)) {
        if (typeof SharedArrayBuffer === 'function' && chunk.buffer instanceof SharedArrayBuffer) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
        }
        return chunk;
      }
      if (ArrayBuffer.isView(chunk)) {
        if (typeof SharedArrayBuffer === 'function' && chunk.buffer instanceof SharedArrayBuffer) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
        }
        return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      }
      if (chunk instanceof ArrayBuffer) return Buffer.from(chunk);
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
    };
    globalThis.CompressionStream = class CompressionStream {
      constructor(format) {
        const key = String(format);
        const entry = Object.prototype.hasOwnProperty.call(FORMATS, key) ? FORMATS[key] : null;
        if (!entry) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `Failed to construct 'CompressionStream': 1st argument '${key}' is not a valid enum value of type CompressionFormat.`, TypeError);
        }
        const chunks = [];
        const ts = new globalThis.TransformStream({
          transform(chunk) {
            chunks.push(toStreamChunkBuf(chunk));
          },
          flush(controller) {
            const out = entry[0]()(Buffer.concat(chunks));
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
        compState.set(this, ts);
      }
      get readable() {
        const ts = compState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type CompressionStream', TypeError);
        return ts.readable;
      }
      get writable() {
        const ts = compState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type CompressionStream', TypeError);
        return ts.writable;
      }
    };
    Object.defineProperty(globalThis.CompressionStream.prototype, Symbol.toStringTag, {
      value: 'CompressionStream', configurable: true,
    });
    globalThis.DecompressionStream = class DecompressionStream {
      constructor(format) {
        const key = String(format);
        const entry = Object.prototype.hasOwnProperty.call(FORMATS, key) ? FORMATS[key] : null;
        if (!entry) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `Failed to construct 'DecompressionStream': 1st argument '${key}' is not a valid enum value of type CompressionFormat.`, TypeError);
        }
        const chunks = [];
        const ts = new globalThis.TransformStream({
          transform(chunk) {
            chunks.push(toStreamChunkBuf(chunk));
          },
          flush(controller) {
            let out;
            try {
              out = entry[1]()(Buffer.concat(chunks));
            } catch (err) {
              if (key === 'brotli' && err && typeof err === 'object' && (!err.code || String(err.code).startsWith('ERR_BROTLI_'))) {
                err.code = 'ERR__ERROR_FORMAT_PADDING_2';
              }
              const te = new TypeError(err && err.message ? err.message : 'Decompression failed');
              if (err && err.code) te.code = err.code;
              if (err !== undefined) te.cause = err;
              throw te;
            }
            controller.enqueue(new Uint8Array(out.buffer, out.byteOffset, out.byteLength));
          },
        });
        decompState.set(this, ts);
      }
      get readable() {
        const ts = decompState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type DecompressionStream', TypeError);
        return ts.readable;
      }
      get writable() {
        const ts = decompState.get(this);
        if (!ts) throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type DecompressionStream', TypeError);
        return ts.writable;
      }
    };
    Object.defineProperty(globalThis.DecompressionStream.prototype, Symbol.toStringTag, {
      value: 'DecompressionStream', configurable: true,
    });
  }


    return {
      CompressionStream: globalThis.CompressionStream,
      DecompressionStream: globalThis.DecompressionStream,
    };
  };

  out.initModuleExt = function initModuleExt(modMod) {
    if (typeof modMod.findPackageJSON !== 'function') {
      modMod.findPackageJSON = function findPackageJSON(specifier, base) {
        if (typeof specifier !== 'string' && !(specifier instanceof URL)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "specifier" argument must be of type string or an instance of URL.', TypeError);
        }
        if (base !== undefined && typeof base !== 'string' && !(base instanceof URL)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "base" argument must be of type string or an instance of URL.', TypeError);
        }
        const fsApi = builtins.fs;
        const pathApi = builtins.path;
        const urlApi = builtins.url;
        if (!fsApi || !pathApi) return undefined;
        const toFsPath = (v) => {
          if (v instanceof URL) return urlApi && urlApi.fileURLToPath ? urlApi.fileURLToPath(v) : v.pathname;
          if (typeof v === 'string' && v.startsWith('file://')) return urlApi && urlApi.fileURLToPath ? urlApi.fileURLToPath(v) : v.slice(7);
          return String(v);
        };
        const specStr = specifier instanceof URL ? toFsPath(specifier) : specifier;
        if (base === undefined && typeof specifier === 'string' && !specifier.startsWith('file://') && !pathApi.isAbsolute(specStr)) {
          throw nodeErr('ERR_UNSUPPORTED_RESOLVE_REQUEST', `Failed to resolve module specifier '${specifier}' without a base URL`, TypeError);
        }
        const basePath = base !== undefined ? toFsPath(base) : (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
        const baseDir = fsApi.existsSync(basePath) && fsApi.statSync(basePath).isDirectory() ? basePath : pathApi.dirname(basePath);
        let startPath;
        if (specStr.startsWith('file://')) {
          startPath = toFsPath(specStr);
        } else if (specStr.startsWith('.') || pathApi.isAbsolute(specStr)) {
          startPath = pathApi.resolve(baseDir, specStr);
        } else {
          // Bare package specifier: search upward for node_modules/<specStr>/package.json
          const parts = specStr.startsWith('@') ? specStr.split('/').slice(0, 2).join('/') : specStr.split('/')[0];
          let dir = baseDir;
          for (;;) {
            const candidate = pathApi.join(dir, 'node_modules', parts, 'package.json');
            if (fsApi.existsSync(candidate)) return candidate;
            const parent = pathApi.dirname(dir);
            if (parent === dir) return undefined;
            dir = parent;
          }
        }
        let dir = startPath;
        if (fsApi.existsSync(dir)) {
          try { if (!fsApi.statSync(dir).isDirectory()) dir = pathApi.dirname(dir); } catch { dir = pathApi.dirname(dir); }
        } else {
          dir = pathApi.dirname(dir);
        }
        for (;;) {
          const candidate = pathApi.join(dir, 'package.json');
          if (fsApi.existsSync(candidate)) return candidate;
          const parent = pathApi.dirname(dir);
          if (parent === dir) return undefined;
          dir = parent;
        }
      };
    }

    if (typeof modMod.SourceMap !== 'function') {
      const VLQ_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      const VLQ_LOOKUP = new Int8Array(128).fill(-1);
      for (let i = 0; i < VLQ_CHARS.length; i++) VLQ_LOOKUP[VLQ_CHARS.charCodeAt(i)] = i;

      function decodeSourceMapMappings(payload) {
        const entries = [];
        const mappings = typeof payload.mappings === 'string' ? payload.mappings : '';
        const sources = Array.isArray(payload.sources) ? payload.sources : [];
        const names = Array.isArray(payload.names) ? payload.names : [];
        let genLine = 0;
        let genCol = 0;
        let srcIdx = 0;
        let origLine = 0;
        let origCol = 0;
        let nameIdx = 0;
        let hasSeenName = false;
        let i = 0;
        const len = mappings.length;
        const readVLQ = () => {
          let result = 0;
          let shift = 0;
          while (i < len) {
            const code = mappings.charCodeAt(i++);
            const digit = code < 128 ? VLQ_LOOKUP[code] : -1;
            if (digit === -1) break;
            result |= (digit & 31) << shift;
            shift += 5;
            if ((digit & 32) === 0) break;
          }
          const neg = (result & 1) === 1;
          const val = result >>> 1;
          return neg ? -val : val;
        };
        while (i < len) {
          const ch = mappings.charCodeAt(i);
          if (ch === 59) { // ';'
            genLine++;
            genCol = 0;
            i++;
            continue;
          }
          if (ch === 44) { // ','
            i++;
            continue;
          }
          genCol += readVLQ();
          let originalSource;
          let originalLine;
          let originalColumn;
          let name;
          if (i < len && mappings.charCodeAt(i) !== 44 && mappings.charCodeAt(i) !== 59) {
            srcIdx += readVLQ();
            origLine += readVLQ();
            origCol += readVLQ();
            originalSource = sources[srcIdx];
            originalLine = origLine;
            originalColumn = origCol;
            if (i < len && mappings.charCodeAt(i) !== 44 && mappings.charCodeAt(i) !== 59) {
              nameIdx += readVLQ();
              hasSeenName = true;
              name = names[nameIdx];
            } else if (hasSeenName) {
              name = names[nameIdx];
            }
            while (i < len && mappings.charCodeAt(i) !== 44 && mappings.charCodeAt(i) !== 59) {
              readVLQ();
            }
          }
          entries.push({
            generatedLine: genLine,
            generatedColumn: genCol,
            originalSource,
            originalLine,
            originalColumn,
            name,
          });
        }
        return entries;
      }

      const kSmPayload = Symbol('kSmPayload');
      const kSmEntries = Symbol('kSmEntries');
      const kSmLineLengths = Symbol('kSmLineLengths');
      class SourceMap {
        constructor(payload, options) {
          if (!payload || typeof payload !== 'object') {
            const recv = payload === undefined ? ' Received undefined'
              : (payload === null ? ' Received null' : ` Received type ${typeof payload} (${typeof payload === 'string' ? `'${payload}'` : String(payload)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "payload" argument must be of type object.${recv}`, TypeError);
          }
          if (options !== undefined && (options === null || typeof options !== 'object')) {
            const recv = options === null ? ' Received null' : ` Received type ${typeof options} (${typeof options === 'string' ? `'${options}'` : String(options)})`;
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${recv}`, TypeError);
          }
          this[kSmPayload] = payload;
          this[kSmEntries] = decodeSourceMapMappings(payload);
          this[kSmLineLengths] = options && Array.isArray(options.lineLengths) ? options.lineLengths : undefined;
        }
        get payload() { return this[kSmPayload]; }
        get lineLengths() { return this[kSmLineLengths]; }
        findEntry(lineOffset, columnOffset) {
          if (typeof lineOffset !== 'number' || typeof columnOffset !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "lineOffset" and "columnOffset" arguments must be of type number.', TypeError);
          }
          const entries = this[kSmEntries];
          let lo = 0, hi = entries.length - 1, idx = -1;
          while (lo <= hi) {
            const mid = (lo + hi) >>> 1;
            const e = entries[mid];
            if (e.generatedLine < lineOffset || (e.generatedLine === lineOffset && e.generatedColumn <= columnOffset)) {
              idx = mid;
              lo = mid + 1;
            } else {
              hi = mid - 1;
            }
          }
          if (idx >= 0 && entries[idx].generatedLine === lineOffset) {
            return Object.assign({}, entries[idx]);
          }
          return {};
        }
        findOrigin(lineNumber, columnNumber) {
          if (typeof lineNumber !== 'number' || typeof columnNumber !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "lineNumber" and "columnNumber" arguments must be of type number.', TypeError);
          }
          const entry = this.findEntry(lineNumber - 1, columnNumber - 1);
          if (!entry || entry.originalSource === undefined) return {};
          return {
            name: entry.name,
            fileName: entry.originalSource,
            lineNumber: entry.originalLine + 1,
            columnNumber: entry.originalColumn + 1,
          };
        }
      }
      modMod.SourceMap = SourceMap;
    }

    const smSupport = { enabled: false, nodeModules: false, generatedCode: false };
    if (typeof modMod.getSourceMapsSupport !== 'function') {
      modMod.getSourceMapsSupport = function getSourceMapsSupport() {
        return Object.assign(Object.create(null), smSupport);
      };
    }
    if (typeof modMod.setSourceMapsSupport !== 'function') {
      modMod.setSourceMapsSupport = function setSourceMapsSupport(enabled, options) {
        if (typeof enabled !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "enabled" argument must be of type boolean.', TypeError);
        }
        if (options !== undefined && (options === null || typeof options !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options) {
          if (options.nodeModules !== undefined && typeof options.nodeModules !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.nodeModules" property must be of type boolean.', TypeError);
          }
          if (options.generatedCode !== undefined && typeof options.generatedCode !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.generatedCode" property must be of type boolean.', TypeError);
          }
        }
        smSupport.enabled = enabled;
        if (options) {
          if (typeof options.nodeModules === 'boolean') smSupport.nodeModules = options.nodeModules;
          if (typeof options.generatedCode === 'boolean') smSupport.generatedCode = options.generatedCode;
        }
      };
    }
    if (typeof modMod.findSourceMap !== 'function') {
      modMod.findSourceMap = function findSourceMap(filePath) {
        if (typeof filePath !== 'string') return undefined;
        const fsApi = builtins.fs;
        const pathApi = builtins.path;
        if (!fsApi || !pathApi) return undefined;
        const clean = filePath.startsWith('file://') && builtins.url && builtins.url.fileURLToPath
          ? builtins.url.fileURLToPath(filePath)
          : filePath;
        if (!fsApi.existsSync(clean)) return undefined;
        try {
          const src = fsApi.readFileSync(clean, 'utf8');
          const m = /\/\/[#@]\s*sourceMappingURL=([^\s]+)\s*$/m.exec(src);
          if (!m) return undefined;
          const ref = m[1];
          let payload;
          if (ref.startsWith('data:')) {
            const b64Idx = ref.indexOf('base64,');
            if (b64Idx !== -1) payload = JSON.parse(Buffer.from(ref.slice(b64Idx + 7), 'base64').toString('utf8'));
          } else {
            const mapPath = pathApi.resolve(pathApi.dirname(clean), ref);
            if (fsApi.existsSync(mapPath)) payload = JSON.parse(fsApi.readFileSync(mapPath, 'utf8'));
          }
          return payload ? new modMod.SourceMap(payload) : undefined;
        } catch {
          return undefined;
        }
      };
    }
    if (typeof modMod.stripTypeScriptTypes !== 'function') {
      modMod.stripTypeScriptTypes = function stripTypeScriptTypes(code, options) {
        if (typeof code !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string.', TypeError);
        }
        if (options !== undefined && (options === null || typeof options !== 'object' || Array.isArray(options))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = options || {};
        const mode = opts.mode !== undefined ? opts.mode : 'strip';
        if (mode !== 'strip' && mode !== 'transform') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The option "options.mode" must be 'strip' or 'transform'. Received '${mode}'`, TypeError);
        }
        if (opts.sourceMap !== undefined && typeof opts.sourceMap !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.sourceMap" property must be of type boolean.', TypeError);
        }
        if (opts.sourceMap === true && mode === 'strip') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The option "options.sourceMap" cannot be true when "options.mode" is "strip".', TypeError);
        }
        if (opts.sourceUrl !== undefined && typeof opts.sourceUrl !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.sourceUrl" property must be of type string.', TypeError);
        }
        let out;
        if (globalThis.Bun && typeof globalThis.Bun.Transpiler === 'function') {
          const transpiler = new globalThis.Bun.Transpiler({ loader: 'ts' });
          out = transpiler.transformSync(code);
        } else {
          out = code
            .replace(/^\s*import\s+type\s+[^;\n]+[;\n]/gm, '')
            .replace(/^\s*(?:export\s+)?interface\s+\w+(?:<[^>]*>)?(?:\s+extends\s+[^{]+)?\{[^}]*\}/gm, '')
            .replace(/^\s*(?:export\s+)?type\s+\w+(?:<[^>]*>)?\s*=\s*[^;\n]+;?/gm, '')
            .replace(/\s+as\s+[A-Za-z_$][\w$.<>[\]|&\s]*(?=[,;)\]}\n])/g, '');
        }
        if (opts.sourceUrl) {
          out = `${out}\n//# sourceURL=${opts.sourceUrl}`;
        }
        return out;
      };
    }

    if (typeof modMod.registerHooks !== 'function') {
      const registeredHooks = [];
      modMod.registerHooks = function registerHooks(hooks) {
        if (!hooks || typeof hooks !== 'object' || Array.isArray(hooks)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hooks" argument must be of type object.', TypeError);
        }
        if (hooks.resolve !== undefined && typeof hooks.resolve !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hooks.resolve" property must be of type function.', TypeError);
        }
        if (hooks.load !== undefined && typeof hooks.load !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hooks.load" property must be of type function.', TypeError);
        }
        const entry = { resolve: hooks.resolve || null, load: hooks.load || null, active: true };
        registeredHooks.push(entry);
        const deregister = () => {
          if (!entry.active) return;
          entry.active = false;
          const idx = registeredHooks.indexOf(entry);
          if (idx !== -1) registeredHooks.splice(idx, 1);
        };
        return {
          deregister,
          [Symbol.dispose]: deregister,
        };
      };
      modMod._registeredHooks = registeredHooks;
    }
    if (typeof modMod.runMain !== 'function') {
      modMod.runMain = function runMain(mainId) {
        const target = mainId !== undefined ? String(mainId) : (globalThis.process && globalThis.process.argv && globalThis.process.argv[1]);
        if (target && globalThis.Home && typeof globalThis.Home._loadMain === 'function') {
          return globalThis.Home._loadMain(target);
        }
        if (target && typeof modMod.createRequire === 'function') {
          const req = modMod.createRequire(target);
          return req(target);
        }
      };
      modMod._defaultRunMain = modMod.runMain;
    }
    if (typeof modMod._debug !== 'function') {
      modMod._debug = (builtins.util && typeof builtins.util.debuglog === 'function')
        ? builtins.util.debuglog('module')
        : function _debug() {};
    }
    if (typeof modMod._findPath !== 'function') {
      modMod._findPath = function _findPath(request, paths, isMain) {
        if (typeof request !== 'string' || !request) return false;
        if (typeof modMod.isBuiltin === 'function' && modMod.isBuiltin(request)) return false;
        const searchPaths = Array.isArray(paths) ? paths : [];
        if (searchPaths.length === 0 && !request.startsWith('/')) return false;
        const dirs = request.startsWith('/') ? [''] : searchPaths;
        const fsMod = builtins.fs;
        const pathMod = builtins.path;
        const exts = ['', '.js', '.json', '.node', '.mjs', '.cjs', '.ts', '.tsx'];
        for (let i = 0; i < dirs.length; i++) {
          const baseDir = dirs[i];
          if (fsMod && pathMod) {
            const candidateBase = baseDir ? pathMod.resolve(baseDir, request) : request;
            for (let j = 0; j < exts.length; j++) {
              const cand = candidateBase + exts[j];
              try {
                if (fsMod.statSync(cand).isFile()) return cand;
              } catch {}
            }
            try {
              if (fsMod.statSync(candidateBase).isDirectory()) {
                for (let j = 1; j < exts.length; j++) {
                  const idx = pathMod.join(candidateBase, 'index' + exts[j]);
                  try {
                    if (fsMod.statSync(idx).isFile()) return idx;
                  } catch {}
                }
              }
            } catch {}
          }
          try {
            const syntheticFile = baseDir ? `${baseDir}/index.js` : '/index.js';
            const resolved = modMod._resolveFilename(request, { id: syntheticFile, filename: syntheticFile, paths: searchPaths }, Boolean(isMain), { paths: searchPaths });
            if (typeof resolved === 'string') return resolved;
          } catch {}
        }
        return false;
      };
    }
    if (typeof modMod._load !== 'function') {
      modMod._load = function _load(request, parent, isMain) {
        if (typeof request !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "request" argument must be of type string.', TypeError);
        }
        if (request in builtins) return builtins[request];
        const bare = request.startsWith('node:') ? request.slice(5) : request;
        if (bare in builtins) return builtins[bare];
        const baseFile = (parent && typeof parent.filename === 'string' && parent.filename)
          ? parent.filename
          : ((globalThis.process && typeof globalThis.process.cwd === 'function') ? globalThis.process.cwd() + '/index.js' : '/index.js');
        if (typeof modMod.createRequire === 'function') {
          return modMod.createRequire(baseFile)(request);
        }
        throw nodeErr('MODULE_NOT_FOUND', `Cannot find module '${request}'`, Error);
      };
    }
    if (typeof modMod._preloadModules !== 'function') {
      modMod._preloadModules = function _preloadModules(requests) {
        if (!Array.isArray(requests) || requests.length === 0) return;
        for (let i = 0; i < requests.length; i++) {
          modMod._load(requests[i], null, false);
        }
      };
    }
    if (typeof modMod.register !== 'function') {
      modMod.register = function register(specifier, parentURL, options) {
        const isUrl = specifier instanceof URL;
        if (typeof specifier !== 'string' && !isUrl) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "specifier" argument must be of type string or an instance of URL.', TypeError);
        }
        const specStr = isUrl ? specifier.href : specifier;
        let opts = options;
        let parent = parentURL;
        if (parentURL && typeof parentURL === 'object' && !(parentURL instanceof URL)) {
          opts = parentURL;
          parent = opts.parentURL;
        }
        let targetPath = specStr;
        if (specStr.startsWith('file://') && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          targetPath = builtins.url.fileURLToPath(specStr);
        }
        const base = parent ? String(parent) : undefined;
        try {
          const loaded = modMod._load(targetPath, base ? { filename: base.startsWith('file://') && builtins.url && builtins.url.fileURLToPath ? builtins.url.fileURLToPath(base) : base } : null, false);
          if (loaded && (typeof loaded.resolve === 'function' || typeof loaded.load === 'function') && typeof modMod.registerHooks === 'function') {
            modMod.registerHooks(loaded);
          }
        } catch {}
      };
    }


    const extNames = ['findPackageJSON', 'SourceMap', 'findSourceMap', 'getSourceMapsSupport', 'setSourceMapsSupport', 'stripTypeScriptTypes', 'registerHooks', '_registeredHooks', 'runMain', '_defaultRunMain', '_debug', '_findPath', '_load', '_preloadModules', 'register'];
    for (let i = 0; i < extNames.length; i++) {
      const k = extNames[i];
      const v = modMod[k];
      Object.defineProperty(modMod, k, { value: v, writable: true, enumerable: true, configurable: true });
      if (modMod.Module) Object.defineProperty(modMod.Module, k, { value: v, writable: true, enumerable: true, configurable: true });
      if (builtins['node:module'] && builtins['node:module'] !== modMod) {
        Object.defineProperty(builtins['node:module'], k, { value: v, writable: true, enumerable: true, configurable: true });
      }
    }
    return modMod;
  };

  out.initPosixIdSetters = function initPosixIdSetters() {
  // process POSIX identity setters (setuid, setgid, seteuid, setegid, setgroups, initgroups)
  if (typeof globalThis.process === 'object' && globalThis.process && globalThis.process.platform !== 'win32') {
    const proc = globalThis.process;
    const fmtIdRecv = (val) => {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      if (typeof val === 'string') return ` Received type string ('${val}')`;
      if (typeof val === 'number') return ` Received type number (${val})`;
      if (typeof val === 'boolean') return ` Received type boolean (${val})`;
      if (typeof val === 'bigint') return ` Received type bigint (${val}n)`;
      if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
      if (typeof val === 'function') return ` Received function ${val.name}`;
      if (Array.isArray(val)) return ' Received an instance of Array';
      return ` Received an instance of ${(val.constructor && val.constructor.name) || 'Object'}`;
    };
    let passwdMap = null;
    let groupMap = null;
    const loadEtcMap = (file) => {
      const m = new Map();
      try {
        const text = builtins.fs.readFileSync(file, 'utf8');
        for (const line of text.split('\n')) {
          if (!line || line[0] === '#') continue;
          const parts = line.split(':');
          if (parts.length >= 3 && parts[0]) {
            const n = Number(parts[2]);
            if (Number.isInteger(n) && n >= 0) m.set(parts[0], n);
          }
        }
      } catch {}
      return m;
    };
    const lookupUserId = (name) => {
      if (!passwdMap) {
        passwdMap = loadEtcMap('/etc/passwd');
        if (passwdMap.size === 0) {
          passwdMap.set('root', 0);
          passwdMap.set('nobody', 65534);
          try { const u = builtins.os.userInfo(); if (u && u.username) passwdMap.set(u.username, u.uid >= 0 ? u.uid : 1000); } catch {}
        }
      }
      return passwdMap.has(name) ? passwdMap.get(name) : -1;
    };
    const lookupGroupId = (name) => {
      if (!groupMap) {
        groupMap = loadEtcMap('/etc/group');
        if (groupMap.size === 0) {
          groupMap.set('root', 0);
          groupMap.set('wheel', 0);
          groupMap.set('staff', 20);
          groupMap.set('nobody', 65534);
          groupMap.set('nogroup', 65534);
        }
      }
      return groupMap.has(name) ? groupMap.get(name) : -1;
    };
    const validatePosixId = (id, name, isGroup) => {
      if (typeof id !== 'number' && typeof id !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number or string.${fmtIdRecv(id)}`, TypeError);
      }
      if (typeof id === 'number') {
        if (!Number.isInteger(id) || id < 0 || id > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. Received ${id}`, RangeError);
        }
        return id === 0 ? 0 : id;
      }
      const numId = isGroup ? lookupGroupId(id) : lookupUserId(id);
      if (numId < 0) {
        throw nodeErr('ERR_UNKNOWN_CREDENTIAL', `${isGroup ? 'Group' : 'User'} identifier does not exist: ${id}`);
      }
      return numId;
    };
    const origGetUid = typeof proc.getuid === 'function' ? proc.getuid.bind(proc) : null;
    const origGetEuid = typeof proc.geteuid === 'function' ? proc.geteuid.bind(proc) : null;
    const origGetGid = typeof proc.getgid === 'function' ? proc.getgid.bind(proc) : null;
    const origGetEgid = typeof proc.getegid === 'function' ? proc.getegid.bind(proc) : null;
    const trackedIds = { uid: null, euid: null, gid: null, egid: null };
    if (origGetUid) proc.getuid = () => (trackedIds.uid !== null ? trackedIds.uid : origGetUid());
    if (origGetEuid) proc.geteuid = () => (trackedIds.euid !== null ? trackedIds.euid : origGetEuid());
    if (origGetGid) proc.getgid = () => (trackedIds.gid !== null ? trackedIds.gid : origGetGid());
    if (origGetEgid) proc.getegid = () => (trackedIds.egid !== null ? trackedIds.egid : origGetEgid());
    const makeIdSetter = (origFn, getterName, argName, isGroup, trackKeys) => function(id) {
      const resolvedNum = validatePosixId(id, argName, isGroup);
      if (origFn) {
        try {
          return origFn.call(proc, id);
        } catch (err) {
          if (err && typeof err.message === 'string' && /^EPERM,\s*/.test(err.message)) {
            err.message = err.message.replace(/^EPERM,\s*/, 'EPERM: ');
          }
          throw err;
        }
      }
      const cur = typeof proc[getterName] === 'function' ? proc[getterName]() : undefined;
      if (cur !== undefined && resolvedNum === cur) return;
      const curEuid = typeof proc.geteuid === 'function' ? proc.geteuid() : undefined;
      if (curEuid === 0) {
        if (resolvedNum >= 0x80000000) {
          const einval = new Error(`EINVAL: invalid argument, ${argName}`);
          einval.code = 'EINVAL';
          throw einval;
        }
        for (let i = 0; i < trackKeys.length; i++) trackedIds[trackKeys[i]] = resolvedNum;
        return;
      }
      const err = new Error(`EPERM: operation not permitted, ${argName}`);
      err.code = 'EPERM';
      throw err;
    };
    proc.setuid = makeIdSetter(typeof proc.setuid === 'function' ? proc.setuid : null, 'getuid', 'id', false, ['uid', 'euid']);
    proc.setgid = makeIdSetter(typeof proc.setgid === 'function' ? proc.setgid : null, 'getgid', 'id', true, ['gid', 'egid']);
    proc.seteuid = makeIdSetter(typeof proc.seteuid === 'function' ? proc.seteuid : null, 'geteuid', 'id', false, ['euid']);
    proc.setegid = makeIdSetter(typeof proc.setegid === 'function' ? proc.setegid : null, 'getegid', 'id', true, ['egid']);
    {
      const origSetgroups = typeof proc.setgroups === 'function' ? proc.setgroups : null;
      proc.setgroups = function setgroups(groups) {
        if (!Array.isArray(groups)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "groups" argument must be of type Array.${fmtIdRecv(groups)}`, TypeError);
        }
        for (let i = 0; i < groups.length; i++) validatePosixId(groups[i], `groups[${i}]`, true);
        if (origSetgroups) return origSetgroups.call(proc, groups);
        const err = new Error('EPERM: operation not permitted, setgroups');
        err.code = 'EPERM';
        throw err;
      };
    }
    {
      const origInitgroups = typeof proc.initgroups === 'function' ? proc.initgroups : null;
      proc.initgroups = function initgroups(user, extraGroup) {
        validatePosixId(user, 'user', false);
        validatePosixId(extraGroup, 'extraGroup', true);
        if (origInitgroups) return origInitgroups.call(proc, user, extraGroup);
        const err = new Error('EPERM: operation not permitted, initgroups');
        err.code = 'EPERM';
        throw err;
      };
    }
  }


  };

    out.initTextDecoderCompat = function initTextDecoderCompat(OrigTextDecoder) {
    globalThis.TextDecoder = OrigTextDecoder;
  // WHATWG TextDecoder Node.js error codes (ERR_ENCODING_NOT_SUPPORTED, ERR_ENCODING_INVALID_ENCODED_DATA, ERR_INVALID_ARG_TYPE)
  // + exact WHATWG streaming UTF-8 / UTF-16LE / UTF-16BE decoding (arbitrary chunk splits, BOM, strict surrogates/overlongs).
  if (typeof globalThis.TextDecoder === 'function') {
    const OrigTextDecoder = globalThis.TextDecoder;
    const NON_WHATWG_WS_OR_NUL_RE = /[\u0000\u000b\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]/;
    const UTF_ENCODING_MAP = {
      'unicode-1-1-utf-8': 'utf-8',
      'unicode11utf8': 'utf-8',
      'unicode20utf8': 'utf-8',
      'utf-8': 'utf-8',
      'utf8': 'utf-8',
      'x-unicode20utf8': 'utf-8',
      'csunicode': 'utf-16le',
      'iso-10646-ucs-2': 'utf-16le',
      'ucs-2': 'utf-16le',
      'unicode': 'utf-16le',
      'unicodefeff': 'utf-16le',
      'utf-16': 'utf-16le',
      'utf-16le': 'utf-16le',
      'unicodefffe': 'utf-16be',
      'utf-16be': 'utf-16be',
    };
    const tdState = new WeakMap();
    const tdResetState = (st) => {
      st.u8Cp = 0;
      st.u8Seen = 0;
      st.u8Needed = 0;
      st.u8Lower = 0x80;
      st.u8Upper = 0xBF;
      st.u16LeadByte = -1;
      st.u16LeadSurr = -1;
      st.bomSeen = false;
    };
    const fastNativeUtf8 = new OrigTextDecoder('utf-8', { fatal: true, ignoreBOM: true });
    const tdDecodeUtf8 = (st, bytes, stream) => {
      const fatal = st.fatal;
      const ignoreBOM = st.ignoreBOM;
      let cp = st.u8Cp;
      let seen = st.u8Seen;
      let needed = st.u8Needed;
      let lower = st.u8Lower;
      let upper = st.u8Upper;
      let bomSeen = st.bomSeen;
      let out = '';
      let startIdx = 0;
      if (needed === 0 && bytes.length >= 256) {
        let fastStart = 0;
        if (!bomSeen && !ignoreBOM && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
          fastStart = 3;
        }
        let safeEnd = bytes.length;
        if (stream && safeEnd > fastStart) {
          // Hold back any trailing incomplete UTF-8 sequence (at most 3 bytes)
          const minBack = Math.max(fastStart, safeEnd - 3);
          for (let j = safeEnd - 1; j >= minBack; j--) {
            const bj = bytes[j];
            if (bj < 0x80) break;
            if ((bj & 0xC0) === 0x80) continue;
            const needLen = (bj >= 0xC2 && bj <= 0xDF) ? 2 : (bj >= 0xE0 && bj <= 0xEF) ? 3 : (bj >= 0xF0 && bj <= 0xF4) ? 4 : 1;
            if (needLen > safeEnd - j) safeEnd = j;
            break;
          }
        }
        if (safeEnd > fastStart) {
          try {
            const sub = (fastStart === 0 && safeEnd === bytes.length) ? bytes : bytes.subarray(fastStart, safeEnd);
            const fastStr = fastNativeUtf8.decode(sub);
            if (typeof fastStr === 'string' && fastStr.indexOf('\uFFFD') === -1) {
              out = fastStr;
              bomSeen = true;
              startIdx = safeEnd;
            }
          } catch {}
        }
      }
      const fail = () => {
        tdResetState(st);
        throw nodeErr('ERR_ENCODING_INVALID_ENCODED_DATA', 'The encoded data was not valid for encoding utf-8', TypeError);
      };
      const emitCp = (codePoint) => {
        if (!bomSeen) {
          bomSeen = true;
          if (!ignoreBOM && codePoint === 0xFEFF) return;
        }
        if (codePoint <= 0xFFFF) {
          out += String.fromCharCode(codePoint);
        } else {
          const v = codePoint - 0x10000;
          out += String.fromCharCode(0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF));
        }
      };
      for (let i = startIdx; i < bytes.length; i++) {
        const b = bytes[i];
        if (needed === 0) {
          if (b <= 0x7F) {
            emitCp(b);
          } else if (b >= 0xC2 && b <= 0xDF) {
            needed = 1;
            cp = b & 0x1F;
            lower = 0x80;
            upper = 0xBF;
          } else if (b >= 0xE0 && b <= 0xEF) {
            needed = 2;
            cp = b & 0x0F;
            lower = b === 0xE0 ? 0xA0 : 0x80;
            upper = b === 0xED ? 0x9F : 0xBF;
          } else if (b >= 0xF0 && b <= 0xF4) {
            needed = 3;
            cp = b & 0x07;
            lower = b === 0xF0 ? 0x90 : 0x80;
            upper = b === 0xF4 ? 0x8F : 0xBF;
          } else {
            if (fatal) fail();
            emitCp(0xFFFD);
          }
        } else {
          if (b < lower || b > upper) {
            cp = 0;
            needed = 0;
            seen = 0;
            lower = 0x80;
            upper = 0xBF;
            i--;
            if (fatal) fail();
            emitCp(0xFFFD);
          } else {
            lower = 0x80;
            upper = 0xBF;
            cp = (cp << 6) | (b & 0x3F);
            seen++;
            if (seen === needed) {
              const decoded = cp;
              cp = 0;
              needed = 0;
              seen = 0;
              emitCp(decoded);
            }
          }
        }
      }
      if (!stream) {
        const incomplete = needed !== 0;
        tdResetState(st);
        if (incomplete) {
          if (fatal) fail();
          if (!bomSeen) bomSeen = true;
          out += '\uFFFD';
        }
      } else {
        st.u8Cp = cp;
        st.u8Seen = seen;
        st.u8Needed = needed;
        st.u8Lower = lower;
        st.u8Upper = upper;
        st.bomSeen = bomSeen;
      }
      return out;
    };
    const tdDecodeUtf16 = (st, bytes, stream, isBE) => {
      const fatal = st.fatal;
      const ignoreBOM = st.ignoreBOM;
      const encName = isBE ? 'utf-16be' : 'utf-16le';
      let leadByte = st.u16LeadByte;
      let leadSurr = st.u16LeadSurr;
      let bomSeen = st.bomSeen;
      let out = '';
      const fail = () => {
        tdResetState(st);
        throw nodeErr('ERR_ENCODING_INVALID_ENCODED_DATA', `The encoded data was not valid for encoding ${encName}`, TypeError);
      };
      const emitUnit = (unit) => {
        if (!bomSeen) {
          bomSeen = true;
          if (!ignoreBOM && unit === 0xFEFF) return;
        }
        out += String.fromCharCode(unit);
      };
      for (let i = 0; i < bytes.length; i++) {
        const b = bytes[i];
        if (leadByte === -1) {
          leadByte = b;
          continue;
        }
        const unit = isBE ? ((leadByte << 8) | b) : (leadByte | (b << 8));
        leadByte = -1;
        if (leadSurr !== -1) {
          const lead = leadSurr;
          leadSurr = -1;
          if (unit >= 0xDC00 && unit <= 0xDFFF) {
            bomSeen = true;
            out += String.fromCharCode(lead, unit);
            continue;
          }
          if (fatal) fail();
          emitUnit(0xFFFD);
        }
        if (unit >= 0xD800 && unit <= 0xDBFF) {
          leadSurr = unit;
        } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
          if (fatal) fail();
          emitUnit(0xFFFD);
        } else {
          emitUnit(unit);
        }
      }
      if (!stream) {
        const pending = leadByte !== -1 || leadSurr !== -1;
        tdResetState(st);
        if (pending) {
          if (fatal) fail();
          out += '\uFFFD';
        }
      } else {
        st.u16LeadByte = leadByte;
        st.u16LeadSurr = leadSurr;
        st.bomSeen = bomSeen;
      }
      if (out.length > 0) {
        if (!globalThis.__home_utf16_strings) globalThis.__home_utf16_strings = new Set();
        if (globalThis.__home_utf16_strings.size >= 64) globalThis.__home_utf16_strings.clear();
        globalThis.__home_utf16_strings.add(out);
      }
      return out;
    };
    class TextDecoder extends OrigTextDecoder {
      constructor(label = 'utf-8', options) {
        if (options !== undefined && options !== null && typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const rawLabel = label === undefined ? 'utf-8' : String(label);
        if (NON_WHATWG_WS_OR_NUL_RE.test(rawLabel)) {
          throw nodeErr('ERR_ENCODING_NOT_SUPPORTED', `The "${rawLabel}" encoding is not supported`, RangeError);
        }
        const trimmedLabel = rawLabel.replace(/^[\t\n\f\r ]+|[\t\n\f\r ]+$/g, '');
        const canonicalUtf = UTF_ENCODING_MAP[trimmedLabel.toLowerCase()] || null;
        const superLabel = canonicalUtf || trimmedLabel;
        try {
          super(superLabel, options === null ? undefined : options);
        } catch (err) {
          if (err && typeof err === 'object' && !err.code) err.code = 'ERR_ENCODING_NOT_SUPPORTED';
          throw err;
        }
        const st = {
          utfEnc: canonicalUtf,
          fatal: Boolean(options && options.fatal),
          ignoreBOM: Boolean(options && options.ignoreBOM),
          u8Cp: 0,
          u8Seen: 0,
          u8Needed: 0,
          u8Lower: 0x80,
          u8Upper: 0xBF,
          u16LeadByte: -1,
          u16LeadSurr: -1,
          bomSeen: false,
        };
        tdState.set(this, st);
      }
      decode(input, options) {
        if (input !== undefined) {
          const isValidBuf = ArrayBuffer.isView(input)
            || input instanceof ArrayBuffer
            || (typeof SharedArrayBuffer === 'function' && input instanceof SharedArrayBuffer);
          if (!isValidBuf) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "input" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
          }
        }
        if (options !== undefined && options !== null && typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const st = tdState.get(this);
        const utfEnc = st ? st.utfEnc : null;
        if (utfEnc) {
          const stream = Boolean(options && options.stream);
          let bytes;
          if (input === undefined) {
            bytes = new Uint8Array(0);
          } else if (ArrayBuffer.isView(input)) {
            bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
          } else {
            bytes = new Uint8Array(input);
          }
          if (utfEnc === 'utf-8') return tdDecodeUtf8(st, bytes, stream);
          return tdDecodeUtf16(st, bytes, stream, utfEnc === 'utf-16be');
        }
        try {
          return super.decode(input, options === null ? undefined : options);
        } catch (err) {
          if (err && typeof err === 'object' && !err.code) err.code = 'ERR_ENCODING_INVALID_ENCODED_DATA';
          throw err;
        }
      }
    }
    globalThis.TextDecoder = TextDecoder;
    if (builtins.util) builtins.util.TextDecoder = TextDecoder;
    if (builtins['node:util']) builtins['node:util'].TextDecoder = TextDecoder;
  }


    return globalThis.TextDecoder;
  };

  out.initSyncChildProcessCompat = function initSyncChildProcessCompat() {
  // Full Node.js compatibility wrapper for child_process.{spawnSync, execFileSync, execSync} in test_mode:
  // PATH resolution, URL cwd, all Buffer encodings, shell option, array/stream/ignore stdio, maxBuffer clamping,
  // and stripping of auxiliary Node options before calling Home's bounded native tool_exec.js backend.
  if (builtins.child_process && typeof builtins.child_process.spawnSync === 'function') {
    const cpMod = builtins.child_process;
    const origSpawnSync = cpMod.spawnSync.bind(cpMod);
    const origExecFileSync = typeof cpMod.execFileSync === 'function' ? cpMod.execFileSync.bind(cpMod) : null;
    const origExecSync = typeof cpMod.execSync === 'function' ? cpMod.execSync.bind(cpMod) : null;

    const resolveCommandOnPath = (cmd, envObj, cwdStr) => {
      if (typeof cmd !== 'string' || cmd.length === 0) return cmd;
      if (cmd.startsWith('/')) return cmd;
      const fsMod = builtins.fs;
      const pathMod = builtins.path;
      if (!fsMod || !pathMod) return cmd;
      if (cmd.includes('/')) {
        const base = cwdStr || (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
        const resolved = pathMod.resolve(base, cmd);
        return resolved;
      }
      const pathEnv = (envObj && (envObj.PATH || envObj.Path)) || (globalThis.process && globalThis.process.env && globalThis.process.env.PATH) || '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin';
      const dirs = String(pathEnv).split(':');
      for (let i = 0; i < dirs.length; i++) {
        const dir = dirs[i];
        if (!dir) continue;
        const full = pathMod.join(dir, cmd);
        try {
          const st = fsMod.statSync(full);
          if (st && typeof st.isFile === 'function' && st.isFile() && ((st.mode & 0o111) !== 0 || st.mode === 0)) {
            return full;
          }
        } catch {}
      }
      return cmd;
    };

    const normalizeSyncOptions = (command, args, opts) => {
      const o = opts && typeof opts === 'object' ? Object.assign({}, opts) : {};
      let cwdStr;
      if (o.cwd !== undefined && o.cwd !== null) {
        if (typeof o.cwd === 'object' && o.cwd instanceof URL && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          cwdStr = builtins.url.fileURLToPath(o.cwd);
        } else if (typeof o.cwd === 'string') {
          cwdStr = o.cwd;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.cwd" property must be of type string or an instance of URL.', TypeError);
        }
      }
      const origEnc = o.encoding;
      let targetEnc = null;
      if (origEnc !== undefined && origEnc !== null && origEnc !== 'buffer') {
        if (typeof origEnc !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.encoding" property must be of type string.', TypeError);
        }
        const lower = origEnc.toLowerCase();
        if (lower !== 'utf8' && lower !== 'utf-8') {
          if (!Buffer.isEncoding(origEnc)) {
            throw nodeErr('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${origEnc}`, TypeError);
          }
          targetEnc = origEnc;
        }
      }
      let effCmd = command;
      let effArgs = Array.isArray(args) ? args.map((a) => String(a)) : [];
      if (o.shell) {
        const shellPath = typeof o.shell === 'string' ? resolveCommandOnPath(o.shell, o.env, cwdStr) : '/bin/sh';
        const cmdLine = effArgs.length > 0 ? `${effCmd} ${effArgs.join(' ')}` : String(effCmd);
        effCmd = shellPath;
        effArgs = ['-c', cmdLine];
      } else if (typeof effCmd === 'string' && !effCmd.startsWith('/')) {
        const resolved = resolveCommandOnPath(effCmd, o.env, cwdStr);
        if (resolved.startsWith('/')) effCmd = resolved;
      }
      let stdoutTarget = null;
      let stderrTarget = null;
      let ignoreStdout = false;
      let ignoreStderr = false;
      let callStdio = o.stdio;
      if (callStdio === 'ignore') {
        ignoreStdout = true;
        ignoreStderr = true;
        callStdio = 'pipe';
      } else if (callStdio === 'inherit') {
        stdoutTarget = globalThis.process && globalThis.process.stdout ? globalThis.process.stdout : null;
        stderrTarget = globalThis.process && globalThis.process.stderr ? globalThis.process.stderr : null;
        callStdio = 'pipe';
      } else if (Array.isArray(callStdio)) {
        if (callStdio[1] === 'ignore') ignoreStdout = true;
        else if (callStdio[1] === 'inherit') stdoutTarget = globalThis.process && globalThis.process.stdout ? globalThis.process.stdout : null;
        else if (callStdio[1] && typeof callStdio[1] === 'object' && typeof callStdio[1].write === 'function') stdoutTarget = callStdio[1];
        if (callStdio[2] === 'ignore') ignoreStderr = true;
        else if (callStdio[2] === 'inherit') stderrTarget = globalThis.process && globalThis.process.stderr ? globalThis.process.stderr : null;
        else if (callStdio[2] && typeof callStdio[2] === 'object' && typeof callStdio[2].write === 'function') stderrTarget = callStdio[2];
        callStdio = 'pipe';
      }
      const safeOpts = {};
      if (callStdio !== undefined) safeOpts.stdio = callStdio;
      if (cwdStr !== undefined) safeOpts.cwd = cwdStr;
      if (o.env !== undefined) safeOpts.env = o.env;
      if (o.input !== undefined && o.input !== null) {
        if (typeof o.input === 'string') {
          safeOpts.input = o.input;
        } else if (ArrayBuffer.isView(o.input)) {
          safeOpts.input = new Uint8Array(o.input.buffer, o.input.byteOffset, o.input.byteLength);
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.input" property must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
      }
      if (o.windowsHide !== undefined && o.windowsHide !== null) {
        if (typeof o.windowsHide !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.windowsHide" property must be of type boolean.', TypeError);
        }
        safeOpts.windowsHide = o.windowsHide;
      }
      for (const bk of ['detached', 'windowsVerbatimArguments']) {
        if (o[bk] !== undefined && o[bk] !== null && typeof o[bk] !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${bk}" property must be of type boolean.`, TypeError);
        }
      }
      for (const ik of ['uid', 'gid']) {
        if (o[ik] !== undefined && o[ik] !== null) {
          const v = o[ik];
          if (typeof v !== 'number' || !Number.isInteger(v) || v < -2147483648 || v > 4294967295) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${ik}" property must be a 32-bit integer.`, TypeError);
          }
        }
      }
      if (o.shell !== undefined && o.shell !== null && typeof o.shell !== 'boolean' && typeof o.shell !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.shell" property must be of type boolean or string.', TypeError);
      }
      if (o.argv0 !== undefined && o.argv0 !== null) {
        if (typeof o.argv0 !== 'string') {
          const recvStr = Array.isArray(o.argv0)
            ? ' Received an instance of Array'
            : (typeof o.argv0 === 'object' ? ` Received an instance of ${(o.argv0.constructor && o.argv0.constructor.name) || 'Object'}` : ` Received type ${typeof o.argv0} (${String(o.argv0)})`);
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.argv0" property must be of type string.${recvStr}`, TypeError);
        }
        safeOpts.env = Object.assign({}, safeOpts.env || (globalThis.process ? globalThis.process.env : {}), { HOME_ARGV0: o.argv0 });
      }
      if (o.timeout !== undefined && o.timeout !== null) {
        const t = o.timeout;
        if (typeof t !== 'number' || !Number.isInteger(t) || t < 0 || t > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${t}`, RangeError);
        }
        safeOpts.timeout = t;
      }
      if (o.killSignal !== undefined && o.killSignal !== null) {
        const ks = o.killSignal;
        const sigTable = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {
          SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGBUS: 7,
          SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12, SIGPIPE: 13, SIGALRM: 14,
          SIGTERM: 15, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19, SIGTSTP: 20, SIGTTIN: 21, SIGTTOU: 22,
          SIGURG: 23, SIGXCPU: 24, SIGXFSZ: 25, SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 29,
          SIGPWR: 30, SIGSYS: 31,
        };
        if (typeof ks === 'string') {
          const up = ks.toUpperCase();
          if (!Object.prototype.hasOwnProperty.call(sigTable, up)) {
            throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`, TypeError);
          }
          safeOpts.killSignal = up;
        } else if (typeof ks === 'number') {
          let found = false;
          if (Number.isInteger(ks) && ks > 0) {
            for (const k of Object.keys(sigTable)) {
              if (sigTable[k] === ks) { found = true; break; }
            }
          }
          if (!found) throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`, TypeError);
          safeOpts.killSignal = ks;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.killSignal" property must be of type string or number.', TypeError);
        }
      } else if (safeOpts.timeout !== undefined && safeOpts.timeout > 0) {
        safeOpts.killSignal = 'SIGTERM';
      }
      if (o.maxBuffer !== undefined && o.maxBuffer !== null) {
        if (typeof o.maxBuffer !== 'number' || Number.isNaN(o.maxBuffer) || o.maxBuffer < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.maxBuffer" is out of range.', RangeError);
        }
        safeOpts.maxBuffer = Math.min(32 * 1024 * 1024, Number.isFinite(o.maxBuffer) ? Math.trunc(o.maxBuffer) : 32 * 1024 * 1024);
      }
      safeOpts.encoding = targetEnc ? 'buffer' : (origEnc !== undefined ? origEnc : undefined);
      return { effCmd, effArgs, safeOpts, targetEnc, stdoutTarget, stderrTarget, ignoreStdout, ignoreStderr, origEnc };
    };

    const decodeSyncBuf = (val, targetEnc) => {
      if (val === null || val === undefined || !targetEnc) return val;
      return Buffer.isBuffer(val) ? val.toString(targetEnc) : Buffer.from(val).toString(targetEnc);
    };

    const checkSyncNullBytes = (cmd, args, opts) => {
      const checkStr = (v, name) => {
        if (typeof v === 'string' && v.includes('\0')) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument '${name}' must be a string without null bytes.`, TypeError);
        }
      };
      checkStr(cmd, 'file');
      if (Array.isArray(args)) {
        for (let i = 0; i < args.length; i++) checkStr(String(args[i]), `args[${i}]`);
      }
      if (opts && typeof opts === 'object') {
        if (typeof opts.cwd === 'string') checkStr(opts.cwd, 'options.cwd');
        else if (opts.cwd && typeof opts.cwd === 'object' && opts.cwd.href && /%00|\0/.test(opts.cwd.href)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', "The argument 'options.cwd' must be a string without null bytes.", TypeError);
        }
        if (typeof opts.shell === 'string') checkStr(opts.shell, 'options.shell');
        if (typeof opts.argv0 === 'string') checkStr(opts.argv0, 'options.argv0');
        if (opts.env && typeof opts.env === 'object') {
          for (const k of Object.keys(opts.env)) {
            checkStr(k, 'options.env');
            if (opts.env[k] !== undefined) checkStr(String(opts.env[k]), 'options.env');
          }
        }
      }
    };

    cpMod.spawnSync = function spawnSync(command, args, options) {
      let effArgs = args;
      let effOpts = options;
      if (effArgs !== undefined && effArgs !== null && !Array.isArray(effArgs) && typeof effArgs === 'object') {
        effOpts = effArgs;
        effArgs = undefined;
      }
      checkSyncNullBytes(command, effArgs, effOpts);
      if (typeof command === 'string' && command.length > 0 && effOpts && typeof effOpts === 'object') {
        const isExecStdin = command === globalThis.process.execPath && (!effArgs || effArgs.length === 0) && typeof effOpts.input === 'string';
        const prep = normalizeSyncOptions(command, isExecStdin ? ['-e', effOpts.input] : effArgs, effOpts);
        if (typeof prep.effCmd === 'string' && !prep.effCmd.startsWith('/')) {
          const enoent = new Error(`spawnSync ${command} ENOENT`);
          enoent.errno = -2;
          enoent.code = 'ENOENT';
          enoent.syscall = `spawnSync ${command}`;
          enoent.path = command;
          enoent.spawnargs = prep.effArgs;
          return { pid: 0, output: [null, null, null], stdout: null, stderr: null, status: null, signal: null, error: enoent };
        }
        if (Array.isArray(effOpts.stdio)) {
          const fsMod = builtins.fs;
          if (fsMod && typeof fsMod.fstatSync === 'function') {
            for (let si = 0; si < effOpts.stdio.length; si++) {
              const sv = effOpts.stdio[si];
              if (typeof sv === 'number' && sv > 2) {
                try {
                  fsMod.fstatSync(sv);
                } catch (fdErr) {
                  if (fdErr && fdErr.code === 'EBADF') {
                    const ebadf = new Error(`spawnSync ${command} EBADF`);
                    ebadf.errno = -9;
                    ebadf.code = 'EBADF';
                    ebadf.syscall = `spawnSync ${command}`;
                    ebadf.path = command;
                    ebadf.spawnargs = prep.effArgs;
                    return { pid: 0, output: null, stdout: null, stderr: null, status: null, signal: null, error: ebadf };
                  }
                }
              }
            }
          }
        }
        const res = origSpawnSync(prep.effCmd, prep.effArgs, prep.safeOpts);
        if (res && typeof res === 'object') {
          if (res.error && res.error.code === 'ETIMEDOUT' && res.signal === null && typeof res.status === 'number' && res.status >= 129 && res.status <= 192) {
            const sigNum = res.status - 128;
            const sigTable = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {};
            let sigName = null;
            for (const k of Object.keys(sigTable)) {
              if (sigTable[k] === sigNum) { sigName = k; break; }
            }
            res.signal = sigName || (typeof prep.safeOpts.killSignal === 'string' ? prep.safeOpts.killSignal : 'SIGTERM');
            res.status = null;
          }
          if (prep.stdoutTarget && res.stdout && res.stdout.length > 0) {
            if (typeof prep.stdoutTarget.fd === 'number' && builtins.fs && typeof builtins.fs.writeSync === 'function') {
              builtins.fs.writeSync(prep.stdoutTarget.fd, res.stdout);
            } else {
              prep.stdoutTarget.write(res.stdout);
            }
            res.stdout = null;
          } else if (prep.ignoreStdout) {
            res.stdout = null;
          } else if (prep.targetEnc) {
            res.stdout = decodeSyncBuf(res.stdout, prep.targetEnc);
          }
          if (prep.stderrTarget && res.stderr && res.stderr.length > 0) {
            if (typeof prep.stderrTarget.fd === 'number' && builtins.fs && typeof builtins.fs.writeSync === 'function') {
              builtins.fs.writeSync(prep.stderrTarget.fd, res.stderr);
            } else {
              prep.stderrTarget.write(res.stderr);
            }
            res.stderr = null;
          } else if (prep.ignoreStderr) {
            res.stderr = null;
          } else if (prep.targetEnc) {
            res.stderr = decodeSyncBuf(res.stderr, prep.targetEnc);
          }
          res.output = [null, res.stdout, res.stderr];
        }
        return res;
      }
      const coercedArgs = Array.isArray(effArgs) ? effArgs.map((a) => String(a)) : [];
      if (typeof command === 'string' && command.length > 0 && !command.startsWith('/')) {
        const resolved = resolveCommandOnPath(command, undefined, undefined);
        if (resolved.startsWith('/')) return origSpawnSync(resolved, coercedArgs, {});
        const enoent = new Error(`spawnSync ${command} ENOENT`);
        enoent.errno = -2;
        enoent.code = 'ENOENT';
        enoent.syscall = `spawnSync ${command}`;
        enoent.path = command;
        enoent.spawnargs = coercedArgs;
        return { pid: 0, output: [null, null, null], stdout: null, stderr: null, status: null, signal: null, error: enoent };
      }
      if (typeof command === 'string') {
        return origSpawnSync(command, coercedArgs, effOpts || {});
      }
      return origSpawnSync.apply(cpMod, arguments);
    };

    if (origExecFileSync) {
      cpMod.execFileSync = function execFileSync(command, args, options) {
        let effArgs = args;
        let effOpts = options;
        if (effArgs !== undefined && effArgs !== null && !Array.isArray(effArgs) && typeof effArgs === 'object') {
          effOpts = effArgs;
          effArgs = undefined;
        }
        checkSyncNullBytes(command, effArgs, effOpts);
        if (typeof command === 'string' && command.length > 0) {
          const prep = normalizeSyncOptions(command, effArgs, effOpts || {});
          if (typeof prep.effCmd === 'string' && !prep.effCmd.startsWith('/')) {
            const missingCmd = prep.effCmd || command;
            const enoent = new Error(`spawnSync ${missingCmd} ENOENT`);
            enoent.errno = -2;
            enoent.code = 'ENOENT';
            enoent.syscall = `spawnSync ${missingCmd}`;
            enoent.path = missingCmd;
            enoent.spawnargs = prep.effArgs;
            throw enoent;
          }
          const out = origExecFileSync(prep.effCmd, prep.effArgs, prep.safeOpts);
          if (prep.ignoreStdout) return null;
          return prep.targetEnc ? decodeSyncBuf(out, prep.targetEnc) : out;
        }
        return origExecFileSync.apply(cpMod, arguments);
      };
    }

    if (origExecSync) {
      cpMod.execSync = function execSync(command, options) {
        checkSyncNullBytes(command, [], options);
        if (typeof command === 'string' && options && typeof options === 'object') {
          const shellBin = typeof options.shell === 'string'
            ? resolveCommandOnPath(options.shell, options.env, typeof options.cwd === 'string' ? options.cwd : undefined)
            : '/bin/sh';
          if (typeof shellBin === 'string' && !shellBin.startsWith('/')) {
            const missingShell = typeof options.shell === 'string' ? options.shell : shellBin;
            const enoent = new Error(`spawnSync ${missingShell} ENOENT`);
            enoent.errno = -2;
            enoent.code = 'ENOENT';
            enoent.syscall = `spawnSync ${missingShell}`;
            enoent.path = missingShell;
            enoent.spawnargs = [missingShell, '-c', command];
            throw enoent;
          }
          const noShellOpts = Object.assign({}, options);
          delete noShellOpts.shell;
          const prep = normalizeSyncOptions(shellBin, ['-c', command], noShellOpts);
          const callOpts = Object.assign({}, prep.safeOpts, { shell: shellBin });
          const out = origExecSync(command, callOpts);
          if (prep.ignoreStdout) return null;
          return prep.targetEnc ? decodeSyncBuf(out, prep.targetEnc) : out;
        }
        return origExecSync.apply(cpMod, arguments);
      };
    }
  }


  };

  out.initPathWin32 = function initPathWin32(helpers) {
    const { normalizeString, validatePathString, formatPathObj, isPosixSep, isWinSep, isWinDeviceRoot, compilePathGlobRegex, matchesGlobImpl } = helpers;
    // Spec-exact Win32 path implementation
    const win32Impl = {
      sep: '\\',
      delimiter: ';',
      resolve(...args) {
        let resolvedDevice = '';
        let resolvedTail = '';
        let resolvedAbsolute = false;
        for (let i = args.length - 1; i >= -1; i--) {
          let p;
          if (i >= 0) {
            p = args[i];
            validatePathString(p, `paths[${i}]`);
            if (p.length === 0) continue;
          } else if (resolvedDevice.length === 0) {
            p = globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/';
          } else {
            const envKey = `=${resolvedDevice}`;
            p = (globalThis.process && globalThis.process.env && globalThis.process.env[envKey]) ||
                (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '/');
            if (p === undefined || (p.slice(0, 2).toLowerCase() !== resolvedDevice.toLowerCase() && p.charCodeAt(2) === 92)) {
              p = `${resolvedDevice}\\`;
            }
          }
          const len = p.length;
          let rootEnd = 0;
          let device = '';
          let isAbsolute = false;
          const code = p.charCodeAt(0);
          if (len === 1) {
            if (isWinSep(code)) { rootEnd = 1; isAbsolute = true; }
          } else if (isWinSep(code)) {
            isAbsolute = true;
            if (isWinSep(p.charCodeAt(1))) {
              let j = 2;
              let last = j;
              while (j < len && !isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                const firstPart = p.slice(last, j);
                last = j;
                while (j < len && isWinSep(p.charCodeAt(j))) j++;
                if (j < len && j !== last) {
                  last = j;
                  while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                  if (j === len || j !== last) {
                    device = `\\\\${firstPart}\\${p.slice(last, j)}`;
                    rootEnd = j;
                  }
                }
              }
            } else {
              rootEnd = 1;
            }
          } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
            device = p.slice(0, 2);
            rootEnd = 2;
            if (len > 2 && isWinSep(p.charCodeAt(2))) {
              isAbsolute = true;
              rootEnd = 3;
            }
          }
          if (device.length > 0) {
            if (resolvedDevice.length > 0) {
              if (device.toLowerCase() !== resolvedDevice.toLowerCase()) continue;
            } else {
              resolvedDevice = device;
            }
          }
          if (resolvedAbsolute) {
            if (resolvedDevice.length > 0) break;
          } else {
            resolvedTail = `${p.slice(rootEnd)}\\${resolvedTail}`;
            resolvedAbsolute = isAbsolute;
            if (isAbsolute && resolvedDevice.length > 0) break;
          }
        }
        resolvedTail = normalizeString(resolvedTail, !resolvedAbsolute, '\\', isWinSep);
        return resolvedAbsolute ? `${resolvedDevice}\\${resolvedTail}` : `${resolvedDevice}${resolvedTail}` || '.';
      },
      normalize(p) {
        validatePathString(p, 'path');
        const len = p.length;
        if (len === 0) return '.';
        let rootEnd = 0;
        let device;
        let isAbsolute = false;
        const code = p.charCodeAt(0);
        if (len === 1) return isPosixSep(code) ? '\\' : p;
        if (isWinSep(code)) {
          isAbsolute = true;
          if (isWinSep(p.charCodeAt(1))) {
            let j = 2;
            let last = j;
            while (j < len && !isWinSep(p.charCodeAt(j))) j++;
            if (j < len && j !== last) {
              const firstPart = p.slice(last, j);
              last = j;
              while (j < len && isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                last = j;
                while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                if (j === len) return `\\\\${firstPart}\\${p.slice(last)}\\`;
                if (j !== last) {
                  device = `\\\\${firstPart}\\${p.slice(last, j)}`;
                  rootEnd = j;
                }
              }
            }
          } else {
            rootEnd = 1;
          }
        } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
          device = p.slice(0, 2);
          rootEnd = 2;
          if (len > 2 && isWinSep(p.charCodeAt(2))) {
            isAbsolute = true;
            rootEnd = 3;
          }
        }
        let tail = rootEnd < len ? normalizeString(p.slice(rootEnd), !isAbsolute, '\\', isWinSep) : '';
        if (tail.length === 0 && !isAbsolute) tail = '.';
        if (tail.length > 0 && isWinSep(p.charCodeAt(len - 1))) tail += '\\';
        if (device === undefined) return isAbsolute ? `\\${tail}` : tail;
        return isAbsolute ? `${device}\\${tail}` : `${device}${tail}`;
      },
      isAbsolute(p) {
        validatePathString(p, 'path');
        const len = p.length;
        if (len === 0) return false;
        const code = p.charCodeAt(0);
        return isWinSep(code) || (len > 2 && isWinDeviceRoot(code) && p.charCodeAt(1) === 58 && isWinSep(p.charCodeAt(2)));
      },
      join(...args) {
        if (args.length === 0) return '.';
        const parts = [];
        for (let i = 0; i < args.length; ++i) {
          const arg = args[i];
          validatePathString(arg, 'path');
          if (arg.length > 0) parts.push(arg);
        }
        if (parts.length === 0) return '.';
        const firstPart = parts[0];
        let joined = parts.length === 1 ? firstPart : parts.join('\\');
        let needsReplace = true;
        let slashCount = 0;
        if (isWinSep(firstPart.charCodeAt(0))) {
          ++slashCount;
          const firstLen = firstPart.length;
          if (firstLen > 1 && isWinSep(firstPart.charCodeAt(1))) {
            ++slashCount;
            if (firstLen > 2) {
              if (isWinSep(firstPart.charCodeAt(2))) ++slashCount;
              else needsReplace = false;
            }
          }
        }
        if (needsReplace) {
          while (slashCount < joined.length && isWinSep(joined.charCodeAt(slashCount))) slashCount++;
          if (slashCount >= 2) joined = `\\${joined.slice(slashCount)}`;
        }
        return win32Impl.normalize(joined);
      },
      relative(from, to) {
        validatePathString(from, 'from');
        validatePathString(to, 'to');
        if (from === to) return '';
        const fromOrig = win32Impl.resolve(from);
        const toOrig = win32Impl.resolve(to);
        if (fromOrig === toOrig) return '';
        from = fromOrig.toLowerCase();
        to = toOrig.toLowerCase();
        if (from === to) return '';
        let fromStart = 0;
        while (fromStart < from.length && from.charCodeAt(fromStart) === 92) fromStart++;
        let fromEnd = from.length;
        while (fromEnd - 1 > fromStart && from.charCodeAt(fromEnd - 1) === 92) fromEnd--;
        const fromLen = fromEnd - fromStart;
        let toStart = 0;
        while (toStart < to.length && to.charCodeAt(toStart) === 92) toStart++;
        let toEnd = to.length;
        while (toEnd - 1 > toStart && to.charCodeAt(toEnd - 1) === 92) toEnd--;
        const toLen = toEnd - toStart;
        const length = fromLen < toLen ? fromLen : toLen;
        let lastCommonSep = -1;
        let i = 0;
        for (; i < length; i++) {
          const fromCode = from.charCodeAt(fromStart + i);
          if (fromCode !== to.charCodeAt(toStart + i)) break;
          else if (fromCode === 92) lastCommonSep = i;
        }
        if (i !== length) {
          if (lastCommonSep === -1) return toOrig;
        } else {
          if (toLen > length) {
            if (to.charCodeAt(toStart + i) === 92) return toOrig.slice(toStart + i + 1);
            if (i === 2) return toOrig.slice(toStart + i);
          }
          if (fromLen > length) {
            if (from.charCodeAt(fromStart + i) === 92) lastCommonSep = i;
            else if (i === 2) lastCommonSep = 3;
          }
          if (lastCommonSep === -1) lastCommonSep = 0;
        }
        let out = '';
        for (i = fromStart + lastCommonSep + 1; i <= fromEnd; ++i) {
          if (i === fromEnd || from.charCodeAt(i) === 92) {
            out += out.length === 0 ? '..' : '\\..';
          }
        }
        toStart += lastCommonSep;
        if (out.length > 0) return `${out}${toOrig.slice(toStart, toEnd)}`;
        if (toOrig.charCodeAt(toStart) === 92) ++toStart;
        return toOrig.slice(toStart, toEnd);
      },
      toNamespacedPath(p) {
        if (typeof p !== 'string' || p.length === 0) return p;
        const resolvedPath = win32Impl.resolve(p);
        if (resolvedPath.length <= 2) return p;
        if (resolvedPath.charCodeAt(0) === 92) {
          if (resolvedPath.charCodeAt(1) === 92) {
            const code = resolvedPath.charCodeAt(2);
            if (code !== 63 && code !== 46) return `\\\\?\\UNC\\${resolvedPath.slice(2)}`;
          }
        } else if (isWinDeviceRoot(resolvedPath.charCodeAt(0)) && resolvedPath.charCodeAt(1) === 58 && resolvedPath.charCodeAt(2) === 92) {
          return `\\\\?\\${resolvedPath}`;
        }
        return resolvedPath;
      },
      dirname(p) {
        validatePathString(p, 'path');
        const len = p.length;
        if (len === 0) return '.';
        let rootEnd = -1;
        let offset = 0;
        const code = p.charCodeAt(0);
        if (len === 1) return isWinSep(code) ? p : '.';
        if (isWinSep(code)) {
          rootEnd = offset = 1;
          if (isWinSep(p.charCodeAt(1))) {
            let j = 2;
            let last = j;
            while (j < len && !isWinSep(p.charCodeAt(j))) j++;
            if (j < len && j !== last) {
              last = j;
              while (j < len && isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                last = j;
                while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                if (j === len) return p;
                if (j !== last) rootEnd = offset = j + 1;
              }
            }
          }
        } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
          rootEnd = len > 2 && isWinSep(p.charCodeAt(2)) ? 3 : 2;
          offset = rootEnd;
        }
        let end = -1;
        let matchedSlash = true;
        for (let i = len - 1; i >= offset; --i) {
          if (isWinSep(p.charCodeAt(i))) {
            if (!matchedSlash) { end = i; break; }
          } else {
            matchedSlash = false;
          }
        }
        if (end === -1) {
          if (rootEnd === -1) return '.';
          end = rootEnd;
        }
        return p.slice(0, end);
      },
      basename(p, suffix) {
        if (suffix !== undefined) validatePathString(suffix, 'suffix');
        validatePathString(p, 'path');
        let start = 0;
        let end = -1;
        let matchedSlash = true;
        if (p.length >= 2 && isWinDeviceRoot(p.charCodeAt(0)) && p.charCodeAt(1) === 58) start = 2;
        if (suffix !== undefined && suffix.length > 0 && suffix.length <= p.length) {
          if (suffix === p) return '';
          let extIdx = suffix.length - 1;
          let firstNonSlashEnd = -1;
          for (let i = p.length - 1; i >= start; --i) {
            const code = p.charCodeAt(i);
            if (isWinSep(code)) {
              if (!matchedSlash) { start = i + 1; break; }
            } else {
              if (firstNonSlashEnd === -1) { matchedSlash = false; firstNonSlashEnd = i + 1; }
              if (extIdx >= 0) {
                if (code === suffix.charCodeAt(extIdx)) {
                  if (--extIdx === -1) end = i;
                } else {
                  extIdx = -1;
                  end = firstNonSlashEnd;
                }
              }
            }
          }
          if (start === end) end = firstNonSlashEnd;
          else if (end === -1) end = p.length;
          return p.slice(start, end);
        }
        for (let i = p.length - 1; i >= start; --i) {
          if (isWinSep(p.charCodeAt(i))) {
            if (!matchedSlash) { start = i + 1; break; }
          } else if (end === -1) {
            matchedSlash = false;
            end = i + 1;
          }
        }
        if (end === -1) return '';
        return p.slice(start, end);
      },
      extname(p) {
        validatePathString(p, 'path');
        let start = 0;
        let startDot = -1;
        let startPart = 0;
        let end = -1;
        let matchedSlash = true;
        let preDotState = 0;
        if (p.length >= 2 && p.charCodeAt(1) === 58 && isWinDeviceRoot(p.charCodeAt(0))) start = startPart = 2;
        for (let i = p.length - 1; i >= start; --i) {
          const code = p.charCodeAt(i);
          if (isWinSep(code)) {
            if (!matchedSlash) { startPart = i + 1; break; }
            continue;
          }
          if (end === -1) { matchedSlash = false; end = i + 1; }
          if (code === 46) {
            if (startDot === -1) startDot = i;
            else if (preDotState !== 1) preDotState = 1;
          } else if (startDot !== -1) {
            preDotState = -1;
          }
        }
        if (startDot === -1 || end === -1 || preDotState === 0 || (preDotState === 1 && startDot === end - 1 && startDot === startPart + 1)) {
          return '';
        }
        return p.slice(startDot, end);
      },
      format(pathObject) { return formatPathObj('\\', pathObject); },
      parse(p) {
        validatePathString(p, 'path');
        const ret = { root: '', dir: '', base: '', ext: '', name: '' };
        if (p.length === 0) return ret;
        const len = p.length;
        let rootEnd = 0;
        let code = p.charCodeAt(0);
        if (len === 1) {
          if (isWinSep(code)) { ret.root = ret.dir = p; return ret; }
          ret.base = ret.name = p;
          return ret;
        }
        if (isWinSep(code)) {
          rootEnd = 1;
          if (isWinSep(p.charCodeAt(1))) {
            let j = 2;
            let last = j;
            while (j < len && !isWinSep(p.charCodeAt(j))) j++;
            if (j < len && j !== last) {
              last = j;
              while (j < len && isWinSep(p.charCodeAt(j))) j++;
              if (j < len && j !== last) {
                last = j;
                while (j < len && !isWinSep(p.charCodeAt(j))) j++;
                if (j === len) rootEnd = j;
                else if (j !== last) rootEnd = j + 1;
              }
            }
          }
        } else if (isWinDeviceRoot(code) && p.charCodeAt(1) === 58) {
          if (len <= 2) { ret.root = ret.dir = p; return ret; }
          rootEnd = 2;
          if (isWinSep(p.charCodeAt(2))) {
            if (len === 3) { ret.root = ret.dir = p; return ret; }
            rootEnd = 3;
          }
        }
        if (rootEnd > 0) ret.root = p.slice(0, rootEnd);
        let startDot = -1;
        let startPart = rootEnd;
        let end = -1;
        let matchedSlash = true;
        let i = p.length - 1;
        let preDotState = 0;
        for (; i >= rootEnd; --i) {
          code = p.charCodeAt(i);
          if (isWinSep(code)) {
            if (!matchedSlash) { startPart = i + 1; break; }
            continue;
          }
          if (end === -1) { matchedSlash = false; end = i + 1; }
          if (code === 46) {
            if (startDot === -1) startDot = i;
            else if (preDotState !== 1) preDotState = 1;
          } else if (startDot !== -1) {
            preDotState = -1;
          }
        }
        if (end !== -1) {
          if (startDot === -1 || preDotState === 0 || (preDotState === 1 && startDot === end - 1 && startDot === startPart + 1)) {
            ret.base = ret.name = p.slice(startPart, end);
          } else {
            ret.name = p.slice(startPart, startDot);
            ret.base = p.slice(startPart, end);
            ret.ext = p.slice(startDot, end);
          }
        }
        if (startPart > 0 && startPart !== rootEnd) ret.dir = p.slice(0, startPart - 1);
        else ret.dir = ret.root;
        return ret;
      },
    };
    win32Impl._makeLong = win32Impl.toNamespacedPath;

    // Spec-exact POSIX path implementation

    win32Impl.matchesGlob = function matchesGlob(p, pattern) {
      return matchesGlobImpl(p, pattern, true);
    };
    return win32Impl;
  };

  out.initTextStreams = function initTextStreams() {
    const encodeUtf8Chunk = (str) => {
      const out = [];
      for (let i = 0; i < str.length; i++) {
        let cp = str.charCodeAt(i);
        if (cp >= 0xd800 && cp <= 0xdbff) {
          if (i + 1 < str.length) {
            const lo = str.charCodeAt(i + 1);
            if (lo >= 0xdc00 && lo <= 0xdfff) {
              cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
              i++;
            } else {
              cp = 0xfffd;
            }
          } else {
            cp = 0xfffd;
          }
        } else if (cp >= 0xdc00 && cp <= 0xdfff) {
          cp = 0xfffd;
        }
        if (cp <= 0x7f) out.push(cp);
        else if (cp <= 0x7ff) out.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
        else if (cp <= 0xffff) out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
        else out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
      }
      return new Uint8Array(out);
    };

    class SpecTextEncoderStream {
      constructor() {
        let pendingHigh = null;
        this._ts = new globalThis.TransformStream({
          transform(chunk, controller) {
            try {
              const s = `${chunk}`;
              if (s.length === 0) return;
              let work = s;
              if (pendingHigh !== null) {
                work = pendingHigh + work;
                pendingHigh = null;
              }
              const lastCode = work.charCodeAt(work.length - 1);
              if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
                pendingHigh = work[work.length - 1];
                work = work.slice(0, -1);
              }
              if (work.length > 0) {
                const bytes = encodeUtf8Chunk(work);
                if (bytes.byteLength > 0) controller.enqueue(bytes);
              }
            } catch (e) {
              controller.error(e);
              throw e;
            }
          },
          flush(controller) {
            if (pendingHigh !== null) {
              pendingHigh = null;
              controller.enqueue(new Uint8Array([0xef, 0xbf, 0xbd]));
            }
          },
        });
      }
      get encoding() { return 'utf-8'; }
      get readable() { return this._ts.readable; }
      get writable() { return this._ts.writable; }
    }
    globalThis.TextEncoderStream = SpecTextEncoderStream;
    if (builtins.util) builtins.util.TextEncoderStream = SpecTextEncoderStream;


    class SpecTextDecoderStream {
      constructor(label = 'utf-8', options = {}) {
        const dec = new globalThis.TextDecoder(label, options);
        this._encoding = dec.encoding || String(label || 'utf-8').toLowerCase();
        this._fatal = Boolean(options && options.fatal);
        this._ignoreBOM = Boolean(options && options.ignoreBOM);
        const isUtf8 = this._encoding === 'utf-8' || this._encoding === 'utf8';
        const state = { needed: 0, cp: 0, lower: 0x80, upper: 0xbf, bomSeen: false };
        const fatal = this._fatal;
        const ignoreBOM = this._ignoreBOM;
        this._ts = new globalThis.TransformStream({
          transform(chunk, controller) {
            try {
              const bytes = chunkToBytes(chunk);
              if (bytes.byteLength === 0) return;
              const text = isUtf8
                ? decodeUtf8Stream(bytes, state, false, fatal, ignoreBOM)
                : dec.decode(bytes, { stream: true });
              if (text.length > 0) controller.enqueue(text);
            } catch (e) {
              controller.error(e);
              throw e;
            }
          },
          flush(controller) {
            try {
              const tail = isUtf8
                ? decodeUtf8Stream(new Uint8Array(0), state, true, fatal, ignoreBOM)
                : dec.decode();
              if (tail.length > 0) controller.enqueue(tail);
            } catch (e) {
              controller.error(e);
              throw e;
            }
          },
        });
      }
      get encoding() { return this._encoding; }
      get fatal() { return this._fatal; }
      get ignoreBOM() { return this._ignoreBOM; }
      get readable() { return this._ts.readable; }
      get writable() { return this._ts.writable; }
    }
    globalThis.TextDecoderStream = SpecTextDecoderStream;
    if (builtins.util) builtins.util.TextDecoderStream = SpecTextDecoderStream;

    for (const sname of ['TextEncoderStream', 'TextDecoderStream']) {
      const c = globalThis[sname];
      if (c && c.prototype) {
        try { Object.defineProperty(c.prototype, Symbol.toStringTag, { value: sname, configurable: true, enumerable: false, writable: false }); } catch {}
      }
    }
    return {
      TextEncoderStream: globalThis.TextEncoderStream,
      TextDecoderStream: globalThis.TextDecoderStream,
    };
  };

  out.initAssertExt = function initAssertExt(nativeStrictEqual, nativeNotStrictEqual) {
  // ---- 7. node:assert enhanced AssertionError + partialDeepStrictEqual ----
  if (builtins.assert) {
    const assertMod = builtins.assert;
    class NodeAssertionError extends Error {
      constructor(options) {
        if (options === null || typeof options !== 'object') {
          const recv = options === null ? ' Received null'
            : options === undefined ? ' Received undefined'
            : typeof options === 'string' ? ` Received type string ('${options}')`
            : typeof options === 'symbol' ? ` Received type symbol (${String(options)})`
            : typeof options === 'bigint' ? ` Received type bigint (${options}n)`
            : typeof options === 'function' ? ` Received function ${options.name}`
            : ` Received type ${typeof options} (${String(options)})`;
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${recv}`, TypeError);
        }
        const hasMsg = options.message !== undefined;
        const formatForDiff = (v, indent = '', seen = null) => {
          if (v instanceof Error) {
            const name = v.name || 'Error';
            const header = v.message ? `[${name}: ${v.message}]` : `[${name}]`;
            const hasCause = Object.prototype.hasOwnProperty.call(v, 'cause');
            const ownKeys = Object.keys(v).filter((k) => k !== 'name' && k !== 'message' && k !== 'stack');
            if (!hasCause && ownKeys.length === 0) return header;
            if (!seen) seen = new WeakSet();
            if (seen.has(v)) return '[Circular]';
            seen.add(v);
            const innerIndent = indent + '  ';
            const propLines = [];
            if (hasCause) {
              const causeStr = formatForDiff(v.cause, innerIndent, seen);
              propLines.push(`${innerIndent}[cause]: ${causeStr}`);
            }
            for (let i = 0; i < ownKeys.length; i++) {
              const k = ownKeys[i];
              propLines.push(`${innerIndent}${k}: ${formatForDiff(v[k], innerIndent, seen)}`);
            }
            return `${header} {\n${propLines.join(',\n')}\n${indent}}`;
          }
          if (Array.isArray(v) && v.length <= 120 && Object.keys(v).length === v.length) {
            if (v.length === 0) return '[]';
            if (!seen) seen = new WeakSet();
            if (seen.has(v)) return '[Circular]';
            seen.add(v);
            const innerIndent = indent + '  ';
            const items = [];
            for (let i = 0; i < v.length; i++) {
              items.push(`${innerIndent}${formatForDiff(v[i], innerIndent, seen)}${i < v.length - 1 ? ',' : ''}`);
            }
            return `[\n${items.join('\n')}\n${indent}]`;
          }
          if (typeof v === 'string') {
            const nlParts = v.split('\n');
            if (nlParts.length > 2) {
              const lines = [];
              for (let i = 0; i < nlParts.length - 1; i++) {
                const seg = JSON.stringify(nlParts[i] + '\n').slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
                lines.push((i === 0 ? '' : '  ') + `'${seg}' +`);
              }
              const lastSeg = JSON.stringify(nlParts[nlParts.length - 1]).slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
              lines.push(`  '${lastSeg}'`);
              return lines.join('\n');
            }
          }
          if (typeof globalThis.__home_util_inspect === 'function') {
            try {
              let raw = globalThis.__home_util_inspect(v, { compact: false, depth: 1000, colors: false, sorted: true, customInspect: false });
              if (Object.prototype.toString.call(v) === '[object Arguments]' && raw.startsWith('{')) {
                raw = '[Arguments] ' + raw;
              } else if (v !== null && typeof v === 'object' && !Array.isArray(v) && Object.getOwnPropertySymbols(v).length > 0 && raw.startsWith('{\n') && raw.endsWith('\n}')) {
                const body = raw.slice(2, -2).split('\n');
                if (body.length > 1 && body.every((ln) => ln.startsWith('  ') && !ln.startsWith('   '))) {
                  const sorted = body.map((ln) => ln.endsWith(',') ? ln.slice(0, -1) : ln).sort();
                  raw = `{\n${sorted.map((ln, idx) => idx < sorted.length - 1 ? ln + ',' : ln).join('\n')}\n}`;
                }
              }
              return indent ? raw.replace(/\n/g, '\n' + indent) : raw;
            } catch {}
          }
          try { return String(v); } catch { return '[Object]'; }
        };
        const runLineLcs = (aLines, eLines) => {
          const stripC = (s) => s.endsWith(',') ? s.slice(0, -1) : s;
          const sameLine = (a, b) => a === b || stripC(a) === stripC(b);
          const m = aLines.length, n = eLines.length;
          const dp = Array.from({ length: m + 1 }, () => new Int32Array(n + 1));
          for (let i = m - 1; i >= 0; i--) {
            for (let j = n - 1; j >= 0; j--) {
              dp[i][j] = sameLine(aLines[i], eLines[j]) ? 1 + dp[i + 1][j + 1] : Math.max(dp[i + 1][j], dp[i][j + 1]);
            }
          }
          const snakeLen = (ai, ej) => {
            let k = 0;
            while (ai + k < m && ej + k < n && sameLine(aLines[ai + k], eLines[ej + k])) k++;
            return k;
          };
          const rawOps = [];
          let i = 0, j = 0;
          while (i < m || j < n) {
            if (i < m && j < n && sameLine(aLines[i], eLines[j])) {
              rawOps.push({ t: ' ', l: aLines[i] });
              i++; j++;
            } else if (i < m && (j === n || dp[i + 1][j] > dp[i][j + 1] || (dp[i + 1][j] === dp[i][j + 1] && snakeLen(i + 1, j) >= snakeLen(i, j + 1)))) {
              rawOps.push({ t: '+', l: aLines[i] });
              i++;
            } else {
              rawOps.push({ t: '-', l: eLines[j] });
              j++;
            }
          }
          return rawOps;
        };
        const buildDeepDiff = (act, exp, strictLabel, customHead) => {
          const aLines = formatForDiff(act).split('\n');
          const eLines = formatForDiff(exp).split('\n');
          let out = [];
          let skipped = false;
          if (aLines.length > 1 && eLines.length > 1 && aLines[0] === eLines[0] && aLines.length <= 200 && eLines.length <= 200) {
            const rawOps = runLineLcs(aLines, eLines);
            // Apply Node-style leading context elision when > 7 leading unchanged lines before first diff
            let firstDiff = rawOps.findIndex((o) => o.t !== ' ');
            if (firstDiff > 7) {
              skipped = true;
              for (let k = 0; k < 5; k++) out.push('  ' + rawOps[k].l);
              out.push('...');
              out.push('  ' + rawOps[firstDiff - 1].l);
              for (let k = firstDiff; k < rawOps.length; k++) {
                const op = rawOps[k];
                out.push((op.t === ' ' ? '  ' : op.t + ' ') + op.l);
              }
            } else {
              for (let k = 0; k < rawOps.length; k++) {
                const op = rawOps[k];
                out.push((op.t === ' ' ? '  ' : op.t + ' ') + op.l);
              }
            }
          } else {
            for (let i = 0; i < aLines.length; i++) out.push('+ ' + aLines[i]);
            for (let i = 0; i < eLines.length; i++) out.push('- ' + eLines[i]);
          }
          if (out.length > 50) {
            out.length = 50;
            out.push('...');
            skipped = true;
          }
          const skipHdr = skipped ? '\n... Skipped lines' : '';
          const head = customHead || `Expected values to be ${strictLabel}:`;
          return `${head}\n+ actual - expected${skipHdr}\n\n${out.join('\n')}\n`;
        };
        const safeStr = (v) => {
          if (typeof globalThis.__home_util_inspect === 'function') {
            try { return globalThis.__home_util_inspect(v); } catch {}
          }
          try { return String(v); } catch { return '[Object]'; }
        };
        let msg;
        const allowCustomDiff = (options.operator === 'strictEqual' || options.operator === 'deepStrictEqual' || options.operator === 'deepEqual') &&
          String(options.message).length > 0 && ('actual' in options || 'expected' in options);
        if (hasMsg && !allowCustomDiff) {
          msg = String(options.message);
        } else if (options.operator === 'deepStrictEqual') {
          const customHead = (hasMsg && String(options.message).length > 0) ? String(options.message) : null;
          msg = buildDeepDiff(options.actual, options.expected, 'strictly deep-equal', customHead);
        } else if (options.operator === 'deepEqual') {
          const customHead = (hasMsg && String(options.message).length > 0) ? String(options.message) : null;
          msg = buildDeepDiff(options.actual, options.expected, 'loosely deep-equal', customHead);
        } else if (options.operator === 'notDeepStrictEqual' || options.operator === 'notDeepEqual') {
          const valLines = formatForDiff(options.actual).split('\n');
          if (valLines.length > 46) {
            valLines.length = 46;
            valLines.push('...');
          }
          const lbl = options.operator === 'notDeepStrictEqual' ? 'strictly deep-equal' : 'loosely deep-equal';
          msg = `Expected "actual" not to be ${lbl} to:\n\n${valLines.join('\n')}\n`;
        } else if (options.operator === 'strictEqual') {
          const customHead = (hasMsg && String(options.message).length > 0) ? String(options.message) : null;
          const actObj = options.actual !== null && (typeof options.actual === 'object' || typeof options.actual === 'function');
          const expObj = options.expected !== null && (typeof options.expected === 'object' || typeof options.expected === 'function');
          if (actObj && expObj) {
            const aFmt = formatForDiff(options.actual);
            const eFmt = formatForDiff(options.expected);
            if (!customHead && aFmt === eFmt) {
              msg = `Values have same structure but are not reference-equal:\n\n${aFmt}\n`;
            } else {
              const aLines = aFmt.split('\n');
              const eLines = eFmt.split('\n');
              let out = [];
              if (aLines.length > 1 && eLines.length > 1 && aLines[aLines.length - 1] === eLines[eLines.length - 1] && aLines.length <= 200 && eLines.length <= 200) {
                const rawOps = runLineLcs(aLines, eLines);
                for (let k = 0; k < rawOps.length; k++) {
                  const op = rawOps[k];
                  out.push((op.t === ' ' ? '  ' : op.t + ' ') + op.l);
                }
              } else {
                for (let i = 0; i < aLines.length; i++) out.push('+ ' + aLines[i]);
                for (let i = 0; i < eLines.length; i++) out.push('- ' + eLines[i]);
              }
              const head = customHead || 'Expected "actual" to be reference-equal to "expected":';
              msg = `${head}\n+ actual - expected\n\n${out.join('\n')}\n`;
            }
          } else {
            const aFmt = formatForDiff(options.actual);
            const eFmt = formatForDiff(options.expected);
            const head = customHead || 'Expected values to be strictly equal:';
            const bothStrings = typeof options.actual === 'string' && typeof options.expected === 'string' &&
              !aFmt.includes('\n') && !eFmt.includes('\n');
            let divergeIdx = 0;
            if (bothStrings) {
              const minL = Math.min(options.actual.length, options.expected.length);
              while (divergeIdx < minL && options.actual[divergeIdx] === options.expected[divergeIdx]) divergeIdx++;
            }
            if (bothStrings && divergeIdx > 0 && options.actual.length >= 8 && options.expected.length >= 8) {
              msg = `${head}\n+ actual - expected\n\n+ ${aFmt}\n- ${eFmt}\n${' '.repeat(3 + divergeIdx)}^\n`;
            } else {
              const isShort = !aFmt.includes('\n') && !eFmt.includes('\n') &&
                typeof options.actual !== 'function' && typeof options.expected !== 'function' &&
                (aFmt.length + eFmt.length) < 60;
              if (isShort) {
                msg = `${head}\n\n${aFmt} !== ${eFmt}\n`;
              } else {
                const aLines = aFmt.split('\n');
                const eLines = eFmt.split('\n');
                const out = [];
                for (let i = 0; i < aLines.length; i++) out.push('+ ' + aLines[i]);
                for (let i = 0; i < eLines.length; i++) out.push('- ' + eLines[i]);
                msg = `${head}\n+ actual - expected\n\n${out.join('\n')}\n`;
              }
            }
          }
        } else if (options.operator === 'notStrictEqual') {
          if (typeof options.actual === 'object' && options.actual !== null) {
            const valStr = formatForDiff(options.actual);
            msg = valStr.length > 40 || valStr.includes('\n')
              ? `Expected "actual" not to be reference-equal to "expected":\n\n${valStr}\n`
              : `Expected "actual" not to be reference-equal to "expected": ${valStr}`;
          } else {
            const valStr = safeStr(options.actual);
            msg = valStr.length > 40 || valStr.includes('\n')
              ? `Expected "actual" to be strictly unequal to:\n\n${valStr}`
              : `Expected "actual" to be strictly unequal to: ${valStr}`;
          }
        } else if (options.operator === '==' || options.operator === '!=' || options.operator === '===' || options.operator === '!==') {
          msg = `${safeStr(options.actual)} ${options.operator} ${safeStr(options.expected)}`;
        } else {
          msg = `Expected values to be ${options.operator || 'equal'}:\n${safeStr(options.actual)} ${options.operator || '!=='} ${safeStr(options.expected)}`;
        }
        super(msg);
        this.name = 'AssertionError';
        this.code = 'ERR_ASSERTION';
        this.actual = options.actual;
        this.expected = options.expected;
        this.operator = options.operator;
        this.generatedMessage = !hasMsg;
        const startFn = options.stackStartFn || options.stackStartFunction;
        if (startFn && typeof Error.captureStackTrace === 'function') {
          Error.captureStackTrace(this, startFn);
        }
        const header = `${this.name} [${this.code}]: ${this.message}`;
        if (typeof this.stack !== 'string' || !this.stack.includes(this.message)) {
          const desc = Object.create(null);
          desc.value = this.stack ? `${header}\n${this.stack}` : header;
          desc.writable = true;
          desc.enumerable = false;
          desc.configurable = true;
          Object.defineProperty(this, 'stack', desc);
        }
      }
      toString() {
        return `${this.name} [${this.code}]: ${this.message}`;
      }
      [Symbol.for('nodejs.util.inspect.custom')]() {
        const formatField = (val) => {
          if (typeof val === 'string') {
            const lines = val.split('\n');
            if (lines.length > 10) {
              let out = `'${JSON.stringify(lines[0] + '\n').slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"')}' +`;
              for (let i = 1; i < 10; i++) {
                const seg = JSON.stringify(lines[i] + '\n').slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
                out += `\n    '${seg}' +`;
              }
              out += `\n    '...'`;
              return out;
            }
            if (val.length > 488) {
              const sliced = JSON.stringify(val.slice(0, 488)).slice(1, -1).replace(/'/g, "\\'").replace(/\\"/g, '"');
              return `'${sliced}...'`;
            }
          }
          if (typeof globalThis.__home_util_inspect === 'function') {
            try { return globalThis.__home_util_inspect(val, { colors: false, depth: -1 }); } catch {}
          }
          return String(val);
        };
        const base = typeof this.stack === 'string' && this.stack.length > 0 ? this.stack : this.toString();
        return `${base} {\n  generatedMessage: ${this.generatedMessage},\n  code: '${this.code}',\n  actual: ${formatField(this.actual)},\n  expected: ${formatField(this.expected)},\n  operator: '${this.operator}'\n}`;
      }
    }
    Object.defineProperty(NodeAssertionError, Symbol.hasInstance, {
      configurable: true,
      value(inst) {
        return Boolean(inst && typeof inst === 'object' && (inst.name === 'AssertionError' || inst.code === 'ERR_ASSERTION'));
      },
    });
    try { Object.defineProperty(NodeAssertionError, 'name', { value: 'AssertionError', configurable: true }); } catch {}
    assertMod.AssertionError = NodeAssertionError;
    if (assertMod.strict) assertMod.strict.AssertionError = NodeAssertionError;

    function isPartialMatch(actual, expected, seen = new WeakSet()) {
      if (Object.is(actual, expected)) return true;
      if (typeof actual !== 'object' || actual === null || typeof expected !== 'object' || expected === null) return false;
      if (expected instanceof Date) return actual instanceof Date && Object.is(actual.getTime(), expected.getTime());
      if (expected instanceof RegExp) return actual instanceof RegExp && actual.source === expected.source && actual.flags === expected.flags;
      if (ArrayBuffer.isView(expected)) {
        if (!ArrayBuffer.isView(actual) || actual.constructor !== expected.constructor || actual.byteLength !== expected.byteLength) return false;
        const a = new Uint8Array(actual.buffer, actual.byteOffset, actual.byteLength);
        const b = new Uint8Array(expected.buffer, expected.byteOffset, expected.byteLength);
        for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
      }
      if (expected instanceof ArrayBuffer) {
        if (!(actual instanceof ArrayBuffer) || actual.byteLength !== expected.byteLength) return false;
        const a = new Uint8Array(actual), b = new Uint8Array(expected);
        for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
      }
      if (typeof SharedArrayBuffer === 'function' && expected instanceof SharedArrayBuffer) {
        if (!(actual instanceof SharedArrayBuffer) || actual.byteLength !== expected.byteLength) return false;
        const a = new Uint8Array(actual), b = new Uint8Array(expected);
        for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
      }
      if (seen.has(expected)) return true;
      seen.add(expected);
      if (expected instanceof Set) {
        if (!(actual instanceof Set)) return false;
        for (const item of expected) {
          let found = false;
          for (const candidate of actual) {
            if (isPartialMatch(candidate, item, seen)) { found = true; break; }
          }
          if (!found) return false;
        }
        return true;
      }
      if (expected instanceof Map) {
        if (!(actual instanceof Map)) return false;
        for (const [k, v] of expected) {
          if (actual.has(k)) {
            if (!isPartialMatch(actual.get(k), v, seen)) return false;
          } else {
            let found = false;
            for (const [ak, av] of actual) {
              if (isPartialMatch(ak, k, seen) && isPartialMatch(av, v, seen)) { found = true; break; }
            }
            if (!found) return false;
          }
        }
        return true;
      }
      if (expected instanceof Error) {
        if (!(actual instanceof Error)) return false;
        if (actual.name !== expected.name || actual.message !== expected.message) return false;
      }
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
        if (!Object.prototype.hasOwnProperty.call(actual, key)) return false;
        if (!isPartialMatch(actual[key], expected[key], seen)) return false;
      }
      for (const sym of Object.getOwnPropertySymbols(expected)) {
        if (!Object.prototype.propertyIsEnumerable.call(expected, sym)) continue;
        if (!Object.prototype.hasOwnProperty.call(actual, sym) || !Object.prototype.propertyIsEnumerable.call(actual, sym)) return false;
        if (!isPartialMatch(actual[sym], expected[sym], seen)) return false;
      }
      return true;
    }
    assertMod.partialDeepStrictEqual = function partialDeepStrictEqual(actual, expected, message) {
      if (!isPartialMatch(actual, expected)) {
        throw new NodeAssertionError({ actual, expected, operator: 'partialDeepStrictEqual', message });
      }
    };
    if (assertMod.strict) assertMod.strict.partialDeepStrictEqual = assertMod.partialDeepStrictEqual;
    if (builtins.util && typeof builtins.util.isPartialDeepStrictEqual !== 'function') {
      builtins.util.isPartialDeepStrictEqual = (actual, expected) => isPartialMatch(actual, expected);
      if (builtins['node:util'] && builtins['node:util'] !== builtins.util) {
        builtins['node:util'].isPartialDeepStrictEqual = builtins.util.isPartialDeepStrictEqual;
      }
    }
  }


  // Wire core assert methods onto enhanced NodeAssertionError
  if (builtins.assert && builtins.assert.AssertionError) {
    const a = builtins.assert;
    const AE = a.AssertionError;
    const failWith = (actual, expected, operator, message) => {
      if (message instanceof Error || (builtins.util && builtins.util.types && builtins.util.types.isNativeError(message))) throw message;
      throw new AE({ actual, expected, operator, message });
    };
    a.ok = function ok(value, message) {
      if (!value) {
        if (arguments.length === 0) {
          const e = new AE({ actual: undefined, expected: true, operator: '==', message: 'No value argument passed to `assert.ok()`' });
          e.generatedMessage = true;
          throw e;
        }
        failWith(value, true, '==', message);
      }
    };
    const failStrictEqual = function strictEqual(actual, expected, message) {
      if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'The "actual" and "expected" arguments must be specified.', TypeError);
      if (!Object.is(actual, expected)) failWith(actual, expected, 'strictEqual', message);
    };
    const failNotStrictEqual = function notStrictEqual(actual, expected, message) {
      if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'The "actual" and "expected" arguments must be specified.', TypeError);
      if (Object.is(actual, expected)) failWith(actual, expected, 'notStrictEqual', message);
    };

    if (typeof nativeStrictEqual === 'function') {
      Object.defineProperty(nativeStrictEqual, '__fail', { value: failStrictEqual, writable: false, enumerable: false, configurable: false });
      try { Object.defineProperty(nativeStrictEqual, 'name', { value: 'strictEqual', configurable: true }); } catch {}
      try { Object.defineProperty(nativeStrictEqual, 'length', { value: 3, configurable: true }); } catch {}
      a.strictEqual = nativeStrictEqual;
    } else {
      a.strictEqual = failStrictEqual;
    }
    if (typeof nativeNotStrictEqual === 'function') {
      Object.defineProperty(nativeNotStrictEqual, '__fail', { value: failNotStrictEqual, writable: false, enumerable: false, configurable: false });
      try { Object.defineProperty(nativeNotStrictEqual, 'name', { value: 'notStrictEqual', configurable: true }); } catch {}
      try { Object.defineProperty(nativeNotStrictEqual, 'length', { value: 3, configurable: true }); } catch {}
      a.notStrictEqual = nativeNotStrictEqual;
    } else {
      a.notStrictEqual = failNotStrictEqual;
    }
    const copyOwn = (src, dst) => {
      const descs = Object.getOwnPropertyDescriptors(src);
      for (const key of Reflect.ownKeys(descs)) {
        if (key === 'length' || key === 'name' || key === 'prototype') continue;
        try { Object.defineProperty(dst, key, descs[key]); } catch {}
      }
    };
    const assertFn = function assert(value, message) {
      if (value) return;
      return a.ok.apply(this, arguments);
    };
    copyOwn(a, assertFn);
    assertFn.ok = a.ok;
    assertFn.strictEqual = a.strictEqual;
    assertFn.notStrictEqual = a.notStrictEqual;
    builtins.assert = assertFn;
    builtins['node:assert'] = assertFn;
    if (a.strict) {
      const strictFn = function strict(value, message) {
        if (value) return;
        return a.ok.apply(this, arguments);
      };
      copyOwn(a.strict, strictFn);
      strictFn.ok = a.ok;
      strictFn.strictEqual = a.strictEqual;
      strictFn.notStrictEqual = a.notStrictEqual;
      strictFn.equal = a.strictEqual;
      strictFn.notEqual = a.notStrictEqual;
      strictFn.strict = strictFn;
      assertFn.strict = strictFn;
      builtins['assert/strict'] = strictFn;
      builtins['node:assert/strict'] = strictFn;
    }
  }


  // Node 24+ assert.Assert class, repl.Recoverable, domain.createDomain, async_hooks.asyncWrapProviders, worker_threads.markAsUncloneable
  if (builtins.assert && typeof builtins.assert.Assert !== 'function') {
    const assertBase = builtins.assert;
    const assertStrictBase = builtins['assert/strict'] || builtins['node:assert/strict'] || assertBase.strict || assertBase;
    class Assert {
      constructor(options = {}) {
        const opts = options && typeof options === 'object' ? options : {};
        if (opts.diff !== undefined && opts.diff !== 'simple' && opts.diff !== 'full') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.diff' must be one of: 'simple', 'full'. Received '${opts.diff}'`, TypeError);
        }
        const strictMode = opts.strict !== false;
        const src = strictMode ? assertStrictBase : assertBase;
        this.ok = src.ok;
        this.fail = src.fail;
        this.equal = strictMode ? src.strictEqual : src.equal;
        this.notEqual = strictMode ? src.notStrictEqual : src.notEqual;
        this.deepEqual = strictMode ? src.deepStrictEqual : src.deepEqual;
        this.notDeepEqual = strictMode ? src.notDeepStrictEqual : src.notDeepEqual;
        this.strictEqual = src.strictEqual;
        this.notStrictEqual = src.notStrictEqual;
        this.deepStrictEqual = src.deepStrictEqual;
        this.notDeepStrictEqual = src.notDeepStrictEqual;
        this.partialDeepStrictEqual = src.partialDeepStrictEqual || assertBase.partialDeepStrictEqual;
        this.throws = src.throws;
        this.doesNotThrow = src.doesNotThrow;
        this.rejects = src.rejects;
        this.doesNotReject = src.doesNotReject;
        this.ifError = src.ifError;
        this.match = src.match;
        this.doesNotMatch = src.doesNotMatch;
      }
    }
    builtins.assert.Assert = Assert;
    if (builtins['node:assert']) builtins['node:assert'].Assert = Assert;
    if (builtins['assert/strict']) builtins['assert/strict'].Assert = Assert;
    if (builtins['node:assert/strict']) builtins['node:assert/strict'].Assert = Assert;
  }



    return { assertMod: builtins.assert, strictMod: builtins['assert/strict'] || (builtins.assert && builtins.assert.strict) };
  };

  out.initAllowedNodeEnvFlags = function initAllowedNodeEnvFlags() {
      const baseFlags = [
        '--conditions', '-C', '--diagnostic-dir', '--disable-proto', '--dns-result-order',
        '--enable-fips', '--enable-source-maps', '--env-file', '--env-file-if-exists',
        '--experimental-addon-modules', '--experimental-async-context-frame',
        '--experimental-default-type', '--experimental-detect-module', '--experimental-import-meta-resolve',
        '--experimental-loader', '--experimental-network-inspection', '--experimental-permission',
        '--experimental-print-required-tla', '--experimental-require-module',
        '--experimental-shadow-realm', '--experimental-specifier-resolution',
        '--experimental-strip-types', '--experimental-test-coverage', '--experimental-test-module-mocks',
        '--experimental-transform-types', '--experimental-vm-modules', '--experimental-wasm-modules',
        '--expose-gc', '--force-context-aware', '--force-fips', '--force-node-api-uncaught-exceptions-policy',
        '--frozen-intrinsics', '--heapsnapshot-near-heap-limit', '--heapsnapshot-signal',
        '--http-max-http-header-size', '--icu-data-dir', '--import', '--input-type',
        '--insecure-http-parser', '--inspect', '--inspect-brk', '--inspect-port', '--inspect-publish-uid',
        '--max-http-header-size', '--max-old-space-size', '--network-family-autoselection-attempt-timeout',
        '--no-addons', '--no-deprecation', '--no-experimental-detect-module', '--no-experimental-fetch',
        '--no-experimental-global-customevent', '--no-experimental-global-webcrypto',
        '--no-experimental-repl-await', '--no-experimental-require-module', '--no-experimental-sqlite',
        '--no-experimental-strip-types', '--no-experimental-websocket', '--no-extra-info-on-fatal-exception',
        '--no-force-async-hooks-checks', '--no-global-search-paths', '--no-network-family-autoselection',
        '--no-warnings', '--openssl-config', '--openssl-legacy-provider', '--openssl-shared-config',
        '--pending-deprecation', '--preserve-symlinks', '--preserve-symlinks-main', '--prof-process',
        '--redirect-warnings', '--report-compact', '--report-dir', '--report-directory',
        '--report-exclude-network', '--report-filename', '--report-on-fatalerror', '--report-on-signal',
        '--report-signal', '--report-uncaught-exception', '--require', '-r', '--secure-heap',
        '--secure-heap-min', '--stack-trace-limit', '--test-name-pattern', '--test-reporter',
        '--test-reporter-destination', '--test-shard', '--throw-deprecation', '--title',
        '--tls-cipher-list', '--tls-keylog', '--tls-max-v1.2', '--tls-max-v1.3',
        '--tls-min-v1.0', '--tls-min-v1.1', '--tls-min-v1.2', '--tls-min-v1.3',
        '--trace-deprecation', '--trace-event-categories', '--trace-event-file-pattern',
        '--trace-exit', '--trace-sigint', '--trace-sync-io', '--trace-tls', '--trace-uncaught',
        '--trace-warnings', '--track-heap-objects', '--unhandled-rejections', '--use-bundled-ca',
        '--use-largepages', '--use-openssl-ca', '--use-system-ca', '--v8-pool-size',
        '--watch', '--watch-path', '--watch-preserve-output', '--zero-fill-buffers',
      ];
      class NodeEnvironmentFlagsSet extends Set {
        constructor(items) {
          super(items);
          this._normalized = new Set();
          for (const f of items) {
            this._normalized.add(f);
            if (f.startsWith('--')) this._normalized.add(f.slice(2));
          }
        }
        has(key) {
          if (typeof key !== 'string') return false;
          let k = key;
          const eq = k.indexOf('=');
          if (eq !== -1) k = k.slice(0, eq);
          if (k.startsWith('--')) k = '--' + k.slice(2).replace(/_/g, '-');
          else if (!k.startsWith('-')) k = k.replace(/_/g, '-');
          return this._normalized.has(k);
        }
        add() { return this; }
        delete() { return false; }
        clear() {}
      }
      return new NodeEnvironmentFlagsSet(baseFlags);

  };

  out.initProcessReport = function initProcessReport(proc, prevReport) {
      let nativeReportHeader = null;
      if (prevReport && typeof prevReport.getReport === 'function') {
        try {
          const prevRep = prevReport.getReport();
          if (prevRep && prevRep.header && typeof prevRep.header === 'object') {
            nativeReportHeader = prevRep.header;
          }
        } catch {}
      }
      let reportDir = '';
      let reportFilename = '';
      let reportCompact = false;
      let reportExcludeNetwork = false;
      let reportExcludeEnv = false;
      let reportOnFatalError = false;
      let reportOnSignal = false;
      let reportOnUncaughtException = false;
      let reportSignal = 'SIGUSR2';
      let reportSeq = 0;

      const knownSignals = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {
        SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGBUS: 7,
        SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12, SIGPIPE: 13,
        SIGALRM: 14, SIGTERM: 15, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19, SIGTSTP: 20,
        SIGTTIN: 21, SIGTTOU: 22, SIGURG: 23, SIGXCPU: 24, SIGXFSZ: 25, SIGVTALRM: 26,
        SIGPROF: 27, SIGWINCH: 28, SIGIO: 29, SIGSYS: 31,
      };

      const buildReport = (err, targetFilename) => {
        const osMod = builtins.os || {};
        const now = new Date();
        const mem = typeof proc.memoryUsage === 'function' ? proc.memoryUsage() : { rss: 0, heapTotal: 0, heapUsed: 0, external: 0, arrayBuffers: 0 };
        const resUsage = typeof proc.resourceUsage === 'function' ? proc.resourceUsage() : {};
        const errStack = err && typeof err.stack === 'string'
          ? err.stack.split('\n').slice(1).map((l) => l.trim()).filter(Boolean)
          : [];
        const errProps = {};
        if (err && typeof err === 'object') {
          for (const k of Object.keys(err)) {
            if (k !== 'name' && k !== 'message' && k !== 'stack') errProps[k] = err[k];
          }
        }
        return {
          header: {
            reportVersion: 4,
            event: err ? 'Exception' : 'JavaScript API',
            trigger: 'GetReport',
            filename: targetFilename || null,
            dumpEventTime: now.toISOString(),
            dumpEventTimeStamp: String(now.getTime()),
            processId: proc.pid || 0,
            threadId: 0,
            cwd: typeof proc.cwd === 'function' ? proc.cwd() : '',
            commandLine: Array.isArray(proc.argv) ? proc.argv.slice() : [],
            nodejsVersion: proc.version || 'v22.0.0',
            wordSize: 64,
            arch: proc.arch || 'arm64',
            platform: proc.platform || 'darwin',
            ...(nativeReportHeader && nativeReportHeader.glibcVersionRuntime ? { glibcVersionRuntime: nativeReportHeader.glibcVersionRuntime } : {}),
            componentVersions: Object.assign({}, proc.versions || {}),
            release: Object.assign({ name: 'node' }, proc.release || {}),
            osName: typeof osMod.type === 'function' ? osMod.type() : (proc.platform || 'Darwin'),
            osRelease: typeof osMod.release === 'function' ? osMod.release() : '',
            osVersion: typeof osMod.version === 'function' ? osMod.version() : '',
            osMachine: typeof osMod.machine === 'function' ? osMod.machine() : (proc.arch || 'arm64'),
            cpus: typeof osMod.cpus === 'function' ? osMod.cpus() : [],
            networkInterfaces: reportExcludeNetwork ? [] : (typeof osMod.networkInterfaces === 'function' ? Object.entries(osMod.networkInterfaces()).flatMap(([name, list]) => (list || []).map((i) => Object.assign({ name }, i))) : []),
            host: typeof osMod.hostname === 'function' ? osMod.hostname() : 'localhost',
          },
          javascriptStack: {
            message: err ? (err.name && err.message !== undefined ? `${err.name}: ${err.message}` : String(err)) : 'No stack.',
            stack: errStack,
            errorProperties: errProps,
          },
          javascriptHeap: {
            totalMemory: mem.heapTotal || 0,
            executableMemory: 0,
            totalCommittedMemory: mem.heapTotal || 0,
            availableMemory: typeof proc.availableMemory === 'function' ? proc.availableMemory() : 0,
            totalGlobalHandlesMemory: 0,
            usedGlobalHandlesMemory: 0,
            usedMemory: mem.heapUsed || 0,
            memoryLimit: 0,
            mallocedMemory: mem.external || 0,
            externalMemory: mem.external || 0,
            peakMallocedMemory: mem.external || 0,
            nativeContextCount: 1,
            detachedContextCount: 0,
            doesZapGarbage: 0,
            heapSpaces: {},
          },
          nativeStack: [],
          resourceUsage: {
            rss: mem.rss || 0,
            free_memory: typeof osMod.freemem === 'function' ? osMod.freemem() : 0,
            total_memory: typeof osMod.totalmem === 'function' ? osMod.totalmem() : 0,
            available_memory: typeof proc.availableMemory === 'function' ? proc.availableMemory() : 0,
            maxRss: resUsage.maxRSS || 0,
            constrained_memory: typeof proc.constrainedMemory === 'function' ? proc.constrainedMemory() : 0,
            userCpuSeconds: (resUsage.userCPUTime || 0) / 1e6,
            kernelCpuSeconds: (resUsage.systemCPUTime || 0) / 1e6,
            cpuConsumptionPercent: 0,
            userCpuConsumptionPercent: 0,
            kernelCpuConsumptionPercent: 0,
            pageFaults: { IORequired: resUsage.majorPageFault || 0, IONotRequired: resUsage.minorPageFault || 0 },
            fsActivity: { reads: resUsage.fsRead || 0, writes: resUsage.fsWrite || 0 },
          },
          uvthreadResourceUsage: {
            userCpuSeconds: (resUsage.userCPUTime || 0) / 1e6,
            kernelCpuSeconds: (resUsage.systemCPUTime || 0) / 1e6,
            cpuConsumptionPercent: 0,
            userCpuConsumptionPercent: 0,
            kernelCpuConsumptionPercent: 0,
            fsActivity: { reads: resUsage.fsRead || 0, writes: resUsage.fsWrite || 0 },
          },
          libuv: [],
          workers: [],
          environmentVariables: reportExcludeEnv ? {} : Object.assign({}, proc.env || {}),
          userLimits: {},
          sharedObjects: [],
        };
      };

      const makeReportObj = {
        writeReport(file, err) {
          if (typeof file === 'object' && file !== null) {
            err = file;
            file = undefined;
          }
          if (file !== undefined && typeof file !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "file" argument must be of type string.', TypeError);
          }
          if (err !== undefined && (err === null || typeof err !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type object.', TypeError);
          }
          let outName = file || reportFilename;
          if (!outName) {
            const now = new Date();
            const pad = (n, w = 2) => String(n).padStart(w, '0');
            const ymd = `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}`;
            const hms = `${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
            outName = `report.${ymd}.${hms}.${proc.pid || 0}.0.${pad(++reportSeq, 3)}.json`;
          }
          const pathMod = builtins.path;
          const fullPath = (reportDir && pathMod && !pathMod.isAbsolute(outName)) ? pathMod.join(reportDir, outName) : outName;
          const reportData = buildReport(err, fullPath);
          const json = reportCompact ? JSON.stringify(reportData) : JSON.stringify(reportData, null, 2);
          if (builtins.fs && typeof builtins.fs.writeFileSync === 'function') {
            builtins.fs.writeFileSync(fullPath, json + '\n', 'utf8');
          }
          return fullPath;
        },
        getReport(err) {
          if (err !== undefined && (err === null || typeof err !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type object.', TypeError);
          }
          return buildReport(err, null);
        },
        get directory() { return reportDir; },
        set directory(val) {
          if (typeof val !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "directory" argument must be of type string.', TypeError);
          reportDir = val;
        },
        get filename() { return reportFilename; },
        set filename(val) {
          if (typeof val !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "filename" argument must be of type string.', TypeError);
          reportFilename = val;
        },
        get compact() { return reportCompact; },
        set compact(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "compact" argument must be of type boolean.', TypeError);
          reportCompact = val;
        },
        get excludeNetwork() { return reportExcludeNetwork; },
        set excludeNetwork(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "excludeNetwork" argument must be of type boolean.', TypeError);
          reportExcludeNetwork = val;
        },
        get signal() { return reportSignal; },
        set signal(val) {
          if (typeof val !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "signal" argument must be of type string.', TypeError);
          if (!Object.prototype.hasOwnProperty.call(knownSignals, val)) {
            throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${val}`, TypeError);
          }
          reportSignal = val;
        },
        get reportOnFatalError() { return reportOnFatalError; },
        set reportOnFatalError(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "reportOnFatalError" argument must be of type boolean.', TypeError);
          reportOnFatalError = val;
        },
        get reportOnSignal() { return reportOnSignal; },
        set reportOnSignal(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "reportOnSignal" argument must be of type boolean.', TypeError);
          reportOnSignal = val;
        },
        get reportOnUncaughtException() { return reportOnUncaughtException; },
        set reportOnUncaughtException(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "reportOnUncaughtException" argument must be of type boolean.', TypeError);
          reportOnUncaughtException = val;
        },
        get excludeEnv() { return reportExcludeEnv; },
        set excludeEnv(val) {
          if (typeof val !== 'boolean') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "excludeEnv" argument must be of type boolean.', TypeError);
          reportExcludeEnv = val;
        },
      };
      Object.defineProperty(makeReportObj, '__home_full_report', { value: true, enumerable: false, configurable: false });
      return makeReportObj;

  };

  out.initCryptoHasher = function initCryptoHasher() {
    const CH_ALGS = Object.freeze([
      'blake2b256', 'blake2b512', 'blake2s256',
      'md4', 'md5', 'ripemd160',
      'sha1', 'sha224', 'sha256', 'sha384', 'sha512',
      'sha512-224', 'sha512-256',
      'sha3-224', 'sha3-256', 'sha3-384', 'sha3-512',
      'shake128', 'shake256',
    ]);
    const CH_BYTE_LENGTHS = {
      md4: 16, md5: 16, ripemd160: 20, sha1: 20, 'sha-1': 20,
      sha224: 28, 'sha-224': 28, sha256: 32, 'sha-256': 32,
      sha384: 48, 'sha-384': 48, sha512: 64, 'sha-512': 64,
      'sha512-224': 28, 'sha512-256': 32, sha512_256: 32,
      'sha3-224': 28, 'sha3-256': 32, 'sha3-384': 48, 'sha3-512': 64,
      blake2b256: 32, blake2b512: 64, blake2s256: 32,
      shake128: 16, 'shake-128': 16, shake256: 32, 'shake-256': 32,
    };
    const makeInnerHasher = (alg, hmacKey) => (hmacKey !== undefined && hmacKey !== null
      ? builtins.crypto.createHmac(alg, hmacKey)
      : builtins.crypto.createHash(alg));
    class CompatCryptoHasher {
      constructor(algorithm, hmacKey) {
        this._alg = String(algorithm);
        this._hmacKey = hmacKey;
        this._inner = makeInnerHasher(this._alg, this._hmacKey);
      }
      get algorithm() { return this._alg; }
      get byteLength() { return CH_BYTE_LENGTHS[this._alg.toLowerCase()] || 32; }
      update(data, encoding) {
        const input = (data instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && data instanceof SharedArrayBuffer))
          ? new Uint8Array(data)
          : data;
        this._inner.update(input, encoding);
        return this;
      }
      digest(encoding) {
        const prev = this._inner;
        this._inner = makeInnerHasher(this._alg, this._hmacKey);
        if (encoding === undefined) return prev.digest();
        if (ArrayBuffer.isView(encoding)) {
          const res = prev.digest();
          const out = new Uint8Array(encoding.buffer, encoding.byteOffset, encoding.byteLength);
          out.set(res.subarray(0, out.length));
          return encoding;
        }
        return prev.digest(encoding);
      }
      copy() {
        const c = Object.create(CompatCryptoHasher.prototype);
        c._alg = this._alg;
        c._hmacKey = this._hmacKey;
        c._inner = this._inner.copy();
        return c;
      }
      static hash(algorithm, data, encoding) {
        return new CompatCryptoHasher(algorithm).update(data).digest(encoding);
      }
    }
    Object.defineProperty(CompatCryptoHasher, 'algorithms', {
      value: CH_ALGS,
      writable: false,
      enumerable: true,
      configurable: true,
    });
    return CompatCryptoHasher;


  };

  out.initDateFallback = function initDateFallback(OrigDate, origDateParse) {
    const MONTHS_3 = { jan: 0, feb: 1, mar: 2, apr: 3, may: 4, jun: 5, jul: 6, aug: 7, sep: 8, oct: 9, nov: 10, dec: 11 };
    const TZ_MAP = { ut: 0, utc: 0, gmt: 0, est: -300, edt: -240, cst: -360, cdt: -300, mst: -420, mdt: -360, pst: -480, pdt: -420 };
    const SHORT_YEAR_OFFSET_RE = /(?:\b\d{1,2}\s+[a-zA-Z]{3,}\s+\d{1,2}\s+\d{1,2}:\d{2})|(?:^|[\s)])(?:EST|EDT|CST|CDT|MST|MDT|PST|PDT)(?:$|[\s(])/i;
    const parseV8DateFallback = function parseV8DateFallback(str) {
      if (typeof str !== 'string') return NaN;
      const s0 = str.trim();
      if (!s0) return NaN;
      const isoDateOnly = /^([+-]?\d{6})-(\d{2})-(\d{2})$/.exec(s0);
      if (isoDateOnly) {
        const y = Number(isoDateOnly[1]);
        const mo = Number(isoDateOnly[2]);
        const d = Number(isoDateOnly[3]);
        if (mo < 1 || mo > 12 || d < 1 || d > 31) return NaN;
        const dt = new OrigDate(0);
        dt.setUTCFullYear(y, mo - 1, d);
        dt.setUTCHours(0, 0, 0, 0);
        return dt.getTime();
      }
      const isoM = /^([+-]\d{6}|\d{4})(?:-(\d{2})(?:-(\d{2}))?)?T(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(Z|[+-]\d{2}:?\d{2})?$/.exec(s0);
      if (isoM) {
        const y = Number(isoM[1]);
        const mo = isoM[2] !== undefined ? Number(isoM[2]) : 1;
        const d = isoM[3] !== undefined ? Number(isoM[3]) : 1;
        const h = Number(isoM[4]);
        const mi = Number(isoM[5]);
        const sc = isoM[6] !== undefined ? Number(isoM[6]) : 0;
        const ms = isoM[7] !== undefined ? Number(isoM[7].slice(0, 3).padEnd(3, '0')) : 0;
        if (mo < 1 || mo > 12 || d < 1 || d > 31 || mi > 59 || sc > 59) return NaN;
        if (h > 24 || (h === 24 && (mi !== 0 || sc !== 0 || ms !== 0))) return NaN;
        if (isoM[8]) {
          let offMin = 0;
          if (isoM[8] !== 'Z') {
            const sign = isoM[8][0] === '+' ? 1 : -1;
            const clean = isoM[8].slice(1).replace(':', '');
            const oh = Number(clean.slice(0, 2)), om = Number(clean.slice(2, 4));
            if (oh > 23 || om > 59) return NaN;
            offMin = sign * (oh * 60 + om);
          }
          const dt = new OrigDate(0);
          dt.setUTCFullYear(y, mo - 1, d);
          dt.setUTCHours(h, mi, sc, ms);
          return dt.getTime() - offMin * 60000;
        }
        const dt = new OrigDate(0);
        dt.setFullYear(y, mo - 1, d);
        dt.setHours(h, mi, sc, ms);
        return dt.getTime();
      }
      if (/^\d{4}-\d{2}-\d{2}T/i.test(s0)) return NaN;
      const spIso = /^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?\s+([+-])(\d{2}):?(\d{2})$/.exec(s0);
      if (spIso) {
        const ms = spIso[7] ? Number(spIso[7].slice(0, 3).padEnd(3, '0')) : 0;
        const sign = spIso[8] === '+' ? -1 : 1;
        const offMs = sign * (Number(spIso[9]) * 60 + Number(spIso[10])) * 60000;
        return OrigDate.UTC(Number(spIso[1]), Number(spIso[2]) - 1, Number(spIso[3]), Number(spIso[4]), Number(spIso[5]), Number(spIso[6] || 0), ms) + offMs;
      }
      let cleaned = '';
      let depth = 0;
      for (let i = 0; i < s0.length; i++) {
        const ch = s0[i];
        if (ch === '(') {
          if (depth === 0) cleaned += ' ';
          depth++;
        } else if (ch === ')') {
          if (depth === 0) return NaN;
          depth--;
          if (depth === 0) cleaned += ' ';
        } else if (depth === 0) {
          cleaned += ch;
        }
      }
      if (/\d\([^)]*\)\s*(?:am|pm)\b/i.test(s0)) return NaN;
      if (/[a-zA-Z]\([^)]*\)[a-zA-Z]/.test(s0)) {
        const strippedRaw = s0.replace(/\([^)]*\)/g, '');
        if (/\b(?:utc|ut|gmt|est|edt|cst|cdt|mst|mdt|pst|pdt)\b/i.test(strippedRaw) && !/\b(?:utc|ut|gmt|est|edt|cst|cdt|mst|mdt|pst|pdt)\b/i.test(cleaned)) {
          return NaN;
        }
      }
      const tokens = [];
      let i = 0;
      const n = cleaned.length;
      while (i < n) {
        const ch = cleaned[i];
        if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === ',') { i++; continue; }
        const tm = /^(\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(?=[zZ](?:\s|$)|[\s,\-+]|$)/.exec(cleaned.slice(i));
        if (tm) {
          tokens.push({ kind: 'time', h: Number(tm[1]), mi: Number(tm[2]), sc: tm[3] ? Number(tm[3]) : 0, ms: tm[4] ? Number(tm[4].slice(0, 3).padEnd(3, '0')) : 0 });
          i += tm[0].length;
          if (cleaned[i] === 'Z' || cleaned[i] === 'z') { tokens.push({ kind: 'tz', min: 0 }); i++; }
          continue;
        }
        if ((ch === '+' || ch === '-') && i + 1 < n && cleaned[i + 1] >= '0' && cleaned[i + 1] <= '9') {
          const prev = tokens.length > 0 ? tokens[tokens.length - 1] : null;
          const isAfterTzOrTime = prev && (prev.kind === 'tz' || prev.kind === 'time' || prev.kind === 'ampm' || prev.kind === 'num');
          const prevChar = i > 0 ? cleaned[i - 1] : ' ';
          const attachedToWord = prevChar !== ' ' && prevChar !== '\t' && prevChar !== ',' && !(prev && prev.kind === 'tz');
          if (ch === '+' || (!attachedToWord && isAfterTzOrTime)) {
            const om = /^([+-])(\d{2}):(\d{2})(?=$|[\s,])|^([+-])(\d{1,4})(?=$|[\s,])/.exec(cleaned.slice(i));
            if (om) {
              let sign, oh, omin;
              if (om[1]) { sign = om[1] === '+' ? 1 : -1; oh = Number(om[2]); omin = Number(om[3]); }
              else {
                sign = om[4] === '+' ? 1 : -1;
                const digits = om[5];
                if (digits.length <= 2) { oh = Number(digits); omin = 0; }
                else if (digits.length === 3) { oh = Number(digits.slice(0, 1)); omin = Number(digits.slice(1)); }
                else { oh = Number(digits.slice(0, 2)); omin = Number(digits.slice(2)); }
              }
              if (oh > 23 || omin > 59) return NaN;
              tokens.push({ kind: 'offset', min: sign * (oh * 60 + omin) });
              i += om[0].length;
              continue;
            }
          }
        }
        if (ch === '-' || ch === '/' || ch === '.') { i++; continue; }
        if (ch >= '0' && ch <= '9') {
          let j = i;
          while (j < n && cleaned[j] >= '0' && cleaned[j] <= '9') j++;
          tokens.push({ kind: 'num', val: Number(cleaned.slice(i, j)), len: j - i });
          i = j;
          continue;
        }
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
          let j = i;
          while (j < n && ((cleaned[j] >= 'a' && cleaned[j] <= 'z') || (cleaned[j] >= 'A' && cleaned[j] <= 'Z'))) j++;
          const word = cleaned.slice(i, j).toLowerCase();
          if (word === 'am' || word === 'pm') tokens.push({ kind: 'ampm', val: word });
          else if (TZ_MAP[word] !== undefined) tokens.push({ kind: 'tz', min: TZ_MAP[word] });
          else if (word.length >= 3 && MONTHS_3[word.slice(0, 3)] !== undefined) tokens.push({ kind: 'month', val: MONTHS_3[word.slice(0, 3)] });
          else tokens.push({ kind: 'word', val: word });
          i = j;
          continue;
        }
        let j = i + 1;
        while (j < n && !/[0-9a-zA-Z\s,:\-+\/.]/.test(cleaned[j])) j++;
        tokens.push({ kind: 'junk', val: cleaned.slice(i, j) });
        i = j;
      }
      let month = null, time = null, ampm = null, tzMin = null, seenDatePart = false;
      const nums = [];
      for (let k = 0; k < tokens.length; k++) {
        const t = tokens[k];
        if (t.kind === 'month') { if (month !== null) return NaN; month = t.val; seenDatePart = true; }
        else if (t.kind === 'num') { nums.push(t); seenDatePart = true; }
        else if (t.kind === 'time') { if (time !== null) return NaN; time = t; seenDatePart = true; }
        else if (t.kind === 'ampm') { if (ampm !== null) return NaN; ampm = t.val; seenDatePart = true; }
        else if (t.kind === 'tz' || t.kind === 'offset') { tzMin = t.min; seenDatePart = true; }
        else if (t.kind === 'word' || t.kind === 'junk') { if (seenDatePart) return NaN; }
      }
      let y, mo, d;
      if (month !== null) {
        if (nums.length !== 2) return NaN;
        mo = month;
        const a = nums[0], b = nums[1];
        const aIsYear = a.val > 31 || (a.len === 4 && b.val <= 31);
        if (aIsYear) { y = a.val; d = b.val; } else { d = a.val; y = b.val; }
        const yTok = aIsYear ? a : b;
        if (y >= 0 && y <= 49 && yTok.len <= 2) y += 2000;
        else if (y >= 50 && y <= 99 && yTok.len <= 2) y += 1900;
      } else {
        if (nums.length !== 3) return NaN;
        const a = nums[0], b = nums[1], c = nums[2];
        if (a.val > 31 || a.len === 4) { y = a.val; mo = b.val - 1; d = c.val; }
        else { mo = a.val - 1; d = b.val; y = c.val; }
        if (y >= 0 && y <= 49 && c.len <= 2) y += 2000;
        else if (y >= 50 && y <= 99 && c.len <= 2) y += 1900;
      }
      if (mo < 0 || mo > 11 || d < 1 || d > 31) return NaN;
      let h = time ? time.h : 0, mi = time ? time.mi : 0, sc = time ? time.sc : 0, ms = time ? time.ms : 0;
      if (ampm === 'pm' && h < 12) h += 12;
      else if (ampm === 'am' && h === 12) h = 0;
      if (h > 24 || mi > 59 || sc > 59 || (h === 24 && (mi || sc || ms))) return NaN;
      const dt = new OrigDate(0);
      if (tzMin !== null) {
        dt.setUTCFullYear(y, mo, d);
        dt.setUTCHours(h, mi, sc, ms);
        return dt.getTime() - tzMin * 60000;
      }
      dt.setFullYear(y, mo, d);
      dt.setHours(h, mi, sc, ms);
      return dt.getTime();
    };

    return parseV8DateFallback;
  };

  return out;
};
