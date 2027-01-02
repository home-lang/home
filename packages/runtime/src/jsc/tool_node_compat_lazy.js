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

            const workerPostMessage = (msg, transfer) => {
              if (workerInstance._terminated) return;
              const transferList = Array.isArray(transfer)
                ? transfer
                : (transfer && typeof transfer === 'object' && Array.isArray(transfer.transfer) ? transfer.transfer : null);
              const transferredPorts = [];
              const nonPortTransfers = [];
              const portMap = new Map();
              const kTransferPortSym = Symbol.for('home.messagePort.transfer');
              if (transferList) {
                for (let i = 0; i < transferList.length; i++) {
                  const item = transferList[i];
                  if (typeof globalThis.MessagePort === 'function' && item instanceof globalThis.MessagePort) {
                    const np = typeof item[kTransferPortSym] === 'function' ? item[kTransferPortSym]() : item;
                    portMap.set(item, np);
                    transferredPorts.push(np);
                  } else {
                    nonPortTransfers.push(item);
                  }
                }
              }
              let cloned = msg;
              if (portMap.has(msg)) {
                cloned = portMap.get(msg);
              } else if (typeof globalThis.structuredClone === 'function') {
                if (nonPortTransfers.length > 0) {
                  cloned = globalThis.structuredClone(msg, { transfer: nonPortTransfers });
                } else if (transferredPorts.length === 0) {
                  try { cloned = globalThis.structuredClone(msg); } catch { cloned = msg; }
                }
              }
              queueMicrotask(() => {
                if (workerInstance._terminated) return;
                const ev = new globalThis.MessageEvent('message', { data: cloned, ports: transferredPorts });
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
            workerSelf.self = workerSelf;
            this._workerSelf = workerSelf;

            try {
              const fn = new Function('__homeWorkerSelf', 'with (__homeWorkerSelf) {\n' + sourceCode + '\n}');
              fn.call(workerSelf, workerSelf);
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
          const portMap = new Map();
          const kTransferPortSym = Symbol.for('home.messagePort.transfer');
          const transferredPorts = [];
          const nonPortTransfers = [];
          if (transferList) {
            for (let i = 0; i < transferList.length; i++) {
              const item = transferList[i];
              if (typeof globalThis.MessagePort === 'function' && item instanceof globalThis.MessagePort) {
                const np = typeof item[kTransferPortSym] === 'function' ? item[kTransferPortSym]() : item;
                portMap.set(item, np);
                transferredPorts.push(np);
              } else {
                nonPortTransfers.push(item);
              }
            }
          }
          let cloned;
          if (portMap.has(data)) {
            cloned = portMap.get(data);
          } else if (typeof globalThis.structuredClone === 'function') {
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

    const kMeasureSecret = Symbol('home.performanceMeasure');
    class PerformanceMeasure {
      constructor(...args) {
        if (args[0] !== kMeasureSecret) {
          const err = new TypeError('Illegal constructor');
          err.code = 'ERR_ILLEGAL_CONSTRUCTOR';
          throw err;
        }
        defineEntryFields(this, args[1], 'measure', args[2], args[3]);
        this.detail = args[4];
      }
      toJSON() {
        return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration, detail: this.detail };
      }
    }
    Object.setPrototypeOf(PerformanceMeasure.prototype, PerfEntryBase.prototype);
    globalThis.PerformanceMeasure = PerformanceMeasure;
    if (typeof globalThis.EventTarget === 'function' && perfProto && !(perf instanceof globalThis.EventTarget)) {
      try { Object.setPrototypeOf(perfProto, globalThis.EventTarget.prototype); } catch {}
      try {
        const perfEt = new globalThis.EventTarget();
        perf.addEventListener = function addEventListener(type, listener, options) {
          return perfEt.addEventListener(type, listener, options);
        };
        perf.removeEventListener = function removeEventListener(type, listener, options) {
          return perfEt.removeEventListener(type, listener, options);
        };
        perf.dispatchEvent = function dispatchEvent(ev) {
          return perfEt.dispatchEvent(ev);
        };
      } catch {}
    }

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
    Object.defineProperty(perfProto, 'onresourcetimingbufferfull', {
      get() { return resourceTimingBufferFullHandler; },
      set(fn) { resourceTimingBufferFullHandler = typeof fn === 'function' ? fn : null; },
      configurable: true,
      enumerable: true,
    });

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
      let rawDetail = options && 'detail' in options && options.detail !== undefined ? options.detail : null;
      if (rawDetail !== null && (typeof rawDetail === 'object' || typeof rawDetail === 'function' || typeof rawDetail === 'symbol') && typeof globalThis.structuredClone === 'function') {
        rawDetail = globalThis.structuredClone(rawDetail);
      }
      const entry = {
        name: String(name),
        entryType: 'mark',
        startTime,
        duration: 0,
        detail: rawDetail,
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
      const entry = new PerformanceMeasure(kMeasureSecret, name, startTime, endTime - startTime, detail);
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
        if (new.target) throw new TypeError('runMain is not a constructor');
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
        const utilMod = builtins['node:util'] || builtins.util;
        const isProxyFn = utilMod && utilMod.types && typeof utilMod.types.isProxy === 'function' ? utilMod.types.isProxy : null;
        if (!Array.isArray(groups) || (isProxyFn && isProxyFn(groups))) {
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
      get [Symbol.toStringTag]() { return 'TextDecoder'; }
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
    const { normalizeString, validatePathString, formatPathObj, isPosixSep, isWinSep, isWinDeviceRoot, matchesGlobImpl } = helpers;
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
      : (builtins.crypto.__home_plain_hash || builtins.crypto.createHash)(alg));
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

  // ---- Lazy Wave F663: Section 3 node:util extensions ----
  let _utilExtDone = false;
  out.initUtilExt = function initUtilExt() {
    if (_utilExtDone || !builtins.util) return;
    _utilExtDone = true;
    const util = builtins.util;
    const lazyUtilKeys = ['debuglog', 'debug', 'parseEnv', 'getSystemErrorMap', 'getSystemErrorName', 'getSystemErrorMessage', 'diff', 'toUSVString'];
    for (const k of lazyUtilKeys) {
      if (util[k] && util[k].__home_lazy) delete util[k];
      if (builtins['node:util'] && builtins['node:util'] !== util) {
        if (builtins['node:util'][k] && builtins['node:util'][k].__home_lazy) delete builtins['node:util'][k];
      }
    }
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
        const out = {};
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
            if (closed) {
              val = buf;
              while (i < len && text[i] !== '\n') i++;
            } else {
              const endLine = nlIdx === -1 ? len : nlIdx;
              let raw = text.slice(start - 1, endLine);
              const hashIdx = raw.indexOf('#');
              if (hashIdx !== -1) raw = raw.slice(0, hashIdx);
              val = raw.trim();
              i = endLine;
            }
          } else {
            const endLine = nlIdx === -1 ? len : nlIdx;
            let raw = text.slice(i, endLine);
            const hashIdx = raw.indexOf('#');
            if (hashIdx !== -1) raw = raw.slice(0, hashIdx);
            val = raw.trim();
            i = endLine;
          }
          if (key) Object.defineProperty(out, key, { value: val, enumerable: true, writable: true, configurable: true });
        }
        return out;
      };
    }

    // Wrap util.inherits with Node.js exact ERR_INVALID_ARG_TYPE messages in compat mode


    const isLinuxSysErr = Boolean(globalThis.process && globalThis.process.platform === 'linux');
    const SYS_ERRS = new Map(isLinuxSysErr ? [
      [-1, ['EPERM', 'operation not permitted']],
      [-2, ['ENOENT', 'no such file or directory']],
      [-3, ['ESRCH', 'no such process']],
      [-4, ['EINTR', 'interrupted system call']],
      [-5, ['EIO', 'i/o error']],
      [-6, ['ENXIO', 'no such device or address']],
      [-7, ['E2BIG', 'argument list too long']],
      [-9, ['EBADF', 'bad file descriptor']],
      [-11, ['EAGAIN', 'resource temporarily unavailable']],
      [-12, ['ENOMEM', 'not enough memory']],
      [-13, ['EACCES', 'permission denied']],
      [-14, ['EFAULT', 'bad address in system call argument']],
      [-16, ['EBUSY', 'resource busy or locked']],
      [-17, ['EEXIST', 'file already exists']],
      [-18, ['EXDEV', 'cross-device link not permitted']],
      [-19, ['ENODEV', 'no such device']],
      [-20, ['ENOTDIR', 'not a directory']],
      [-21, ['EISDIR', 'illegal operation on a directory']],
      [-22, ['EINVAL', 'invalid argument']],
      [-23, ['ENFILE', 'file table overflow']],
      [-24, ['EMFILE', 'too many open files']],
      [-25, ['ENOTTY', 'inappropriate ioctl for device']],
      [-27, ['EFBIG', 'file too large']],
      [-28, ['ENOSPC', 'no space left on device']],
      [-29, ['ESPIPE', 'invalid seek']],
      [-30, ['EROFS', 'read-only file system']],
      [-31, ['EMLINK', 'too many links']],
      [-32, ['EPIPE', 'broken pipe']],
      [-33, ['EDOM', 'math argument out of domain of func']],
      [-34, ['ERANGE', 'result too large']],
      [-36, ['ENAMETOOLONG', 'name too long']],
      [-38, ['ENOSYS', 'function not implemented']],
      [-39, ['ENOTEMPTY', 'directory not empty']],
      [-40, ['ELOOP', 'too many symbolic links encountered']],
      [-84, ['EILSEQ', 'illegal byte sequence']],
      [-88, ['ENOTSOCK', 'socket operation on non-socket']],
      [-89, ['EDESTADDRREQ', 'destination address required']],
      [-90, ['EMSGSIZE', 'message too long']],
      [-91, ['EPROTOTYPE', 'protocol wrong type for socket']],
      [-92, ['ENOPROTOOPT', 'protocol not available']],
      [-93, ['EPROTONOSUPPORT', 'protocol not supported']],
      [-95, ['ENOTSUP', 'operation not supported on socket']],
      [-97, ['EAFNOSUPPORT', 'address family not supported']],
      [-98, ['EADDRINUSE', 'address already in use']],
      [-99, ['EADDRNOTAVAIL', 'address not available']],
      [-100, ['ENETDOWN', 'network is down']],
      [-101, ['ENETUNREACH', 'network is unreachable']],
      [-103, ['ECONNABORTED', 'software caused connection abort']],
      [-104, ['ECONNRESET', 'connection reset by peer']],
      [-105, ['ENOBUFS', 'no buffer space available']],
      [-106, ['EISCONN', 'socket is already connected']],
      [-107, ['ENOTCONN', 'socket is not connected']],
      [-110, ['ETIMEDOUT', 'connection timed out']],
      [-111, ['ECONNREFUSED', 'connection refused']],
      [-112, ['EHOSTDOWN', 'host is down']],
      [-113, ['EHOSTUNREACH', 'host is unreachable']],
      [-114, ['EALREADY', 'connection already in progress']],
      [-115, ['EINPROGRESS', 'operation now in progress']],
      [-125, ['ECANCELED', 'operation canceled']],
      [-8, ['ENOEXEC', 'exec format error']],
      [-26, ['ETXTBSY', 'text file is busy']],
      [-108, ['ESHUTDOWN', 'cannot send after transport endpoint shutdown']],
      [-49, ['EUNATCH', 'protocol driver not attached']],
      [-61, ['ENODATA', 'no data available']],
      [-64, ['ENONET', 'machine is not on the network']],
      [-71, ['EPROTO', 'protocol error']],
      [-75, ['EOVERFLOW', 'value too large for defined data type']],
      [-84, ['EILSEQ', 'illegal byte sequence']],
      [-94, ['ESOCKTNOSUPPORT', 'socket type not supported']],
      [-121, ['EREMOTEIO', 'remote I/O error']],
      [-3000, ['EAI_ADDRFAMILY', 'address family not supported']],
      [-3001, ['EAI_AGAIN', 'temporary failure']],
      [-3002, ['EAI_BADFLAGS', 'bad ai_flags value']],
      [-3003, ['EAI_CANCELED', 'request canceled']],
      [-3004, ['EAI_FAIL', 'permanent failure']],
      [-3005, ['EAI_FAMILY', 'ai_family not supported']],
      [-3006, ['EAI_MEMORY', 'out of memory']],
      [-3007, ['EAI_NODATA', 'no address']],
      [-3008, ['EAI_NONAME', 'unknown node or service']],
      [-3009, ['EAI_OVERFLOW', 'argument buffer overflow']],
      [-3010, ['EAI_SERVICE', 'service not available for socket type']],
      [-3011, ['EAI_SOCKTYPE', 'socket type not supported']],
      [-3013, ['EAI_BADHINTS', 'invalid value for hints']],
      [-3014, ['EAI_PROTOCOL', 'resolved protocol is unknown']],
      [-4028, ['EFTYPE', 'inappropriate file type or format']],
      [-4080, ['ECHARSET', 'invalid Unicode character']],
      [-4094, ['UNKNOWN', 'unknown error']],
      [-4095, ['EOF', 'end of file']],
    ] : [
      [-1, ['EPERM', 'operation not permitted']],
      [-2, ['ENOENT', 'no such file or directory']],
      [-3, ['ESRCH', 'no such process']],
      [-4, ['EINTR', 'interrupted system call']],
      [-5, ['EIO', 'i/o error']],
      [-6, ['ENXIO', 'no such device or address']],
      [-7, ['E2BIG', 'argument list too long']],
      [-8, ['ENOEXEC', 'exec format error']],
      [-9, ['EBADF', 'bad file descriptor']],
      [-12, ['ENOMEM', 'not enough memory']],
      [-13, ['EACCES', 'permission denied']],
      [-14, ['EFAULT', 'bad address in system call argument']],
      [-16, ['EBUSY', 'resource busy or locked']],
      [-17, ['EEXIST', 'file already exists']],
      [-18, ['EXDEV', 'cross-device link not permitted']],
      [-19, ['ENODEV', 'no such device']],
      [-20, ['ENOTDIR', 'not a directory']],
      [-21, ['EISDIR', 'illegal operation on a directory']],
      [-22, ['EINVAL', 'invalid argument']],
      [-23, ['ENFILE', 'file table overflow']],
      [-24, ['EMFILE', 'too many open files']],
      [-25, ['ENOTTY', 'inappropriate ioctl for device']],
      [-26, ['ETXTBSY', 'text file is busy']],
      [-27, ['EFBIG', 'file too large']],
      [-28, ['ENOSPC', 'no space left on device']],
      [-29, ['ESPIPE', 'invalid seek']],
      [-30, ['EROFS', 'read-only file system']],
      [-31, ['EMLINK', 'too many links']],
      [-32, ['EPIPE', 'broken pipe']],
      [-34, ['ERANGE', 'result too large']],
      [-35, ['EAGAIN', 'resource temporarily unavailable']],
      [-37, ['EALREADY', 'connection already in progress']],
      [-38, ['ENOTSOCK', 'socket operation on non-socket']],
      [-39, ['EDESTADDRREQ', 'destination address required']],
      [-40, ['EMSGSIZE', 'message too long']],
      [-41, ['EPROTOTYPE', 'protocol wrong type for socket']],
      [-42, ['ENOPROTOOPT', 'protocol not available']],
      [-43, ['EPROTONOSUPPORT', 'protocol not supported']],
      [-44, ['ESOCKTNOSUPPORT', 'socket type not supported']],
      [-45, ['ENOTSUP', 'operation not supported on socket']],
      [-47, ['EAFNOSUPPORT', 'address family not supported']],
      [-48, ['EADDRINUSE', 'address already in use']],
      [-49, ['EADDRNOTAVAIL', 'address not available']],
      [-50, ['ENETDOWN', 'network is down']],
      [-51, ['ENETUNREACH', 'network is unreachable']],
      [-53, ['ECONNABORTED', 'software caused connection abort']],
      [-54, ['ECONNRESET', 'connection reset by peer']],
      [-55, ['ENOBUFS', 'no buffer space available']],
      [-56, ['EISCONN', 'socket is already connected']],
      [-57, ['ENOTCONN', 'socket is not connected']],
      [-58, ['ESHUTDOWN', 'cannot send after transport endpoint shutdown']],
      [-60, ['ETIMEDOUT', 'connection timed out']],
      [-61, ['ECONNREFUSED', 'connection refused']],
      [-62, ['ELOOP', 'too many symbolic links encountered']],
      [-63, ['ENAMETOOLONG', 'name too long']],
      [-64, ['EHOSTDOWN', 'host is down']],
      [-65, ['EHOSTUNREACH', 'host is unreachable']],
      [-66, ['ENOTEMPTY', 'directory not empty']],
      [-78, ['ENOSYS', 'function not implemented']],
      [-79, ['EFTYPE', 'inappropriate file type or format']],
      [-84, ['EOVERFLOW', 'value too large for defined data type']],
      [-89, ['ECANCELED', 'operation canceled']],
      [-92, ['EILSEQ', 'illegal byte sequence']],
      [-96, ['ENODATA', 'no data available']],
      [-100, ['EPROTO', 'protocol error']],
      [-3000, ['EAI_ADDRFAMILY', 'address family not supported']],
      [-3001, ['EAI_AGAIN', 'temporary failure']],
      [-3002, ['EAI_BADFLAGS', 'bad ai_flags value']],
      [-3003, ['EAI_CANCELED', 'request canceled']],
      [-3004, ['EAI_FAIL', 'permanent failure']],
      [-3005, ['EAI_FAMILY', 'ai_family not supported']],
      [-3006, ['EAI_MEMORY', 'out of memory']],
      [-3007, ['EAI_NODATA', 'no address']],
      [-3008, ['EAI_NONAME', 'unknown node or service']],
      [-3009, ['EAI_OVERFLOW', 'argument buffer overflow']],
      [-3010, ['EAI_SERVICE', 'service not available for socket type']],
      [-3011, ['EAI_SOCKTYPE', 'socket type not supported']],
      [-3013, ['EAI_BADHINTS', 'invalid value for hints']],
      [-3014, ['EAI_PROTOCOL', 'resolved protocol is unknown']],
      [-4023, ['EUNATCH', 'protocol driver not attached']],
      [-4030, ['EREMOTEIO', 'remote I/O error']],
      [-4056, ['ENONET', 'machine is not on the network']],
      [-4080, ['ECHARSET', 'invalid Unicode character']],
      [-4094, ['UNKNOWN', 'unknown error']],
      [-4095, ['EOF', 'end of file']],
    ]);
    if (typeof util.getSystemErrorMap !== 'function') {
      util.getSystemErrorMap = () => new Map(SYS_ERRS);
    }
    if (typeof util.getSystemErrorName !== 'function') {
      util.getSystemErrorName = (err) => {
        if (typeof err !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[0] : `Unknown system error ${err}`;
      };
    }
    if (typeof util.getSystemErrorMessage !== 'function') {
      util.getSystemErrorMessage = (err) => {
        if (typeof err !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "err" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(err) || err >= 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "err" is out of range. It must be a negative integer.', RangeError);
        }
        const entry = SYS_ERRS.get(err);
        return entry ? entry[1] : `Unknown system error ${err}`;
      };
    }
    if (typeof util.diff !== 'function') {
      util.diff = function diff(actual, expected) {
        const a = typeof actual === 'string' ? actual.split('') : (Array.isArray(actual) ? actual : null);
        const b = typeof expected === 'string' ? expected.split('') : (Array.isArray(expected) ? expected : null);
        if (!a || !b) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "actual" and "expected" arguments must be strings or arrays.', TypeError);
        }
        const m = a.length;
        const n = b.length;
        const dp = Array.from({ length: m + 1 }, () => new Int32Array(n + 1));
        for (let i = m - 1; i >= 0; i--) {
          for (let j = n - 1; j >= 0; j--) {
            dp[i][j] = a[i] === b[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
          }
        }
        const out = [];
        let i = 0;
        let j = 0;
        while (i < m && j < n) {
          if (a[i] === b[j]) { out.push([0, a[i]]); i++; j++; }
          else if (dp[i + 1][j] >= dp[i][j + 1]) { out.push([1, a[i++]]); }
          else { out.push([-1, b[j++]]); }
        }
        while (i < m) out.push([1, a[i++]]);
        while (j < n) out.push([-1, b[j++]]);
        return out;
      };
      if (builtins['node:util'] && builtins['node:util'] !== util) builtins['node:util'].diff = util.diff;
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

    if (builtins['node:util'] && builtins['node:util'] !== util) {
      for (const k of lazyUtilKeys) {
        if (k in util) builtins['node:util'][k] = util[k];
      }
    }
  };

  // ---- Lazy Wave F663: Section 13 Bun.file / Bun.write / Bun.Transpiler ----
  let _bunFileTranspilerDone = false;
  out.initBunFileTranspiler = function initBunFileTranspiler(origBunFile, origBunWrite, origTranspiler) {
    if (_bunFileTranspilerDone || !globalThis.Bun) return;
    _bunFileTranspilerDone = true;
    if (typeof origBunFile === 'function') globalThis.Bun.file = origBunFile;
    if (typeof origBunWrite === 'function') globalThis.Bun.write = origBunWrite;
    if (origTranspiler !== undefined) {
      Object.defineProperty(globalThis.Bun, 'Transpiler', { value: origTranspiler, writable: true, enumerable: true, configurable: true });
    } else {
      delete globalThis.Bun.Transpiler;
    }
  if (globalThis.Bun) {
    if (typeof globalThis.Bun.file === 'function') {
      const origBunFile = globalThis.Bun.file;
      function makeSlicedBlob(fileObj, start, end, type) {
        const sliced = {
          get size() {
            const total = fileObj.size || 0;
            const s = start < 0 ? Math.max(total + start, 0) : Math.min(start || 0, total);
            const e = end === undefined ? total : (end < 0 ? Math.max(total + end, 0) : Math.min(end, total));
            return Math.max(0, e - s);
          },
          type: type || fileObj.type || '',
          async bytes() {
            const all = await fileObj.bytes();
            return all.subarray(start, end);
          },
          async arrayBuffer() {
            const b = await this.bytes();
            return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
          },
          async text() {
            return new TextDecoder().decode(await this.bytes());
          },
          async json() {
            return JSON.parse(await this.text());
          },
          slice(s2, e2, t2) {
            const total = fileObj.size || 0;
            const baseS = start < 0 ? Math.max(total + start, 0) : Math.min(start || 0, total);
            const baseE = end === undefined ? total : (end < 0 ? Math.max(total + end, 0) : Math.min(end, total));
            const subLen = Math.max(0, baseE - baseS);
            const ns = baseS + (s2 < 0 ? Math.max(subLen + s2, 0) : Math.min(s2 || 0, subLen));
            const ne = e2 === undefined ? baseE : baseS + (e2 < 0 ? Math.max(subLen + e2, 0) : Math.min(e2, subLen));
            return makeSlicedBlob(fileObj, ns, ne, t2 || type);
          },
          stream() {
            const self = this;
            return new globalThis.ReadableStream({
              async start(c) {
                const b = await self.bytes();
                if (b.byteLength > 0) c.enqueue(b);
                c.close();
              },
            });
          },
        };
        if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
          Object.setPrototypeOf(sliced, globalThis.Blob.prototype);
        }
        return sliced;
      }
      function normalizeCompatFilePath(target) {
        if (typeof target === 'string') return target;
        if (target && typeof target === 'object') {
          if (typeof target.__homeFilePath === 'string') return target.__homeFilePath;
          if ((typeof URL === 'function' && target instanceof URL) ||
              (typeof target.href === 'string' && typeof target.protocol === 'string' && typeof target.pathname === 'string')) {
            if (target.protocol !== 'file:') {
              throw new TypeError('URL must be a non-empty "file:" path');
            }
            if (builtins.url && typeof builtins.url.fileURLToPath === 'function') {
              return builtins.url.fileURLToPath(target);
            }
            return decodeURIComponent(target.pathname);
          }
          if (ArrayBuffer.isView(target)) {
            return Buffer.from(target.buffer, target.byteOffset, target.byteLength).toString('utf8');
          }
          if (target instanceof ArrayBuffer) {
            return Buffer.from(target).toString('utf8');
          }
        }
        return String(target);
      }
      globalThis.Bun.file = function bunFileCompat(path, opts) {
        if (typeof path === 'number' && builtins.fs) {
          const fd = path;
          const fsApi = builtins.fs;
          const customType = (opts && typeof opts === 'object' && typeof opts.type === 'string') ? opts.type : 'application/octet-stream';
          const getFdStreamFactory = () => {
            if (typeof globalThis.__home_tool_create_fd_stream !== 'function' && builtins.net) {
              void builtins.net.Socket;
            }
            return typeof globalThis.__home_tool_create_fd_stream === 'function'
              ? globalThis.__home_tool_create_fd_stream
              : null;
          };
          const readAllFd = () => {
            const chunks = [];
            let total = 0;
            const bufSize = 16384;
            while (true) {
              const chunk = Buffer.alloc(bufSize);
              const n = fsApi.readSync(fd, chunk, 0, bufSize, null);
              if (!n || n <= 0) break;
              chunks.push(n === bufSize ? chunk : Buffer.from(chunk.subarray(0, n)));
              total += n;
            }
            const out = new Uint8Array(total);
            let off = 0;
            for (const c of chunks) { out.set(c, off); off += c.byteLength; }
            return out;
          };
          const readAllFdAsync = async () => {
            const createFdStream = getFdStreamFactory();
            if (!createFdStream) return readAllFd();
            const reader = createFdStream(fd).getReader();
            const chunks = [];
            let total = 0;
            try {
              while (true) {
                const { done, value } = await reader.read();
                if (done) break;
                if (value && value.byteLength > 0) {
                  chunks.push(value);
                  total += value.byteLength;
                }
              }
            } finally {
              reader.releaseLock();
            }
            const out = new Uint8Array(total);
            let off = 0;
            for (const c of chunks) { out.set(c, off); off += c.byteLength; }
            return out;
          };
          const fdFile = {
            get size() {
              try {
                const st = fsApi.fstatSync(fd);
                if (st && typeof st.isFile === 'function' && !st.isFile()) return Infinity;
                return Number(st.size) || 0;
              } catch { return 0; }
            },
            type: customType,
            name: undefined,
            async exists() {
              try { fsApi.fstatSync(fd); return true; } catch { return false; }
            },
            async bytes() { return readAllFdAsync(); },
            async arrayBuffer() {
              const b = await readAllFdAsync();
              return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
            },
            async text() {
              return Buffer.from(await readAllFdAsync()).toString('utf8');
            },
            async json() {
              return JSON.parse(await this.text());
            },
            slice(start = 0, end = undefined, type = '') {
              return makeSlicedBlob(fdFile, start, end, type);
            },
            stream() {
              const createFdStream = getFdStreamFactory();
              if (createFdStream) return createFdStream(fd);
              return new globalThis.ReadableStream({
                async start(c) {
                  const b = readAllFd();
                  if (b.byteLength > 0) c.enqueue(b);
                  c.close();
                },
              });
            },
            async stat() { return fsApi.fstatSync(fd); },
          };
          if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
            Object.setPrototypeOf(fdFile, globalThis.Blob.prototype);
          }
          return fdFile;
        }
        const normalizedPath = normalizeCompatFilePath(path);
        const f = origBunFile(normalizedPath, opts);
        if (f && typeof f === 'object') {
          if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype && !(f instanceof globalThis.Blob)) {
            const existingProto = Object.getPrototypeOf(f);
            if (!existingProto || existingProto === Object.prototype) {
              Object.setPrototypeOf(f, globalThis.Blob.prototype);
            } else {
              Object.setPrototypeOf(existingProto, globalThis.Blob.prototype);
            }
          }
          if (opts && typeof opts === 'object' && typeof opts.type === 'string') {
            try { Object.defineProperty(f, 'type', { value: opts.type, configurable: true, enumerable: false, writable: true }); } catch {}
          } else if (typeof f.type === 'string' && f.type.includes('; charset=')) {
            const normalized = f.type.replace('; charset=', ';charset=');
            try { Object.defineProperty(f, 'type', { value: normalized, configurable: true, enumerable: false, writable: true }); } catch {}
          }
          if (typeof f.slice !== 'function') {
            try {
              Object.defineProperty(f, 'slice', {
                value: function slice(start = 0, end = undefined, type = '') {
                  return makeSlicedBlob(f, start, end, type);
                },
                configurable: true, enumerable: false, writable: true,
              });
            } catch {}
          }
          if (typeof f.stream !== 'function') {
            try {
              Object.defineProperty(f, 'stream', {
                value: function streamFn() {
                  return new globalThis.ReadableStream({
                    async start(c) {
                      const b = await f.bytes();
                      if (b.byteLength > 0) c.enqueue(b);
                      c.close();
                    },
                  });
                },
                configurable: true, enumerable: false, writable: true,
              });
            } catch {}
          }
          if (typeof f.stat !== 'function' && builtins.fs) {
            try {
              Object.defineProperty(f, 'stat', {
                value: async () => builtins.fs.statSync(normalizedPath),
                configurable: true, enumerable: false, writable: true,
              });
            } catch {}
          }
          if (typeof f.unlink !== 'function' && builtins.fs) {
            const unlinkFn = async () => builtins.fs.unlinkSync(normalizedPath);
            try {
              Object.defineProperty(f, 'unlink', { value: unlinkFn, configurable: true, enumerable: false, writable: true });
              Object.defineProperty(f, 'delete', { value: unlinkFn, configurable: true, enumerable: false, writable: true });
            } catch {}
          }
        }
        return f;
      };
      if (typeof globalThis.Bun.write === 'function') {
        const origBunWrite = globalThis.Bun.write;
        globalThis.Bun.write = function bunWriteCompat(dest, data, opts) {
          if (dest && typeof dest === 'object' &&
              ((typeof URL === 'function' && dest instanceof URL) ||
               (typeof dest.href === 'string' && typeof dest.protocol === 'string' && typeof dest.pathname === 'string'))) {
            dest = normalizeCompatFilePath(dest);
          }
          return origBunWrite.call(this, dest, data, opts);
        };
      }
    }

    function makeCompatTranspiler(OrigTranspiler) {
      const kTransformEx = Symbol.for('home.internal.transpileEsm');
      const transformEx = OrigTranspiler && typeof OrigTranspiler[kTransformEx] === 'function'
        ? OrigTranspiler[kTransformEx]
        : null;
      if (transformEx) {
        try { delete OrigTranspiler[kTransformEx]; } catch {}
      }
      const kScanModule = Symbol.for('home.internal.scanModule');
      const scanModule = OrigTranspiler && OrigTranspiler[kScanModule];
      try { delete OrigTranspiler[kScanModule]; } catch {}
      const VALID_LOADERS = new Set(['js', 'jsx', 'ts', 'tsx']);
      function scanSource(name, ownLoader, code, loader) {
        let source = code;
        if (ArrayBuffer.isView(code)) source = Buffer.from(code.buffer, code.byteOffset, code.byteLength).toString('utf8');
        else if (code instanceof ArrayBuffer) source = Buffer.from(code).toString('utf8');
        else if (typeof code !== 'string') throw new TypeError(`Expected code to be a string or Uint8Array for '${name}'.`);
        const effective = loader === undefined ? ownLoader : loader;
        if (!VALID_LOADERS.has(effective)) throw new TypeError(`Unsupported Transpiler loader: ${String(effective)}`);
        return scanModule(source, effective === 'tsx' || effective === 'jsx');
      }
      return class Transpiler {
        constructor(options = {}) {
          if (options === null || typeof options !== 'object' || Array.isArray(options)) {
            throw new TypeError('Transpiler requires an options object');
          }
          const ldr = options.loader || 'ts';
          if (!VALID_LOADERS.has(ldr)) {
            throw new TypeError(`Unsupported Transpiler loader: ${String(ldr)}`);
          }
          this._loader = ldr;
          this._target = options.target || 'browser';
          this._trimUnusedImports = Boolean(options.trimUnusedImports);
          this._define = options.define && typeof options.define === 'object' ? Object.entries(options.define) : null;
          this._inner = new OrigTranspiler({ loader: 'ts' });
        }
        _filterUnusedImports(code, imports) {
          if (!this._trimUnusedImports || !Array.isArray(imports) || imports.length === 0) return imports;
          const src = typeof code === 'string' ? code : (code instanceof Uint8Array ? Buffer.from(code).toString('utf8') : String(code));
          const importRe = /^\s*import\s+(?:(type)\s+)?([\s\S]*?)\s+from\s+(['"])([^'"]+)\3\s*;?/gm;
          const usedPaths = new Set();
          const boundPaths = new Set();
          const stripped = src.replace(/^\s*import\s+(?:type\s+)?(?:[\s\S]*?\s+from\s+)?(['"])[^'"]+\1\s*;?/gm, '');
          const isIdentUsed = (ident) => {
            if (!ident) return false;
            const esc = ident.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
            return new RegExp(`(?<![A-Za-z0-9_$.])${esc}(?![A-Za-z0-9_$])`).test(stripped);
          };
          let m;
          while ((m = importRe.exec(src)) !== null) {
            const isTypeOnly = Boolean(m[1]);
            const clause = m[2].trim();
            const specPath = m[4];
            boundPaths.add(specPath);
            if (isTypeOnly) continue;
            const idents = [];
            const nsM = /\*\s+as\s+([A-Za-z_$][A-Za-z0-9_$]*)/.exec(clause);
            if (nsM) idents.push(nsM[1]);
            const braceM = /\{([\s\S]*?)\}/.exec(clause);
            if (braceM) {
              const parts = braceM[1].split(',');
              for (let pi = 0; pi < parts.length; pi++) {
                const seg = parts[pi].trim();
                if (!seg || /^type\s+/.test(seg)) continue;
                const asM = /\bas\s+([A-Za-z_$][A-Za-z0-9_$]*)$/.exec(seg);
                idents.push(asM ? asM[1] : seg);
              }
            }
            const beforeBrace = clause.replace(/\{[\s\S]*\}/, '').replace(/\*\s+as\s+[A-Za-z_$][A-Za-z0-9_$]*/, '').replace(/,/g, '').trim();
            if (beforeBrace && /^[A-Za-z_$][A-Za-z0-9_$]*$/.test(beforeBrace)) {
              idents.push(beforeBrace);
            }
            if (idents.some(isIdentUsed)) usedPaths.add(specPath);
          }
          // Bare side-effect imports (`import "./foo"`) are never in boundPaths, or explicitly kept
          const bareRe = /^\s*import\s+(['"])([^'"]+)\1\s*;?/gm;
          while ((m = bareRe.exec(src)) !== null) {
            usedPaths.add(m[2]);
          }
          return imports.filter((item) => {
            if (!item || item.kind !== 'import-statement') return true;
            if (!boundPaths.has(item.path)) return true;
            return usedPaths.has(item.path);
          });
        }
        transformSync(code, loader) {
          if (typeof code !== 'string') throw new TypeError('Transpiler source must be a string');
          const effectiveLoader = loader !== undefined ? loader : this._loader;
          if (!VALID_LOADERS.has(effectiveLoader)) {
            throw new TypeError(`Unsupported Transpiler loader: ${String(effectiveLoader)}`);
          }
          let input = code;
          if (this._define && this._define.length > 0) {
            for (let i = 0; i < this._define.length; i++) {
              const key = this._define[i][0];
              const val = this._define[i][1];
              const esc = key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
              input = input.replace(new RegExp(`(?<![A-Za-z0-9_$.])${esc}(?![A-Za-z0-9_$])`, 'g'), val);
            }
          }
          const isTsx = effectiveLoader === 'tsx' || effectiveLoader === 'jsx';
          if (transformEx) return transformEx(input, isTsx);
          return this._inner.transformSync(input, 'ts');
        }
        async transform(code, loader) {
          return this.transformSync(code, loader);
        }
        scanImports(code, loader) {
          return this._filterUnusedImports(code, scanSource('scanImports', this._loader, code, loader).imports);
        }
        scan(code, loader) {
          const { imports, exports } = scanSource('scan', this._loader, code, loader);
          // Bun leaves require() to scanImports.
          return { exports, imports: this._filterUnusedImports(code, imports.filter(item => item.kind !== 'require-call')) };
        }
      };
    }

    if (typeof globalThis.Bun.Transpiler === 'function') {
      globalThis.Bun.Transpiler = makeCompatTranspiler(globalThis.Bun.Transpiler);
    } else {
      let wrappedTranspiler;
      Object.defineProperty(globalThis.Bun, 'Transpiler', {
        configurable: true,
        enumerable: true,
        get() { return wrappedTranspiler; },
        set(orig) {
          wrappedTranspiler = typeof orig === 'function' ? makeCompatTranspiler(orig) : orig;
        },
      });
    }
  }

  };

  // ---- Lazy Wave F663: Section 16 Readable.from & Readable.prototype operators ----
  let _readableOpsDone = false;
  out.initReadableOps = function initReadableOps(Readable) {
    if (_readableOpsDone || !Readable) return;
    _readableOpsDone = true;
    const ops = ['map', 'filter', 'forEach', 'toArray', 'some', 'find', 'every', 'flatMap', 'drop', 'take', 'reduce', 'compose'];
    if (Readable.from && Readable.from.__home_lazy) delete Readable.from;
    for (const k of ops) {
      if (Readable.prototype[k] && Readable.prototype[k].__home_lazy) delete Readable.prototype[k];
    }
    if (Readable && typeof Readable.from !== 'function') {
      Readable.from = function from(iterable, opts) {
        const o = Object.assign({ objectMode: true }, opts || {});
        const iter = typeof iterable === 'string'
          ? [iterable][Symbol.iterator]()
          : (iterable && typeof iterable[Symbol.asyncIterator] === 'function'
              ? iterable[Symbol.asyncIterator]()
              : iterable[Symbol.iterator]());
        const isAsync = iterable && typeof iterable[Symbol.asyncIterator] === 'function';
        let reading = false;
        const r = new Readable({
          ...o,
          read() {
            if (reading) return;
            reading = true;
            const step = () => {
              if (r.destroyed) { reading = false; return; }
              try {
                const next = iter.next();
                if (isAsync || (next && typeof next.then === 'function')) {
                  next.then(({ done, value }) => {
                    reading = false;
                    if (done) r.push(null);
                    else if (r.push(value)) step();
                  }, (err) => { reading = false; r.destroy(err); });
                } else {
                  reading = false;
                  if (next.done) r.push(null);
                  else if (r.push(next.value)) step();
                }
              } catch (err) {
                reading = false;
                r.destroy(err);
              }
            };
            step();
          },
        });
        return r;
      };
    }

    if (Readable && Readable.prototype) {
      const RP = Readable.prototype;
      if (typeof RP[Symbol.asyncIterator] !== 'function') {
        RP[Symbol.asyncIterator] = async function*() {
          const q = [];
          let done = false;
          let err = null;
          let wake = null;
          const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
          this.on('data', (c) => { q.push(c); notify(); });
          this.on('end', () => { done = true; notify(); });
          this.on('close', () => { done = true; notify(); });
          this.on('error', (e) => { err = e; done = true; notify(); });
          while (true) {
            while (q.length > 0) yield q.shift();
            if (err) throw err;
            if (done) return;
            await new Promise((r) => { wake = r; });
          }
        };
      }
      if (typeof RP.map !== 'function') {
        RP.map = function map(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          const self = this;
          return Readable.from((async function*() {
            for await (const chunk of self) yield await fn(chunk);
          })());
        };
      }
      if (typeof RP.filter !== 'function') {
        RP.filter = function filter(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          const self = this;
          return Readable.from((async function*() {
            for await (const chunk of self) { if (await fn(chunk)) yield chunk; }
          })());
        };
      }
      if (typeof RP.flatMap !== 'function') {
        RP.flatMap = function flatMap(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          const self = this;
          return Readable.from((async function*() {
            for await (const chunk of self) {
              const inner = await fn(chunk);
              if (inner && typeof inner[Symbol.asyncIterator] === 'function') {
                for await (const x of inner) yield x;
              } else if (inner && typeof inner[Symbol.iterator] === 'function') {
                for (const x of inner) yield x;
              } else {
                yield inner;
              }
            }
          })());
        };
      }
      if (typeof RP.drop !== 'function') {
        RP.drop = function drop(limit) {
          const n = Number(limit);
          if (!Number.isInteger(n) || n < 0) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
          const self = this;
          return Readable.from((async function*() {
            let skipped = 0;
            for await (const chunk of self) {
              if (skipped < n) { skipped++; continue; }
              yield chunk;
            }
          })());
        };
      }
      if (typeof RP.take !== 'function') {
        RP.take = function take(limit) {
          const n = Number(limit);
          if (!Number.isInteger(n) || n < 0) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
          const self = this;
          return Readable.from((async function*() {
            let taken = 0;
            if (n === 0) return;
            for await (const chunk of self) {
              yield chunk;
              if (++taken >= n) break;
            }
          })());
        };
      }
      if (typeof RP.toArray !== 'function') {
        RP.toArray = async function toArray() {
          const arr = [];
          for await (const chunk of this) arr.push(chunk);
          return arr;
        };
      }
      if (typeof RP.forEach !== 'function') {
        RP.forEach = async function forEach(fn) {
          if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function.', TypeError);
          for await (const chunk of this) await fn(chunk);
        };
      }
      if (typeof RP.some !== 'function') {
        RP.some = async function some(fn) {
          for await (const chunk of this) { if (await fn(chunk)) return true; }
          return false;
        };
      }
      if (typeof RP.every !== 'function') {
        RP.every = async function every(fn) {
          for await (const chunk of this) { if (!(await fn(chunk))) return false; }
          return true;
        };
      }
      if (typeof RP.find !== 'function') {
        RP.find = async function find(fn) {
          for await (const chunk of this) { if (await fn(chunk)) return chunk; }
          return undefined;
        };
      }
      if (typeof RP.reduce !== 'function') {
        RP.reduce = async function reduce(fn, initial) {
          let hasAcc = arguments.length >= 2;
          let acc = initial;
          for await (const chunk of this) {
            if (!hasAcc) { acc = chunk; hasAcc = true; }
            else acc = await fn(acc, chunk);
          }
          if (!hasAcc) throw nodeErr('ERR_INVALID_STATE', 'Reduce of empty stream with no initial value', TypeError);
          return acc;
        };
      }
      if (typeof RP.compose !== 'function') {
        RP.compose = function compose(target, options) {
          if (target === undefined || target === null || (typeof target !== 'function' && typeof target !== 'object')) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream, Readable, Writable, or function.', TypeError);
          }
          if (options !== undefined && options !== null && typeof options !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
          }
          const sig = options && options.signal;
          if (sig !== undefined) {
            if (sig === null || typeof sig !== 'object' || typeof sig.aborted !== 'boolean' || typeof sig.addEventListener !== 'function') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
            }
          }
          const makeAbort = () => {
            const e = nodeErr('ABORT_ERR', 'The operation was aborted');
            e.name = 'AbortError';
            if (sig && sig.reason !== undefined) e.cause = sig.reason;
            return e;
          };
          let out;
          if (typeof target === 'function') {
            const self = this;
            const gen = (async function* () {
              if (sig && sig.aborted) throw makeAbort();
              const res = target(self, options ? { signal: sig } : undefined);
              if (res && typeof res[Symbol.asyncIterator] === 'function') {
                for await (const item of res) {
                  if (sig && sig.aborted) throw makeAbort();
                  yield item;
                }
              } else if (res && typeof res[Symbol.iterator] === 'function') {
                for (const item of res) {
                  if (sig && sig.aborted) throw makeAbort();
                  yield item;
                }
              }
            })();
            out = Readable.from(gen, sig ? { signal: sig } : undefined);
          } else {
            if (typeof target.write !== 'function') {
              throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'stream\' must be writable.', TypeError);
            }
            out = this.pipe(target);
          }
          if (sig) {
            const onAbort = () => {
              const err = makeAbort();
              if (typeof out.destroy === 'function' && !out.destroyed) out.destroy(err);
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy(err);
            };
            if (sig.aborted) onAbort();
            else sig.addEventListener('abort', onAbort, { once: true });
          }
          return out;
        };
      }
    }

  };

  // ---- Lazy Wave F663: Section 20a makeReadableAsyncIterator ----
  out.makeReadableAsyncIterator = function makeReadableAsyncIteratorEntry(readable, options) {
    const stream = builtins.stream;
    const Readable = stream && stream.Readable;
    function makeReadableAsyncIterator(readable, options) {
      const destroyOnReturn = !options || options.destroyOnReturn !== false;
      const useReadPull = readable instanceof Readable && readable.read === Readable.prototype.read && readable._fd === undefined && readable.session === undefined;
      if (useReadPull) {
        let ended = Boolean(readable.readableEnded);
        let closed = Boolean(readable.closed);
        let err = readable.errored || null;
        let prematureThrown = false;
        const waiters = [];
        let cleaned = false;
        const notify = () => { while (waiters.length > 0) waiters.shift()(); };
        const onReadable = () => notify();
        const onEnd = () => { ended = true; notify(); };
        const onError = (e) => { if (err === null) err = e; closed = true; notify(); };
        const onClose = () => { closed = true; notify(); };
        const cleanup = () => {
          if (cleaned) return;
          cleaned = true;
          readable.removeListener('readable', onReadable);
          readable.removeListener('end', onEnd);
          readable.removeListener('error', onError);
          readable.removeListener('close', onClose);
          if (readable.destroyed && !readable.closed && readable.errored) {
            readable.once('error', () => {});
          }
        };
        if (!ended && !closed) {
          readable.on('readable', onReadable);
          readable.once('end', onEnd);
          readable.once('error', onError);
          readable.once('close', onClose);
        } else {
          cleaned = true;
        }
        let nextTail = Promise.resolve();
        let inFlight = 0;
        let errConsumed = false;
        const nextPull = async () => {
          while (true) {
            if (errConsumed) {
              cleanup();
              return { value: undefined, done: true };
            }
            if (err !== null || readable.errored) {
              const e = err || readable.errored;
              err = null;
              errConsumed = true;
              cleanup();
              throw e;
            }
            const value = readable.read();
            if (value !== null) {
              return { value, done: false };
            }
            if (err !== null || readable.errored) {
              const e = err || readable.errored;
              err = null;
              errConsumed = true;
              cleanup();
              throw e;
            }
            if (ended || readable.readableEnded) {
              cleanup();
              return { value: undefined, done: true };
            }
            if (closed || readable.closed) {
              cleanup();
              if (!prematureThrown) {
                prematureThrown = true;
                throw nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close');
              }
              return { value: undefined, done: true };
            }
            await new Promise((r) => { waiters.push(r); });
          }
        };
        return {
          stream: readable,
          next() {
            const p = inFlight === 0 ? nextPull() : nextTail.then(nextPull);
            inFlight++;
            nextTail = p.then(() => { inFlight--; }, () => { inFlight--; });
            return p;
          },
          async return(value) {
            cleanup();
            if (destroyOnReturn && !readable.destroyed) {
              if (typeof readable.destroy === 'function') {
                if (readable._deferDestroyOnReturn) {
                  queueMicrotask(() => {
                    if (!readable.destroyed) readable.destroy();
                  });
                } else {
                  readable.destroy();
                }
              } else if (typeof readable.close === 'function') {
                readable.close();
              }
            }
            return { value, done: true };
          },
          async throw(e) {
            cleanup();
            if (destroyOnReturn && !readable.destroyed) {
              if (typeof readable.destroy === 'function') readable.destroy(e);
              else if (typeof readable.close === 'function') readable.close();
            }
            throw e;
          },
          [Symbol.asyncIterator]() { return this; },
        };
      }
      const chunks = [];
      let ended = Boolean(readable.readableEnded);
      let closed = Boolean(readable.closed);
      let err = readable.errored || null;
      let prematureThrown = false;
      const waiters = [];
      let cleaned = false;
      const notify = () => { while (waiters.length > 0) waiters.shift()(); };
      const onData = (chunk) => {
        chunks.push(chunk);
        if (chunks.length >= 16 && typeof readable.pause === 'function') readable.pause();
        queueMicrotask(notify);
      };
      const onEnd = () => { ended = true; notify(); };
      const onError = (e) => { if (err === null) err = e; closed = true; notify(); };
      const onClose = () => { closed = true; notify(); };
      const cleanup = () => {
        if (cleaned) return;
        cleaned = true;
        readable.removeListener('data', onData);
        readable.removeListener('end', onEnd);
        readable.removeListener('error', onError);
        readable.removeListener('close', onClose);
        if (readable.destroyed && !readable.closed && readable.errored) {
          readable.once('error', () => {});
        }
      };
      if (!ended && !closed) {
        readable.on('data', onData);
        readable.once('end', onEnd);
        readable.once('error', onError);
        readable.once('close', onClose);
      } else {
        cleaned = true;
      }

      const destroyOrCloseV1 = (errArg) => {
        if (readable.destroyed) return;
        const baseDestroy = stream.Stream && stream.Stream.prototype ? stream.Stream.prototype.destroy : null;
        const hasOwnDestroy = typeof readable.destroy === 'function' && readable.destroy !== baseDestroy;
        if (hasOwnDestroy) {
          if (errArg !== undefined) readable.destroy(errArg);
          else readable.destroy();
        } else if (typeof readable.close === 'function') {
          readable.close();
        } else if (typeof readable.destroy === 'function') {
          if (errArg !== undefined) readable.destroy(errArg);
          else readable.destroy();
        }
      };
      let nextDataTail = Promise.resolve();
      let dataErrConsumed = false;
      const nextData = async () => {
        while (true) {
          if (dataErrConsumed) {
            cleanup();
            return { value: undefined, done: true };
          }
          if (err !== null) {
            const e = err;
            err = null;
            dataErrConsumed = true;
            cleanup();
            destroyOrCloseV1();
            throw e;
          }
          if (chunks.length > 0) {
            const value = chunks.shift();
            if (chunks.length < 8 && !ended && !closed && typeof readable.resume === 'function' && readable.isPaused && readable.isPaused()) {
              readable.resume();
            }
            return { value, done: false };
          }
          if (ended || readable.readableEnded) {
            cleanup();
            destroyOrCloseV1();
            return { value: undefined, done: true };
          }
          if (closed || readable.closed) {
            cleanup();
            if (!prematureThrown) {
              prematureThrown = true;
              throw nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close');
            }
            return { value: undefined, done: true };
          }
          await new Promise((r) => { waiters.push(r); });
        }
      };
      return {
        stream: readable,
        next() {
          const p = nextDataTail.then(nextData);
          nextDataTail = p.then(() => {}, () => {});
          return p;
        },
        async return(value) {
          cleanup();
          if (destroyOnReturn) destroyOrCloseV1();
          return { value, done: true };
        },
        async throw(e) {
          cleanup();
          if (destroyOnReturn) destroyOrCloseV1(e);
          throw e;
        },
        [Symbol.asyncIterator]() { return this; },
      };
    }

    return makeReadableAsyncIterator(readable, options);
  };

  // ---- Lazy Wave F663: Section 23d ShadowRealm ----
  let _shadowRealmDone = false;
  out.initShadowRealm = function initShadowRealm(NativeShadowRealm, origEvaluate, origImportValue) {
    if (_shadowRealmDone || typeof NativeShadowRealm !== 'function') return;
    _shadowRealmDone = true;
    if (typeof origEvaluate === 'function') NativeShadowRealm.prototype.evaluate = origEvaluate;
    if (typeof origImportValue === 'function') NativeShadowRealm.prototype.importValue = origImportValue;
    delete globalThis.__home_shadow_realm_patched;
    if (typeof globalThis.ShadowRealm === 'function' && !globalThis.__home_shadow_realm_patched) {
      globalThis.__home_shadow_realm_patched = true;
      const NativeShadowRealm = globalThis.ShadowRealm;
      const origSrEvaluate = NativeShadowRealm.prototype.evaluate;
      const srBridges = new WeakMap();
      const srBootstrapCode = `(function() {
        'use strict';
        const desc = Object.getOwnPropertyDescriptor(Error.prototype, 'stack');
        if (desc && typeof desc.get === 'function' && desc.configurable) {
          const origGet = desc.get;
          const origSet = desc.set;
          const customStacks = new WeakMap();
          let inPrepare = false;
          const parseLine = (line) => {
            const trimmed = line.trim();
            if (!trimmed) return null;
            const atIdx = trimmed.indexOf('@');
            if (atIdx !== -1) {
              const fn = trimmed.slice(0, atIdx);
              const loc = trimmed.slice(atIdx + 1);
              let file = loc, ln = 0, col = 0;
              const m = /^(.*):(\\d+):(\\d+)$/.exec(loc);
              if (m) { file = m[1] || '<anonymous>'; ln = Number(m[2]); col = Number(m[3]); }
              return { fn: (fn === 'global code' || fn === 'eval code') ? '' : fn, file: file || '<anonymous>', ln, col };
            }
            const v8m = /^at\\s+(?:([^\\s(]+)\\s+\\()?(.*?)(?::(\\d+):(\\d+))?\\)?$/.exec(trimmed);
            if (v8m) {
              if (!v8m[1] && v8m[2] && v8m[2].indexOf('/') === -1 && v8m[2].indexOf(':') === -1 && v8m[2].indexOf('.') === -1 && v8m[2][0] !== '<') {
                return { fn: v8m[2], file: '<anonymous>', ln: 0, col: 0 };
              }
              return { fn: v8m[1] || '', file: v8m[2] || '<anonymous>', ln: Number(v8m[3] || 0), col: Number(v8m[4] || 0) };
            }
            if (/^[A-Za-z_$][\\w$ .]*$/.test(trimmed)) {
              const fn = (trimmed === 'global code' || trimmed === 'eval code') ? '' : trimmed;
              return { fn, file: '<anonymous>', ln: 0, col: 0 };
            }
            return null;
          };
          const makeSite = (p) => ({
            getFunctionName() { return p.fn || null; },
            getFileName() { return p.file; },
            getLineNumber() { return p.ln; },
            getColumnNumber() { return p.col; },
            toString() {
              const loc = p.ln ? (p.file + ':' + p.ln + ':' + p.col) : p.file;
              return p.fn ? (p.fn + ' (' + loc + ')') : loc;
            },
          });
          Object.defineProperty(Error.prototype, 'stack', {
            configurable: true,
            enumerable: false,
            get() {
              if (this && typeof this === 'object' && customStacks.has(this)) {
                return customStacks.get(this);
              }
              const raw = origGet.call(this);
              if (typeof raw !== 'string') return raw;
              const rawLines = raw.split('\\n');
              const sites = [];
              const formatted = [];
              const errName = (this && this.name) ? String(this.name) : 'Error';
              const firstLine = rawLines.length > 0 ? rawLines[0] : '';
              const firstIsHeader = firstLine === errName || firstLine.startsWith(errName + ':') || /^[A-Za-z_$][\\w$]*Error(?::|$)/.test(firstLine);
              const startIdx = firstIsHeader ? 1 : 0;
              for (let i = startIdx; i < rawLines.length; i++) {
                const p = parseLine(rawLines[i]);
                if (p) {
                  const cs = makeSite(p);
                  sites.push(cs);
                  formatted.push('    at ' + cs.toString());
                } else if (rawLines[i]) {
                  formatted.push(rawLines[i]);
                }
              }
              if (!inPrepare && typeof Error.prepareStackTrace === 'function') {
                inPrepare = true;
                try {
                  return Error.prepareStackTrace(this, sites);
                } finally {
                  inPrepare = false;
                }
              }
              const name = (this && this.name) ? String(this.name) : 'Error';
              const msg = (this && this.message) ? String(this.message) : '';
              const header = msg ? (name + ': ' + msg) : name;
              return formatted.length > 0 ? (header + '\\n' + formatted.join('\\n')) : header;
            },
            set(v) {
              if (this && typeof this === 'object') customStacks.set(this, v);
              if (typeof origSet === 'function') { try { origSet.call(this, v); } catch {} }
            },
          });
        }
        const mods = Object.create(null);
        const getFromMod = (m, key) => {
          if (Object.prototype.hasOwnProperty.call(m.getters, key)) return m.getters[key]();
          if (Object.prototype.hasOwnProperty.call(m.vals, key)) return m.vals[key];
          throw new TypeError('The requested module does not provide an export named ' + key);
        };
        const makeNs = (m) => {
          const ns = Object.create(null);
          const keys = new Set(Object.keys(m.vals).concat(Object.keys(m.getters)));
          for (const k of keys) {
            Object.defineProperty(ns, k, { enumerable: true, get() { return getFromMod(m, k); } });
          }
          Object.defineProperty(ns, Symbol.toStringTag, { value: 'Module' });
          return ns;
        };
        return function srBridge(op, id, arg1, arg2) {
          if (op === 'has') return Object.prototype.hasOwnProperty.call(mods, id);
          if (op === 'eval') {
            const meta = JSON.parse(arg2);
            const vals = Object.create(null);
            const getters = Object.create(null);
            const modRec = { vals, getters };
            mods[id] = modRec;
            const impScope = Object.create(null);
            const prologue = [];
            for (let i = 0; i < meta.imports.length; i++) {
              const imp = meta.imports[i];
              const depRec = mods[imp.resolved];
              if (!depRec) throw new TypeError('Missing linked dependency: ' + imp.specifier);
              for (let j = 0; j < imp.bindings.length; j++) {
                const b = imp.bindings[j];
                if (b.isNamespace) {
                  impScope[b.local] = makeNs(depRec);
                  prologue.push('const ' + b.local + ' = __srImp[' + JSON.stringify(b.local) + '];');
                } else {
                  const getterKey = '__g_' + i + '_' + j;
                  impScope[getterKey] = () => getFromMod(depRec, b.imported);
                  prologue.push('const ' + b.local + ' = __srImp[' + JSON.stringify(getterKey) + ']();');
                }
              }
            }
            const importMeta = { url: meta.url || '' };
            const dynImport = () => Promise.reject(new TypeError('Dynamic import is not supported in ShadowRealm'));
            const fn = new Function('__srImp', '__vmImportMeta', '__vmDynamicImport', '__vmExports', '__vmExportGetters', prologue.join('\\n') + '\\n' + arg1);
            try {
              fn(impScope, importMeta, dynImport, vals, getters);
            } catch (err) {
              delete mods[id];
              throw err;
            }
            for (let i = 0; i < meta.reExports.length; i++) {
              const re = meta.reExports[i];
              const depRec = mods[re.resolved];
              if (!depRec) continue;
              if (re.all) {
                if (re.alias) {
                  const ns = makeNs(depRec);
                  getters[re.alias] = () => ns;
                } else {
                  const depKeys = new Set(Object.keys(depRec.vals).concat(Object.keys(depRec.getters)));
                  for (const k of depKeys) {
                    if (k === 'default') continue;
                    if (!Object.prototype.hasOwnProperty.call(getters, k) && !Object.prototype.hasOwnProperty.call(vals, k)) {
                      getters[k] = () => getFromMod(depRec, k);
                    }
                  }
                }
              } else if (Array.isArray(re.names)) {
                for (let j = 0; j < re.names.length; j++) {
                  const pair = re.names[j];
                  getters[pair.exported] = () => getFromMod(depRec, pair.imported);
                }
              }
            }
            return true;
          }
          if (op === 'get') {
            const m = mods[id];
            if (!m) throw new TypeError('Module not evaluated: ' + id);
            return getFromMod(m, arg1);
          }
          return undefined;
        };
      })()`;

      const ensureShadowRealmBridge = (realm) => {
        let bridge = srBridges.get(realm);
        if (!bridge) {
          bridge = origSrEvaluate.call(realm, srBootstrapCode);
          srBridges.set(realm, bridge);
        }
        return bridge;
      };

      const resolveShadowRealmPath = (spec, referrerDir) => {
        const s = String(spec);
        const urlMod = builtins.url || builtins['node:url'];
        const pathMod = builtins.path || builtins['node:path'];
        const fsMod = builtins.fs || builtins['node:fs'];
        let candidate = null;
        if (s.startsWith('file:')) {
          try {
            candidate = urlMod && typeof urlMod.fileURLToPath === 'function' ? urlMod.fileURLToPath(s) : null;
          } catch {
            throw new TypeError(`Cannot resolve module '${s}'`);
          }
        } else if (s.startsWith('./') || s.startsWith('../') || s.startsWith('/')) {
          const baseDir = referrerDir || (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '.');
          candidate = pathMod ? pathMod.resolve(baseDir, s) : s;
        } else {
          throw new TypeError(`Cannot find module '${s}'`);
        }
        if (!candidate || !fsMod || !fsMod.existsSync(candidate)) {
          throw new TypeError(`Cannot find module '${s}'`);
        }
        return candidate;
      };

      const loadModuleIntoShadowRealm = (bridge, filePath, stack) => {
        if (bridge('has', filePath)) return;
        if (stack.has(filePath)) return;
        stack.add(filePath);
        const fsMod = builtins.fs || builtins['node:fs'];
        const pathMod = builtins.path || builtins['node:path'];
        const urlMod = builtins.url || builtins['node:url'];
        let code;
        try {
          code = fsMod.readFileSync(filePath, 'utf8');
        } catch {
          throw new TypeError(`Cannot read module '${filePath}'`);
        }
        const parsed = builtins.vm._parseEsmSource(code);
        const dir = pathMod ? pathMod.dirname(filePath) : '.';
        const resolvedImports = [];
        for (let i = 0; i < parsed.imports.length; i++) {
          const imp = parsed.imports[i];
          const depPath = resolveShadowRealmPath(imp.specifier, dir);
          loadModuleIntoShadowRealm(bridge, depPath, stack);
          resolvedImports.push({ specifier: imp.specifier, resolved: depPath, bindings: imp.bindings });
        }
        const resolvedReExports = [];
        for (let i = 0; i < parsed.reExports.length; i++) {
          const re = parsed.reExports[i];
          const depPath = resolveShadowRealmPath(re.specifier, dir);
          loadModuleIntoShadowRealm(bridge, depPath, stack);
          resolvedReExports.push({ specifier: re.specifier, resolved: depPath, all: re.all, alias: re.alias, names: re.names });
        }
        const fileUrl = urlMod && typeof urlMod.pathToFileURL === 'function' ? urlMod.pathToFileURL(filePath).href : `file://${filePath}`;
        bridge('eval', filePath, parsed.transformedBody, JSON.stringify({
          url: fileUrl,
          imports: resolvedImports,
          reExports: resolvedReExports,
        }));
      };

      NativeShadowRealm.prototype.importValue = function importValue(specifier, exportName) {
        return Promise.resolve().then(() => {
          if (!(this instanceof NativeShadowRealm)) {
            throw new TypeError('ShadowRealm.prototype.importValue requires that |this| be a ShadowRealm object');
          }
          if (typeof exportName !== 'string') {
            throw new TypeError('The "exportName" argument must be of type string');
          }
          const bridge = ensureShadowRealmBridge(this);
          const resolvedPath = resolveShadowRealmPath(specifier, null);
          loadModuleIntoShadowRealm(bridge, resolvedPath, new Set());
          return bridge('get', resolvedPath, exportName);
        });
      };

      NativeShadowRealm.prototype.evaluate = function evaluate(sourceText) {
        if (this instanceof NativeShadowRealm) {
          try { ensureShadowRealmBridge(this); } catch {}
        }
        return origSrEvaluate.call(this, sourceText);
      };
    }

  };

  // ---- Lazy Wave F663: Section 29 POSIX constants ----
  let _posixConstsDone = false;
  out.initPosixConstants = function initPosixConstants(origOsConsts, origLegacyConsts, realLazyHooks) {
    if (_posixConstsDone) return;
    _posixConstsDone = true;
    if (origOsConsts && !Object.isFrozen(origOsConsts)) {
      const dlDesc = Object.getOwnPropertyDescriptor(origOsConsts, 'dlopen');
      if (dlDesc && dlDesc.get) { try { delete origOsConsts.dlopen; } catch {} }
    }
    if (origLegacyConsts !== undefined) {
      Object.defineProperty(builtins, 'constants', { value: origLegacyConsts, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(builtins, 'node:constants', { value: origLegacyConsts, writable: true, enumerable: true, configurable: true });
    }
    const lazyHooks = realLazyHooks && typeof realLazyHooks.onFsExt === 'function'
      ? realLazyHooks
      : { onFsExt(fn) { try { fn(builtins); } catch {} } };
  {
    const isDarwin = globalThis.process && globalThis.process.platform === 'darwin';
    const posixErrnos = isDarwin ? {
      E2BIG: 7, EACCES: 13, EADDRINUSE: 48, EADDRNOTAVAIL: 49, EAFNOSUPPORT: 47, EAGAIN: 35,
      EALREADY: 37, EBADF: 9, EBADMSG: 94, EBUSY: 16, ECANCELED: 89, ECHILD: 10, ECONNABORTED: 53,
      ECONNREFUSED: 61, ECONNRESET: 54, EDEADLK: 11, EDESTADDRREQ: 39, EDOM: 33, EDQUOT: 69,
      EEXIST: 17, EFAULT: 14, EFBIG: 27, EHOSTUNREACH: 65, EIDRM: 90, EILSEQ: 92, EINPROGRESS: 36,
      EINTR: 4, EINVAL: 22, EIO: 5, EISCONN: 56, EISDIR: 21, ELOOP: 62, EMFILE: 24, EMLINK: 31,
      EMSGSIZE: 40, EMULTIHOP: 95, ENAMETOOLONG: 63, ENETDOWN: 50, ENETRESET: 52, ENETUNREACH: 51,
      ENFILE: 23, ENOBUFS: 55, ENODATA: 96, ENODEV: 19, ENOENT: 2, ENOEXEC: 8, ENOLCK: 77,
      ENOLINK: 97, ENOMEM: 12, ENOMSG: 91, ENOPROTOOPT: 42, ENOSPC: 28, ENOSR: 98, ENOSTR: 99,
      ENOSYS: 78, ENOTCONN: 57, ENOTDIR: 20, ENOTEMPTY: 66, ENOTSOCK: 38, ENOTSUP: 45, ENOTTY: 25,
      ENXIO: 6, EOPNOTSUPP: 102, EOVERFLOW: 84, EPERM: 1, EPIPE: 32, EPROTO: 100, EPROTONOSUPPORT: 43,
      EPROTOTYPE: 41, ERANGE: 34, EROFS: 30, ESPIPE: 29, ESRCH: 3, ESTALE: 70, ETIME: 101,
      ETIMEDOUT: 60, ETXTBSY: 26, EWOULDBLOCK: 35, EXDEV: 18,
    } : {
      E2BIG: 7, EACCES: 13, EADDRINUSE: 98, EADDRNOTAVAIL: 99, EAFNOSUPPORT: 97, EAGAIN: 11,
      EALREADY: 114, EBADF: 9, EBADMSG: 74, EBUSY: 16, ECANCELED: 125, ECHILD: 10, ECONNABORTED: 103,
      ECONNREFUSED: 111, ECONNRESET: 104, EDEADLK: 35, EDESTADDRREQ: 89, EDOM: 33, EDQUOT: 122,
      EEXIST: 17, EFAULT: 14, EFBIG: 27, EHOSTUNREACH: 113, EIDRM: 43, EILSEQ: 84, EINPROGRESS: 115,
      EINTR: 4, EINVAL: 22, EIO: 5, EISCONN: 106, EISDIR: 21, ELOOP: 40, EMFILE: 24, EMLINK: 31,
      EMSGSIZE: 90, EMULTIHOP: 72, ENAMETOOLONG: 36, ENETDOWN: 100, ENETRESET: 102, ENETUNREACH: 101,
      ENFILE: 23, ENOBUFS: 105, ENODATA: 61, ENODEV: 19, ENOENT: 2, ENOEXEC: 8, ENOLCK: 37,
      ENOLINK: 67, ENOMEM: 12, ENOMSG: 42, ENOPROTOOPT: 92, ENOSPC: 28, ENOSR: 63, ENOSTR: 60,
      ENOSYS: 38, ENOTCONN: 107, ENOTDIR: 20, ENOTEMPTY: 39, ENOTSOCK: 88, ENOTSUP: 95, ENOTTY: 25,
      ENXIO: 6, EOPNOTSUPP: 95, EOVERFLOW: 75, EPERM: 1, EPIPE: 32, EPROTO: 71, EPROTONOSUPPORT: 93,
      EPROTOTYPE: 91, ERANGE: 34, EROFS: 30, ESPIPE: 29, ESRCH: 3, ESTALE: 116, ETIME: 62,
      ETIMEDOUT: 110, ETXTBSY: 26, EWOULDBLOCK: 11, EXDEV: 18,
    };
    const dlopenConsts = isDarwin
      ? { RTLD_LAZY: 1, RTLD_NOW: 2, RTLD_GLOBAL: 8, RTLD_LOCAL: 4 }
      : { RTLD_LAZY: 1, RTLD_NOW: 2, RTLD_GLOBAL: 256, RTLD_LOCAL: 0, RTLD_DEEPBIND: 8 };
    const uvDirentConsts = {
      UV_FS_SYMLINK_DIR: 1, UV_FS_SYMLINK_JUNCTION: 2,
      UV_DIRENT_UNKNOWN: 0, UV_DIRENT_FILE: 1, UV_DIRENT_DIR: 2, UV_DIRENT_LINK: 3,
      UV_DIRENT_FIFO: 4, UV_DIRENT_SOCKET: 5, UV_DIRENT_CHAR: 6, UV_DIRENT_BLOCK: 7,
      UV_FS_O_FILEMAP: 0, UV_FS_O_TEMPORARY: 0, UV_FS_O_SHORT_LIVED: 0,
      UV_FS_O_SEQUENTIAL: 0, UV_FS_O_RANDOM: 0,
    };
    const tlsCryptoConsts = {
      OPENSSL_VERSION_NUMBER: 0x30500000,
      TLS1_VERSION: 0x0301, TLS1_1_VERSION: 0x0302, TLS1_2_VERSION: 0x0303, TLS1_3_VERSION: 0x0304,
      POINT_CONVERSION_COMPRESSED: 2, POINT_CONVERSION_UNCOMPRESSED: 4, POINT_CONVERSION_HYBRID: 6,
      RSA_PKCS1_PADDING: 1, RSA_SSLV23_PADDING: 2, RSA_NO_PADDING: 3, RSA_PKCS1_OAEP_PADDING: 4,
      RSA_X931_PADDING: 5, RSA_PKCS1_PSS_PADDING: 6,
      SSL_OP_ALL: 0x80000050, SSL_OP_ALLOW_NO_DHE_KEX: 0x00000400,
      SSL_OP_ALLOW_UNSAFE_LEGACY_RENEGOTIATION: 0x00040000,
      SSL_OP_CIPHER_SERVER_PREFERENCE: 0x00400000, SSL_OP_CISCO_ANYCONNECT: 0x00008000,
      SSL_OP_COOKIE_EXCHANGE: 0x00002000, SSL_OP_CRYPTOPRO_TLSEXT_BUG: 0x80000000,
      SSL_OP_DONT_INSERT_EMPTY_FRAGMENTS: 0x00000800, SSL_OP_LEGACY_SERVER_CONNECT: 0x00000004,
      SSL_OP_NO_COMPRESSION: 0x00020000, SSL_OP_NO_ENCRYPT_THEN_MAC: 0x00080000,
      SSL_OP_NO_QUERY_MTU: 0x00001000, SSL_OP_NO_RENEGOTIATION: 0x40000000,
      SSL_OP_NO_SESSION_RESUMPTION_ON_RENEGOTIATION: 0x00010000,
      SSL_OP_NO_SSLv2: 0, SSL_OP_NO_SSLv3: 0x02000000, SSL_OP_NO_TICKET: 0x00004000,
      SSL_OP_NO_TLSv1: 0x04000000, SSL_OP_NO_TLSv1_1: 0x10000000,
      SSL_OP_NO_TLSv1_2: 0x08000000, SSL_OP_NO_TLSv1_3: 0x20000000,
      SSL_OP_PRIORITIZE_CHACHA: 0x00200000, SSL_OP_TLS_ROLLBACK_BUG: 0x00800000,
      ENGINE_METHOD_RSA: 1, ENGINE_METHOD_DSA: 2, ENGINE_METHOD_DH: 4, ENGINE_METHOD_RAND: 8,
      ENGINE_METHOD_EC: 2048, ENGINE_METHOD_CIPHERS: 64, ENGINE_METHOD_DIGESTS: 128,
      ENGINE_METHOD_PKEY_METHS: 512, ENGINE_METHOD_PKEY_ASN1_METHS: 1024,
      ENGINE_METHOD_ALL: 65535, ENGINE_METHOD_NONE: 0,
      DH_CHECK_P_NOT_SAFE_PRIME: 2, DH_CHECK_P_NOT_PRIME: 1,
      DH_UNABLE_TO_CHECK_GENERATOR: 4, DH_NOT_SUITABLE_GENERATOR: 8,
      defaultCoreCipherList: 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384',
      defaultCipherList: 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384',
    };
    if (builtins.os && builtins.os.constants) {
      const osC = builtins.os.constants;
      const mergedErrno = Object.freeze(Object.assign({}, posixErrnos, osC.errno || {}));
      const mergedDlopen = Object.freeze(Object.assign({}, dlopenConsts, osC.dlopen || {}));
      if (!Object.isFrozen(osC)) {
        osC.errno = mergedErrno;
        osC.dlopen = mergedDlopen;
      } else {
        const nextOsC = Object.freeze(Object.assign({}, osC, { errno: mergedErrno, dlopen: mergedDlopen }));
        try { builtins.os.constants = nextOsC; } catch {}
        if (builtins['node:os']) { try { builtins['node:os'].constants = nextOsC; } catch {} }
      }
    }
    if (builtins.constants) {
      const merged = Object.freeze(Object.assign({}, posixErrnos, dlopenConsts, uvDirentConsts, tlsCryptoConsts, builtins.constants));
      builtins.constants = merged;
      builtins['node:constants'] = merged;
    }
    lazyHooks.onFsExt((b) => {
      if (b.fs && b.fs.constants) {
        const targetFsConsts = b.fs.constants;
        const uvKeys = Object.keys(uvDirentConsts);
        for (let i = 0; i < uvKeys.length; i++) {
          const k = uvKeys[i];
          if (!Object.prototype.hasOwnProperty.call(targetFsConsts, k)) {
            try { Object.defineProperty(targetFsConsts, k, { value: uvDirentConsts[k], enumerable: true, configurable: true }); } catch {}
          }
        }
        const fsTargets = [
          b['node:fs'],
          b.fs.promises,
          b['node:fs'] && b['node:fs'].promises,
          b['fs/promises'],
          b['node:fs/promises'],
        ];
        for (let i = 0; i < fsTargets.length; i++) {
          const fm = fsTargets[i];
          if (fm && fm.constants !== targetFsConsts) {
            try { Object.defineProperty(fm, 'constants', { value: targetFsConsts, enumerable: true, configurable: true }); } catch {}
          }
        }
      }
    });
  }


  };

  // ---- Lazy Wave F663: Section 30 node:tty ReadStream & WriteStream ----
  let _ttyStreamsDone = false;
  out.initTtyStreams = function initTtyStreams(origWriteStream) {
    if (_ttyStreamsDone || !builtins.tty) return;
    _ttyStreamsDone = true;
    delete builtins.tty.ReadStream;
    if (builtins['node:tty'] && builtins['node:tty'] !== builtins.tty) delete builtins['node:tty'].ReadStream;
    Object.defineProperty(builtins.tty, 'WriteStream', { value: origWriteStream, writable: true, enumerable: true, configurable: true });
    if (builtins['node:tty'] && builtins['node:tty'] !== builtins.tty) {
      Object.defineProperty(builtins['node:tty'], 'WriteStream', { value: origWriteStream, writable: true, enumerable: true, configurable: true });
    }
  if (builtins.tty && builtins.stream) {
    const BaseReadable = builtins.stream.Duplex || builtins.stream.Readable;
    if (typeof builtins.tty.ReadStream !== 'function' && typeof BaseReadable === 'function') {
      class ReadStream extends BaseReadable {
        constructor(fd, options) {
          if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) {
            const err = new RangeError('fd must be a positive integer');
            err.code = 'ERR_INVALID_FD';
            throw err;
          }
          if (!builtins.tty.isatty(fd)) {
            const err = new Error('tty.ReadStream requires an actual terminal descriptor');
            err.code = 'ERR_TTY_INIT_FAILED';
            throw err;
          }
          super(options);
          this.fd = fd;
          this.isTTY = true;
          this.isRaw = false;
        }
        setRawMode(flag) {
          const raw = !!flag;
          if (typeof this.fd === 'number' && this.fd >= 0 && typeof globalThis.__home_tool_pty_set_raw_mode === 'function') {
            try { globalThis.__home_tool_pty_set_raw_mode(this.fd, raw); } catch {}
          }
          this.isRaw = raw;
          return this;
        }
      }
      builtins.tty.ReadStream = ReadStream;
      if (builtins['node:tty']) builtins['node:tty'].ReadStream = ReadStream;
    }
    const OrigWriteStream = builtins.tty.WriteStream;
    const BaseWritable = builtins.stream.Writable;
    if (typeof BaseWritable === 'function') {
      class CompatWriteStream extends BaseWritable {
        constructor(fd, options) {
          if (typeof fd !== 'number' || !Number.isInteger(fd) || fd < 0 || fd > 0x7fffffff) {
            const err = new RangeError('fd must be a positive integer');
            err.code = 'ERR_INVALID_FD';
            throw err;
          }
          if (typeof OrigWriteStream === 'function' && builtins.tty.isatty && builtins.tty.isatty(fd) && (options === undefined || options === null)) {
            try {
              const real = new OrigWriteStream(fd);
              real.clearLine = CompatWriteStream.prototype.clearLine;
              real.clearScreenDown = CompatWriteStream.prototype.clearScreenDown;
              real.cursorTo = CompatWriteStream.prototype.cursorTo;
              real.moveCursor = CompatWriteStream.prototype.moveCursor;
              return real;
            } catch {}
          }
          super(options && typeof options === 'object' ? options : undefined);
          this.fd = fd;
          this.isTTY = true;
          this.columns = 80;
          this.rows = 24;
        }
        _write(chunk, encoding, callback) {
          if (typeof callback === 'function') callback();
        }
        getWindowSize() { return [this.columns, this.rows]; }
        clearLine(direction, callback) {
          return builtins.readline.clearLine(this, direction, callback);
        }
        clearScreenDown(callback) {
          return builtins.readline.clearScreenDown(this, callback);
        }
        cursorTo(x, y, callback) {
          return builtins.readline.cursorTo(this, x, y, callback);
        }
        moveCursor(dx, dy, callback) {
          return builtins.readline.moveCursor(this, dx, dy, callback);
        }
        getColorDepth(env) {
          const e = (env !== undefined && env !== null && typeof env === 'object') ? env : ((globalThis.process && globalThis.process.env) || {});
          if (e.FORCE_COLOR !== undefined) {
            const fc = String(e.FORCE_COLOR).trim().toLowerCase();
            if (fc === '' || fc === '1' || fc === 'true') return 4;
            if (fc === '2') return 8;
            if (fc === '3') return 24;
            if (fc === '0' || fc === 'false') return 1;
            return 4;
          }
          if ((e.NODE_DISABLE_COLORS !== undefined && e.NODE_DISABLE_COLORS !== '') ||
              (e.NO_COLOR !== undefined && e.NO_COLOR !== '')) {
            return 1;
          }
          const term = String(e.TERM || '').toLowerCase();
          if (term === 'dumb') return 1;
          const ct = String(e.COLORTERM || '').toLowerCase();
          if (ct === 'truecolor' || ct === '24bit') return 24;
          if (term.includes('256color') || term.includes('256')) return 8;
          if (e.TERM_PROGRAM === 'iTerm.app') {
            const ver = parseInt(String(e.TERM_PROGRAM_VERSION || '').split('.')[0], 10);
            return ver >= 3 ? 24 : 8;
          }
          if (e.TERM_PROGRAM === 'Apple_Terminal') return 8;
          if (/^(?:screen|xterm|vt100|vt220|rxvt|linux|cygwin)|color|ansi|tmux/i.test(term)) return 4;
          if (e.CI) return 4;
          return 1;
        }
        hasColors(count, env) {
          if (env === undefined && (count === undefined || (typeof count === 'object' && count !== null))) {
            env = count;
            count = 16;
          }
          if (typeof count !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "count" argument must be of type number.', TypeError);
          }
          if (!Number.isInteger(count) || count < 2) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "count" is out of range. It must be >= 2. Received ${count}`, RangeError);
          }
          const depth = this.getColorDepth(env);
          return count <= Math.pow(2, depth);
        }
        [Symbol.asyncIterator]() {
          return {
            next() { return Promise.resolve({ done: true, value: undefined }); },
            [Symbol.asyncIterator]() { return this; },
          };
        }
      }
      if (typeof OrigWriteStream === 'function') {
        if (typeof OrigWriteStream.prototype.getColorDepth === 'function') {
          CompatWriteStream.prototype.getColorDepth = OrigWriteStream.prototype.getColorDepth;
        }
        if (typeof OrigWriteStream.prototype.hasColors === 'function') {
          CompatWriteStream.prototype.hasColors = OrigWriteStream.prototype.hasColors;
        }
      }
      builtins.tty.WriteStream = CompatWriteStream;
      if (builtins['node:tty']) builtins['node:tty'].WriteStream = CompatWriteStream;
    }
  }

  };

  // ---- Lazy Wave F663: Wave F102/F111/F122 buffer.transcode, copyBytesFrom, isUtf8, isAscii ----
  let _bufWavesDone = false;
  out.initBufferWaves = function initBufferWaves() {
    if (_bufWavesDone) return;
    _bufWavesDone = true;
    if (builtins.buffer) {
      if (builtins.buffer.transcode && builtins.buffer.transcode.__home_lazy) delete builtins.buffer.transcode;
      if (builtins.buffer.isUtf8 && builtins.buffer.isUtf8.__home_lazy) delete builtins.buffer.isUtf8;
      if (builtins.buffer.isAscii && builtins.buffer.isAscii.__home_lazy) delete builtins.buffer.isAscii;
    }
    if (Buffer && Buffer.copyBytesFrom && Buffer.copyBytesFrom.__home_lazy) delete Buffer.copyBytesFrom;
  // ---- Wave F102: buffer.transcode(source, fromEnc, toEnc) ----
  if (builtins.buffer) {
    const normalizeTranscodeEnc = (enc) => {
      if (typeof enc !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "encoding" argument must be of type string.', TypeError);
      }
      const lower = enc.toLowerCase();
      if (lower === 'utf8' || lower === 'utf-8') return 'utf8';
      if (lower === 'ucs2' || lower === 'ucs-2' || lower === 'utf16le' || lower === 'utf-16le') return 'utf16le';
      if (lower === 'latin1' || lower === 'binary') return 'latin1';
      if (lower === 'ascii') return 'ascii';
      throw new Error('Unable to transcode Buffer [U_ILLEGAL_ARGUMENT_ERROR]');
    };
    builtins.buffer.transcode = function transcode(source, fromEnc, toEnc) {
      if (!(source instanceof Uint8Array)) {
        const recv = source === null ? 'null' : source === undefined ? 'undefined' : `type ${typeof source} (${String(source)})`;
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "source" argument must be an instance of Buffer or Uint8Array. Received ${recv}`, TypeError);
      }
      const from = normalizeTranscodeEnc(fromEnc);
      const to = normalizeTranscodeEnc(toEnc);
      if (source.byteLength === 0) return Buffer.alloc(0);
      const srcBuf = Buffer.isBuffer(source) ? source : Buffer.from(source.buffer, source.byteOffset, source.byteLength);
      const safeSrc = (from === 'utf16le' && (srcBuf.length & 1) === 1) ? srcBuf.subarray(0, srcBuf.length - 1) : srcBuf;
      const str = safeSrc.toString(from);
      if (to === 'ascii') {
        const out = Buffer.allocUnsafe(str.length);
        for (let i = 0; i < str.length; i++) {
          const c = str.charCodeAt(i);
          out[i] = c < 0x80 ? c : 0x3f; // '?'
        }
        return out;
      }
      if (to === 'latin1') {
        const out = Buffer.allocUnsafe(str.length);
        for (let i = 0; i < str.length; i++) {
          const c = str.charCodeAt(i);
          out[i] = c <= 0xff ? c : 0x3f; // '?'
        }
        return out;
      }
      return Buffer.from(str, to);
    };
    if (builtins['node:buffer'] && builtins['node:buffer'] !== builtins.buffer) {
      builtins['node:buffer'].transcode = builtins.buffer.transcode;
    }
  }

  // ---- Wave F111: Buffer.copyBytesFrom(view, offset, length) ----
  if (Buffer && typeof Buffer.copyBytesFrom !== 'function') {
    Buffer.copyBytesFrom = function copyBytesFrom(view, offset, length) {
      if (!ArrayBuffer.isView(view) || view instanceof DataView) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must be an instance of TypedArray.', TypeError);
      }
      const viewLen = view.length;
      let start = 0;
      if (offset !== undefined) {
        if (typeof offset !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number.', TypeError);
        if (!Number.isInteger(offset) || offset < 0) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. Received ${offset}`, RangeError);
        start = offset;
      }
      if (start >= viewLen) return Buffer.alloc(0);
      let count = viewLen - start;
      if (length !== undefined) {
        if (typeof length !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "length" argument must be of type number.', TypeError);
        if (!Number.isInteger(length) || length < 0) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. Received ${length}`, RangeError);
        count = Math.min(length, count);
      }
      if (count === 0) return Buffer.alloc(0);
      const bpe = view.BYTES_PER_ELEMENT || 1;
      const byteStart = view.byteOffset + start * bpe;
      const byteLen = count * bpe;
      return Buffer.from(new Uint8Array(view.buffer, byteStart, byteLen));
    };
  }

  // ---- Wave F122: buffer.isUtf8(input) & buffer.isAscii(input) ----
  if (builtins.buffer) {
    const extractBytes = (input) => {
      if (ArrayBuffer.isView(input)) {
        return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
      }
      if (input instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && input instanceof SharedArrayBuffer)) {
        return new Uint8Array(input);
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "input" argument must be an instance of SharedArrayBuffer, ArrayBuffer or ArrayBufferView.', TypeError);
    };
    if (typeof builtins.buffer.isAscii !== 'function') {
      builtins.buffer.isAscii = function isAscii(input) {
        const bytes = extractBytes(input);
        for (let i = 0; i < bytes.length; i++) {
          if (bytes[i] > 0x7f) return false;
        }
        return true;
      };
    }
    if (typeof builtins.buffer.isUtf8 !== 'function') {
      builtins.buffer.isUtf8 = function isUtf8(input) {
        const bytes = extractBytes(input);
        const len = bytes.length;
        let i = 0;
        while (i < len) {
          const b0 = bytes[i];
          if (b0 <= 0x7f) {
            i++;
          } else if (b0 >= 0xc2 && b0 <= 0xdf) {
            if (i + 1 >= len) return false;
            const b1 = bytes[i + 1];
            if ((b1 & 0xc0) !== 0x80) return false;
            i += 2;
          } else if (b0 >= 0xe0 && b0 <= 0xef) {
            if (i + 2 >= len) return false;
            const b1 = bytes[i + 1];
            const b2 = bytes[i + 2];
            if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80) return false;
            if (b0 === 0xe0 && b1 < 0xa0) return false; // overlong
            if (b0 === 0xed && b1 >= 0xa0) return false; // UTF-16 surrogate
            i += 3;
          } else if (b0 >= 0xf0 && b0 <= 0xf4) {
            if (i + 3 >= len) return false;
            const b1 = bytes[i + 1];
            const b2 = bytes[i + 2];
            const b3 = bytes[i + 3];
            if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80 || (b3 & 0xc0) !== 0x80) return false;
            if (b0 === 0xf0 && b1 < 0x90) return false; // overlong
            if (b0 === 0xf4 && b1 > 0x8f) return false; // > U+10FFFF
            i += 4;
          } else {
            return false;
          }
        }
        return true;
      };
    }
    if (builtins['node:buffer'] && builtins['node:buffer'] !== builtins.buffer) {
      builtins['node:buffer'].isAscii = builtins.buffer.isAscii;
      builtins['node:buffer'].isUtf8 = builtins.buffer.isUtf8;
    }
    if (typeof globalThis.Blob === 'function') {
      if (typeof globalThis.Blob.prototype.bytes !== 'function') {
        globalThis.Blob.prototype.bytes = async function bytes() {
          return new Uint8Array(await this.arrayBuffer());
        };
      }
      builtins.buffer.Blob = globalThis.Blob;
      if (builtins['node:buffer']) builtins['node:buffer'].Blob = globalThis.Blob;
    }
    if (typeof globalThis.File === 'function') {
      builtins.buffer.File = globalThis.File;
      if (builtins['node:buffer']) builtins['node:buffer'].File = globalThis.File;
    }
  }

  };

  // ---- Lazy Wave F663: Wave F128 node:url fileURLToPath/pathToFileURL windows support ----
  let _urlF128Done = false;
  out.initUrlWin32 = function initUrlWin32(origFileURLToPath, origPathToFileURL) {
    if (_urlF128Done || !builtins.url) return;
    _urlF128Done = true;
    builtins.url.fileURLToPath = origFileURLToPath;
    builtins.url.pathToFileURL = origPathToFileURL;
  if (builtins.url && typeof builtins.url.fileURLToPath === 'function' && typeof builtins.url.pathToFileURL === 'function') {
    const urlMod = builtins.url;
    const origFileURLToPath = urlMod.fileURLToPath;
    const origPathToFileURL = urlMod.pathToFileURL;
    const encodeUrlPath = (str) => {
      let encoded = '';
      for (const ch of str) {
        const cp = ch.codePointAt(0);
        if (cp > 0x7e) encoded += encodeURIComponent(ch);
        else if (cp <= 0x20 || '"#%<>?[\\]^`{|}~'.includes(ch)) {
          encoded += '%' + cp.toString(16).toUpperCase().padStart(2, '0');
        } else {
          encoded += ch;
        }
      }
      return encoded;
    };
    const validateWinOpt = (options) => {
      if (options === undefined) return undefined;
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options.windows !== undefined && typeof options.windows !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.windows" property must be of type boolean.', TypeError);
      }
      return options.windows;
    };
    const fileURLToPathCompat = function fileURLToPath(pathInput, options) {
      const winFlag = validateWinOpt(options);
      const isWin = winFlag !== undefined ? winFlag : (globalThis.process && globalThis.process.platform === 'win32');
      if (!isWin) {
        // No scheme or host to check: the three slashes say both.
        if (typeof pathInput === 'string' && pathInput.startsWith('file:///')) return origFileURLToPath.call(this, pathInput);
        let uCheck = null;
        if (typeof pathInput === 'string') {
          try { uCheck = new URL(pathInput); } catch {}
        } else if (pathInput instanceof URL) {
          uCheck = pathInput;
        }
        if (uCheck) {
          if (uCheck.protocol !== 'file:') {
            throw nodeErr('ERR_INVALID_URL_SCHEME', 'The URL must be of scheme file', TypeError);
          }
          if (uCheck.hostname && uCheck.hostname !== 'localhost') {
            const plat = (globalThis.process && globalThis.process.platform) || 'linux';
            throw nodeErr('ERR_INVALID_FILE_URL_HOST', `File URL host must be "localhost" or empty on ${plat}`, TypeError);
          }
        }
        return origFileURLToPath.call(this, pathInput);
      }
      let u;
      if (typeof pathInput === 'string') {
        u = new URL(pathInput);
      } else if (pathInput instanceof URL) {
        u = pathInput;
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string or an instance of URL.', TypeError);
      }
      if (u.protocol !== 'file:') {
        throw nodeErr('ERR_INVALID_URL_SCHEME', 'The URL must be of scheme file', TypeError);
      }
      const pathname = u.pathname;
      if (/%2f|%5c/i.test(pathname)) {
        throw nodeErr('ERR_INVALID_FILE_URL_PATH', 'File URL path must not include encoded \\ or / characters', TypeError);
      }
      let decoded;
      try { decoded = decodeURIComponent(pathname); } catch {
        throw nodeErr('ERR_INVALID_FILE_URL_PATH', 'File URL path contains invalid percent-encoding', TypeError);
      }
      const winPath = decoded.replace(/\//g, '\\');
      if (u.hostname) {
        const host = typeof urlMod.domainToUnicode === 'function' ? urlMod.domainToUnicode(u.hostname) : u.hostname;
        return `\\\\${host}${winPath}`;
      }
      if (!/^\\[a-zA-Z]:/.test(winPath)) {
        throw nodeErr('ERR_INVALID_FILE_URL_PATH', 'File URL path must be absolute', TypeError);
      }
      return winPath.slice(1);
    };
    const pathToFileURLCompat = function pathToFileURL(filepath, options) {
      const winFlag = validateWinOpt(options);
      const isWin = winFlag !== undefined ? winFlag : (globalThis.process && globalThis.process.platform === 'win32');
      if (!isWin) {
        return origPathToFileURL.call(this, filepath);
      }
      if (typeof filepath !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string.', TypeError);
      }
      const winPathApi = builtins.path && builtins.path.win32;
      let resolved = winPathApi && typeof winPathApi.resolve === 'function' ? winPathApi.resolve(filepath) : filepath;
      if ((filepath.endsWith('\\') || filepath.endsWith('/')) && !resolved.endsWith('\\')) resolved += '\\';
      // UNC path \\host\share\...
      if (resolved.startsWith('\\\\')) {
        const rest = resolved.slice(2);
        const slashIdx = rest.indexOf('\\');
        if (slashIdx <= 0) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument "path" must be a valid UNC path.', TypeError);
        }
        const host = rest.slice(0, slashIdx);
        const tail = rest.slice(slashIdx).replace(/\\/g, '/');
        const out = new URL(`file://${host}${encodeUrlPath(tail)}`);
        return out;
      }
      const normalized = '/' + resolved.replace(/\\/g, '/');
      return new URL('file://' + encodeUrlPath(normalized));
    };
    const fileURLToPathBufferCompat = function fileURLToPathBuffer(pathInput, options) {
      return Buffer.from(fileURLToPathCompat.call(this, pathInput, options), 'utf8');
    };
    urlMod.fileURLToPath = fileURLToPathCompat;
    urlMod.pathToFileURL = pathToFileURLCompat;
    urlMod.fileURLToPathBuffer = fileURLToPathBufferCompat;
    if (builtins['node:url'] && builtins['node:url'] !== urlMod) {
      builtins['node:url'].fileURLToPath = fileURLToPathCompat;
      builtins['node:url'].pathToFileURL = pathToFileURLCompat;
      builtins['node:url'].fileURLToPathBuffer = fileURLToPathBufferCompat;
    }
  }

  };

  // ---- Lazy Wave F663: Wave F182 atob / btoa ----
  let _atobBtoaDone = false;
  out.initAtobBtoa = function initAtobBtoa() {
    if (_atobBtoaDone) return;
    _atobBtoaDone = true;
  {
    const makeInvalidCharDomErr = (msg) => {
      if (typeof globalThis.DOMException === 'function') return new globalThis.DOMException(msg, 'InvalidCharacterError');
      const e = new Error(msg);
      e.name = 'InvalidCharacterError';
      e.code = 5;
      return e;
    };
    const atobSpec = function atob(input) {
      if (arguments.length < 1) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "input" argument must be specified', TypeError);
      }
      if (typeof input === 'symbol') {
        throw new TypeError('Cannot convert a Symbol value to a string');
      }
      let s = String(input).replace(/[\t\n\f\r ]+/g, '');
      if (s.length % 4 === 0) {
        s = s.replace(/==?$/, '');
      }
      if (s.length % 4 === 1 || /[^+/0-9A-Za-z]/.test(s)) {
        throw makeInvalidCharDomErr('The string contains invalid characters.');
      }
      const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      let out = '';
      let buf = 0;
      let bits = 0;
      for (let i = 0; i < s.length; i++) {
        buf = (buf << 6) | B64.indexOf(s[i]);
        bits += 6;
        if (bits >= 8) {
          bits -= 8;
          out += String.fromCharCode((buf >>> bits) & 0xff);
        }
      }
      return out;
    };
    const btoaSpec = function btoa(input) {
      if (arguments.length < 1) {
        throw nodeErr('ERR_MISSING_ARGS', 'btoa requires 1 argument (a string)', TypeError);
      }
      if (typeof input === 'symbol') {
        throw new TypeError('Cannot convert a Symbol value to a string');
      }
      const s = String(input);
      const bytes = Buffer.allocUnsafe(s.length);
      for (let i = 0; i < s.length; i++) {
        const c = s.charCodeAt(i);
        if (c > 0xff) throw makeInvalidCharDomErr('The string contains invalid characters.');
        bytes[i] = c;
      }
      return bytes.toString('base64');
    };
    globalThis.atob = atobSpec;
    globalThis.btoa = btoaSpec;
    if (builtins.buffer) {
      builtins.buffer.atob = atobSpec;
      builtins.buffer.btoa = btoaSpec;
    }
    if (builtins['node:buffer'] && builtins['node:buffer'] !== builtins.buffer) {
      builtins['node:buffer'].atob = atobSpec;
      builtins['node:buffer'].btoa = btoaSpec;
    }
  }

  };

  // ---- Lazy Wave F665: FileHandle structured-clone transfer codec ----
  let _fhTransferDone = false;
  out.initFileHandleTransfer = function initFileHandleTransfer(kFileHandleBrand, normalizeFsWriteBufferArgs, lazyHooks, EventEmitter) {
    if (_fhTransferDone) return;
    _fhTransferDone = true;
  // Always install native FileHandle structured-clone transfer codec on globalThis.structuredClone
  // and on the active worker_threads.MessagePort (whether created by tool_node_extras or above) (#895).
  {
    const makeDataCloneErr = (msg) => {
      const err = new Error(msg);
      err.name = 'DataCloneError';
      err.code = 25;
      return err;
    };
    const isBrandedFh = (v) => Boolean(v && typeof v === 'object' && v[kFileHandleBrand] === true);
    const makeReceiverFh = (fd, filePath) => {
      const fs = builtins.fs;
      const h = new EventEmitter();
      h[kFileHandleBrand] = true;
      h._nativeFd = fd;
      h.fd = fd;
      h._path = filePath;
      h._closed = fd < 0;
      h._activeOps = 0;
      const checkOpen = (sc) => {
        if (h._closed || h._nativeFd < 0) {
          const e = new Error(`EBADF: bad file descriptor, ${sc}`);
          e.code = 'EBADF'; e.syscall = sc; e.errno = -9;
          throw e;
        }
      };
      h._detachForTransfer = () => {
        const curFd = h._nativeFd;
        const p = h._path;
        h._closed = true;
        h._nativeFd = -1;
        h.fd = -1;
        return { fd: curFd, path: p };
      };
      h.stat = async (opts) => { checkOpen('fstat'); return fs.fstatSync ? fs.fstatSync(h._nativeFd, opts) : fs.statSync(h._path, opts); };
      h.read = async (buffer, offset, length, position) => {
        checkOpen('read');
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
        const bytesRead = fs.readSync(h._nativeFd, buffer, offset, length, position);
        return { bytesRead, buffer };
      };
      h.write = async (buffer, offset, length, position) => {
        checkOpen('write');
        if (typeof buffer !== 'string' && !ArrayBuffer.isView(buffer)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        if (typeof buffer === 'string') {
          const posArg = (typeof offset === 'number' && offset !== -1) ? offset : null;
          const buf = Buffer.from(buffer, typeof length === 'string' ? length : 'utf8');
          const bytesWritten = fs.writeSync(h._nativeFd, buf, 0, buf.byteLength, posArg);
          return { bytesWritten, buffer };
        }
        const norm = normalizeFsWriteBufferArgs(buffer, offset, length, position);
        const bytesWritten = fs.writeSync(h._nativeFd, buffer, norm.offset, norm.length, norm.position);
        return { bytesWritten, buffer };
      };
      h.readFile = async (opts) => {
        checkOpen('read');
        const chunks = [];
        let pos = 0;
        const buf = Buffer.alloc(16384);
        while (true) {
          const n = fs.readSync(h._nativeFd, buf, 0, buf.length, pos);
          if (n <= 0) break;
          chunks.push(Buffer.from(buf.subarray(0, n)));
          pos += n;
        }
        const all = Buffer.concat(chunks);
        const enc = typeof opts === 'string' ? opts : (opts && opts.encoding);
        return enc ? all.toString(enc) : all;
      };
      h.close = async () => {
        if (h._closed) return;
        const curFd = h._nativeFd;
        h._closed = true;
        h._nativeFd = -1;
        h.fd = -1;
        if (curFd >= 0) fs.closeSync(curFd);
        h.emit('close');
      };
      h[Symbol.asyncDispose] = async () => { await h.close(); };
      return h;
    };
    const transferClone = (value, transferList) => {
      const seenTransfer = new Set();
      const fhSet = new Set();
      const abSet = new Set();
      if (transferList !== undefined && transferList !== null) {
        if (typeof transferList === 'object' && typeof transferList[Symbol.iterator] !== 'function' && Object.prototype.hasOwnProperty.call(transferList, 'transfer')) {
          transferList = transferList.transfer;
        }
      }
      if (transferList !== undefined && transferList !== null) {
        if (typeof transferList[Symbol.iterator] !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "transferList" argument must be an iterable.', TypeError);
        }
        for (const item of transferList) {
          if (seenTransfer.has(item)) {
            if (item instanceof ArrayBuffer) throw makeDataCloneErr('Transfer list contains duplicate ArrayBuffer');
            if (item && typeof item === 'object' && typeof item.postMessage === 'function') throw makeDataCloneErr('Transfer list contains duplicate MessagePort');
            throw makeDataCloneErr('Duplicate entry in transfer list');
          }
          seenTransfer.add(item);
          if (isBrandedFh(item)) {
            if (item._closed || item._nativeFd < 0) throw makeDataCloneErr('Cannot transfer a closed FileHandle');
            if (item._activeOps > 0) throw makeDataCloneErr('Cannot transfer a FileHandle with pending I/O');
            fhSet.add(item);
          } else if (item instanceof ArrayBuffer) {
            abSet.add(item);
          } else if (item && typeof item === 'object' && typeof item.postMessage === 'function') {
            // MessagePort transfer accepted
          } else {
            throw makeDataCloneErr('Transfer list item is not transferable');
          }
        }
      }
      const visited = new Map();
      const refFhs = new Map();
      const cloneVal = (v) => {
        if (v === null || typeof v !== 'object') {
          if (typeof v === 'function' || typeof v === 'symbol') {
            throw makeDataCloneErr(`Value of type ${typeof v} could not be cloned`);
          }
          return v;
        }
        if (visited.has(v)) return visited.get(v);
        if (isBrandedFh(v)) {
          if (!fhSet.has(v)) throw makeDataCloneErr('FileHandle must be listed in transferList to be cloned');
          let ph = refFhs.get(v);
          if (!ph) { ph = makeReceiverFh(-1, v._path); refFhs.set(v, ph); }
          visited.set(v, ph);
          return ph;
        }
        if (v instanceof Date) return new Date(v.getTime());
        if (v instanceof RegExp) return new RegExp(v.source, v.flags);
        if (v instanceof ArrayBuffer) { const c = v.slice(0); visited.set(v, c); return c; }
        if (typeof SharedArrayBuffer === 'function' && v instanceof SharedArrayBuffer) { visited.set(v, v); return v; }
        if (ArrayBuffer.isView(v)) {
          const bc = cloneVal(v.buffer);
          const vw = v instanceof Buffer ? Buffer.from(bc, v.byteOffset, v.byteLength) : new v.constructor(bc, v.byteOffset, v.byteLength / (v.BYTES_PER_ELEMENT || 1));
          visited.set(v, vw);
          return vw;
        }
        if (Array.isArray(v)) { const o = new Array(v.length); visited.set(v, o); for (let i = 0; i < v.length; i++) o[i] = cloneVal(v[i]); return o; }
        if (v instanceof Map) { const o = new Map(); visited.set(v, o); for (const [mk, mv] of v.entries()) o.set(cloneVal(mk), cloneVal(mv)); return o; }
        if (v instanceof Set) { const o = new Set(); visited.set(v, o); for (const sv of v.values()) o.add(cloneVal(sv)); return o; }
        if (v instanceof Error) { const o = new v.constructor(v.message); if (v.code !== undefined) o.code = v.code; visited.set(v, o); return o; }
        const o = {};
        visited.set(v, o);
        for (const k of Object.keys(v)) o[k] = cloneVal(v[k]);
        return o;
      };
      const cloned = cloneVal(value);
      const owned = [];
      for (const fh of fhSet) {
        const { fd, path } = fh._detachForTransfer();
        const recv = refFhs.get(fh);
        if (recv) {
          recv._nativeFd = fd;
          recv.fd = fd;
          recv._path = path;
          recv._closed = false;
          owned.push(recv);
        } else if (fd >= 0 && builtins.fs && typeof builtins.fs.closeSync === 'function') {
          try { builtins.fs.closeSync(fd); } catch {}
        }
      }
      for (const ab of abSet) {
        try { Object.defineProperty(ab, '_homeDetached', { value: true, configurable: true }); } catch {}
        if (typeof ab.transfer === 'function') { try { ab.transfer(); } catch {} }
      }
      return { cloned, owned };
    };

    if (typeof globalThis.structuredClone === 'function') {
      const origSC = globalThis.structuredClone;
      globalThis.structuredClone = function structuredClone(value, options) {
        if (value && typeof value === 'object' && typeof value.__homeFilePath === 'string' && globalThis.Bun && typeof globalThis.Bun.file === 'function') {
          return globalThis.Bun.file(value.__homeFilePath);
        }
        if (value && typeof value === 'object' && typeof value[Symbol.for('home.cloneBlockList')] === 'function') {
          return value[Symbol.for('home.cloneBlockList')]();
        }
        if (value && typeof value === 'object' && typeof value[Symbol.for('home.structuredClone')] === 'function') {
          return value[Symbol.for('home.structuredClone')]();
        }
        // The environment turns what is assigned to it into text, so it is a proxy.
        if (value !== undefined && value === globalThis.process?.env) value = { ...value };
        const transfer = options && typeof options === 'object' ? options.transfer : undefined;
        if (transfer !== undefined || isBrandedFh(value)) {
          return transferClone(value, transfer).cloned;
        }
        return origSC(value, options);
      };
    }

    lazyHooks.onWorkerThreads((wt) => {
      if (wt && wt.MessagePort && wt.MessagePort.prototype && !wt.MessagePort.prototype.__home_fh_transfer_wrapped) {
        wt.MessagePort.prototype.__home_fh_transfer_wrapped = true;
        const origPost = wt.MessagePort.prototype.postMessage;
        const origClose = wt.MessagePort.prototype.close;
        wt.MessagePort.prototype.postMessage = function postMessage(value, transferList) {
          if (transferList !== undefined && transferList !== null) {
            const { cloned, owned } = transferClone(value, transferList);
            if (this._onSend) {
              if (!this._closed) this._onSend(cloned);
              return;
            }
            if (this._closed || !this._peer || this._peer._closed) {
              for (const fh of owned) { try { fh.close(); } catch {} }
              return;
            }
            const peer = this._peer;
            if (!Array.isArray(peer._queue)) peer._queue = [];
            peer._queue.push(cloned);
            if (owned.length > 0) {
              if (!Array.isArray(peer._homeOwnedFhs)) peer._homeOwnedFhs = [];
              peer._homeOwnedFhs.push({ msg: cloned, owned });
            }
            if (peer._started || (typeof peer.listenerCount === 'function' && peer.listenerCount('message') > 0) || typeof peer.onmessage === 'function') {
              if (typeof peer._drain === 'function') queueMicrotask(() => peer._drain());
              else if (typeof peer._deliver === 'function') queueMicrotask(() => peer._deliver());
            }
            return;
          }
          return origPost.call(this, value, transferList);
        };
        if (typeof origClose === 'function') {
          wt.MessagePort.prototype.close = function close() {
            if (Array.isArray(this._homeOwnedFhs)) {
              const remaining = new Set(Array.isArray(this._queue) ? this._queue : []);
              for (const entry of this._homeOwnedFhs) {
                if (remaining.has(entry.msg)) {
                  for (const fh of entry.owned) { try { fh.close(); } catch {} }
                }
              }
              this._homeOwnedFhs.length = 0;
            }
            return origClose.call(this);
          };
        }
      }
    });
  }

  };

  // ---- Lazy Wave F665: Web Event Globals (MessageEvent, ErrorEvent, CloseEvent, CustomEvent, ProgressEvent) ----
  let _webEventsDone = false;
  out.initWebEvents = function initWebEvents() {
    if (_webEventsDone || typeof globalThis.Event !== 'function') return;
    _webEventsDone = true;
    for (const k of ['MessageEvent', 'ErrorEvent', 'CloseEvent', 'ProgressEvent']) {
      const d = Object.getOwnPropertyDescriptor(globalThis, k);
      if (d && d.get) delete globalThis[k];
    }
    const messageEventState = new WeakMap();
    if (typeof globalThis.MessageEvent !== 'function') {
      const isValidMessagePort = (v) => {
        if (!v || typeof v !== 'object') return false;
        if (typeof globalThis.MessagePort === 'function' && v instanceof globalThis.MessagePort) return true;
        if (builtins.worker_threads && typeof builtins.worker_threads.MessagePort === 'function' && v instanceof builtins.worker_threads.MessagePort) return true;
        return false;
      };
      const requireMeState = (self) => {
        const st = (self && typeof self === 'object') ? messageEventState.get(self) : null;
        if (!st) throw new TypeError('Illegal invocation');
        return st;
      };
      globalThis.MessageEvent = class MessageEvent extends globalThis.Event {
        constructor(type, init = {}) {
          if (arguments.length < 1) {
            throw new TypeError('Not enough arguments');
          }
          if (init !== undefined && init !== null && typeof init !== 'object') {
            throw new TypeError('The "eventInitDict" argument must be an object');
          }
          super(type, init || undefined);
          Object.setPrototypeOf(this, new.target.prototype);
          let src = null;
          if (init && init.source !== undefined && init.source !== null) {
            if (!isValidMessagePort(init.source)) {
              const recv = typeof init.source === 'object'
                ? (init.source.constructor && init.source.constructor.name ? `an instance of ${init.source.constructor.name}` : 'an instance of Object')
                : `type ${typeof init.source} (${String(init.source)})`;
              throw new TypeError(`The "eventInitDict.source" property must be of type MessagePort. Received ${recv}`);
            }
            src = init.source;
          }
          let ports = [];
          if (init && init.ports !== undefined) {
            if (init.ports === null || typeof init.ports[Symbol.iterator] !== 'function') {
              throw new TypeError('MessageEvent constructor: eventInitDict.ports is not iterable.');
            }
            ports = Array.from(init.ports);
            for (let i = 0; i < ports.length; i++) {
              if (!isValidMessagePort(ports[i])) {
                throw new TypeError('MessageEvent constructor: Expected every item of eventInitDict.ports to be an instance of MessagePort.');
              }
            }
          }
          messageEventState.set(this, {
            data: init && init.data !== undefined ? init.data : null,
            origin: init && init.origin !== undefined ? String(init.origin) : '',
            lastEventId: init && init.lastEventId !== undefined ? String(init.lastEventId) : '',
            source: src,
            ports: Object.freeze(ports),
          });
        }
        get data() { return requireMeState(this).data; }
        get origin() { return requireMeState(this).origin; }
        get lastEventId() { return requireMeState(this).lastEventId; }
        get source() { return requireMeState(this).source; }
        get ports() { return requireMeState(this).ports; }
      };
      Object.defineProperty(globalThis.MessageEvent.prototype, Symbol.toStringTag, { value: 'MessageEvent', configurable: true });
    }
    if (typeof globalThis.MessageEvent.prototype.initMessageEvent !== 'function') {
      globalThis.MessageEvent.prototype.initMessageEvent = function initMessageEvent(
        type,
        bubbles = false,
        cancelable = false,
        data = null,
        origin = '',
        lastEventId = '',
        source = null,
        ports = [],
      ) {
        try { Object.defineProperty(this, 'type', { value: String(type), configurable: true, writable: true }); } catch {}
        try { Object.defineProperty(this, 'bubbles', { value: Boolean(bubbles), configurable: true, writable: true }); } catch {}
        try { Object.defineProperty(this, 'cancelable', { value: Boolean(cancelable), configurable: true, writable: true }); } catch {}
        const st = messageEventState.get(this);
        if (st) {
          st.data = data;
          st.origin = origin !== undefined ? String(origin) : '';
          st.lastEventId = lastEventId !== undefined ? String(lastEventId) : '';
          st.source = source ?? null;
          st.ports = Object.freeze(Array.isArray(ports) ? ports.slice() : []);
        } else {
          try { Object.defineProperty(this, 'data', { value: data, configurable: true, writable: true }); } catch { this.data = data; }
          try { Object.defineProperty(this, 'origin', { value: origin !== undefined ? String(origin) : '', configurable: true, writable: true }); } catch {}
          try { Object.defineProperty(this, 'lastEventId', { value: lastEventId !== undefined ? String(lastEventId) : '', configurable: true, writable: true }); } catch {}
          try { Object.defineProperty(this, 'source', { value: source ?? null, configurable: true, writable: true }); } catch {}
          try { Object.defineProperty(this, 'ports', { value: Array.isArray(ports) ? ports : [], configurable: true, writable: true }); } catch {}
        }
      };
    }

    if (typeof globalThis.ErrorEvent !== 'function') {
      globalThis.ErrorEvent = class ErrorEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          Object.setPrototypeOf(this, new.target.prototype);
          this.message = init && init.message !== undefined ? String(init.message) : '';
          this.filename = init && init.filename !== undefined ? String(init.filename) : '';
          this.lineno = init && init.lineno !== undefined ? Number(init.lineno) : 0;
          this.colno = init && init.colno !== undefined ? Number(init.colno) : 0;
          this.error = init && 'error' in init ? init.error : null;
        }
      };
    }
    if (typeof globalThis.CloseEvent !== 'function') {
      globalThis.CloseEvent = class CloseEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          Object.setPrototypeOf(this, new.target.prototype);
          this.wasClean = Boolean(init && init.wasClean);
          this.code = init && init.code !== undefined ? Number(init.code) : 0;
          this.reason = init && init.reason !== undefined ? String(init.reason) : '';
        }
      };
    }
    if (typeof globalThis.CustomEvent !== 'function') {
      globalThis.CustomEvent = class CustomEvent extends globalThis.Event {
        constructor(type, init = {}) {
          if (arguments.length < 1) throw new TypeError('The "type" argument is required.');
          if (typeof type === 'symbol') throw new TypeError('Cannot convert a Symbol value to a string');
          super(String(type), init);
          const detailVal = init && typeof init === 'object' && 'detail' in init ? init.detail : null;
          Object.defineProperty(this, 'detail', {
            value: detailVal,
            writable: false,
            enumerable: true,
            configurable: true,
          });
        }
        get [Symbol.toStringTag]() { return 'CustomEvent'; }
      };
    }
    if (typeof globalThis.ProgressEvent !== 'function') {
      globalThis.ProgressEvent = class ProgressEvent extends globalThis.Event {
        constructor(type, init = {}) {
          super(type, init);
          this.lengthComputable = Boolean(init && init.lengthComputable);
          this.loaded = init && init.loaded !== undefined ? Number(init.loaded) : 0;
          this.total = init && init.total !== undefined ? Number(init.total) : 0;
        }
      };
    }

  };

  // ---- Lazy Wave F665: Performance* globals & Math.sumPrecise ----
  let _perfMathDone = false;
  out.initPerfMathGlobals = function initPerfMathGlobals() {
    if (_perfMathDone) return;
    _perfMathDone = true;
    for (const k of ['PerformanceEntry', 'PerformanceMark', 'PerformanceMeasure', 'PerformanceObserverEntryList', 'PerformanceObserver', 'PerformanceResourceTiming', 'PerformanceServerTiming', 'PerformanceTiming', 'Performance']) {
      const d = Object.getOwnPropertyDescriptor(globalThis, k);
      if (d && d.get) delete globalThis[k];
    }
    if (Math.sumPrecise && Math.sumPrecise.__home_lazy) delete Math.sumPrecise;
  if (typeof globalThis.PerformanceEntry !== 'function') {
    globalThis.PerformanceEntry = class PerformanceEntry {
      constructor(name = '', entryType = '', startTime = 0, duration = 0) {
        this.name = name; this.entryType = entryType; this.startTime = startTime; this.duration = duration;
      }
      toJSON() { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration }; }
    };
  }
  if (typeof globalThis.PerformanceMark !== 'function') {
    globalThis.PerformanceMark = class PerformanceMark extends globalThis.PerformanceEntry {
      constructor(name, opts = {}) {
        super(String(name), 'mark', opts && opts.startTime !== undefined ? Number(opts.startTime) : (globalThis.performance ? globalThis.performance.now() : 0), 0);
        this.detail = opts && 'detail' in opts ? opts.detail : null;
      }
    };
  }
  if (typeof globalThis.PerformanceMeasure !== 'function') {
    globalThis.PerformanceMeasure = class PerformanceMeasure extends globalThis.PerformanceEntry {
      constructor(name, startTime = 0, duration = 0, detail = null) {
        super(String(name), 'measure', startTime, duration);
        this.detail = detail;
      }
    };
  }
  if (typeof globalThis.PerformanceObserverEntryList !== 'function') {
    globalThis.PerformanceObserverEntryList = class PerformanceObserverEntryList {
      constructor(entries = []) { this._entries = entries; }
      getEntries() { return this._entries.slice(); }
      getEntriesByType(t) { return this._entries.filter(e => e.entryType === t); }
      getEntriesByName(n, t) { return this._entries.filter(e => e.name === n && (!t || e.entryType === t)); }
    };
  }
  if (typeof globalThis.PerformanceObserver !== 'function') {
    globalThis.PerformanceObserver = class PerformanceObserver {
      constructor(cb) { if (typeof cb !== 'function') throw new TypeError('callback must be a function'); this._cb = cb; }
      observe() {}
      disconnect() {}
      takeRecords() { return []; }
    };
    globalThis.PerformanceObserver.supportedEntryTypes = ['mark', 'measure', 'resource'];
  }
  if (typeof globalThis.PerformanceResourceTiming !== 'function') globalThis.PerformanceResourceTiming = class PerformanceResourceTiming extends globalThis.PerformanceEntry {};
  if (typeof globalThis.PerformanceServerTiming !== 'function') globalThis.PerformanceServerTiming = class PerformanceServerTiming { constructor(name = '', duration = 0, description = '') { this.name = name; this.duration = duration; this.description = description; } };
  if (typeof globalThis.PerformanceTiming !== 'function') globalThis.PerformanceTiming = class PerformanceTiming {};
  if (typeof globalThis.Performance !== 'function') globalThis.Performance = class Performance {};
  if (typeof Math.sumPrecise !== 'function') {
    Math.sumPrecise = function sumPrecise(items) {
      if (items === null || items === undefined || typeof items[Symbol.iterator] !== 'function') {
        throw new TypeError('Math.sumPrecise requires an iterable');
      }
      let sum = 0;
      let c = 0;
      let hasNegZero = true;
      let count = 0;
      for (const x of items) {
        if (typeof x !== 'number') throw new TypeError('Math.sumPrecise elements must be numbers');
        count++;
        if (!Object.is(x, -0)) hasNegZero = false;
        if (Number.isNaN(x)) return NaN;
        const t = sum + x;
        if (Math.abs(sum) >= Math.abs(x)) c += (sum - t) + x;
        else c += (x - t) + sum;
        sum = t;
      }
      if (count === 0 || hasNegZero) return -0;
      return sum + c;
    };
  }

  };

  // ---- Lazy Wave F665: node:domain ----
  let _domainDone = false;
  out.initDomain = function initDomain(domainMod, EventEmitter) {
    if (_domainDone || !domainMod) return domainMod;
    _domainDone = true;
    Object.defineProperty(builtins, 'domain', { value: domainMod, writable: true, enumerable: true, configurable: true });
    Object.defineProperty(builtins, 'node:domain', { value: domainMod, writable: true, enumerable: true, configurable: true });
    const domainStack = [];
    const syncActive = () => {
      const top = domainStack.length > 0 ? domainStack[domainStack.length - 1] : null;
      domainMod.active = top;
      if (builtins['node:domain']) builtins['node:domain'].active = top;
      if (typeof process !== 'undefined' && process) process.domain = top;
    };
    class CompatDomain extends EventEmitter {
      constructor() {
        super();
        this.members = [];
        this._disposed = false;
      }
      enter() {
        if (this._disposed) return;
        domainStack.push(this);
        syncActive();
      }
      exit() {
        const idx = domainStack.lastIndexOf(this);
        if (idx !== -1) domainStack.length = idx;
        syncActive();
      }
      add(emitter) {
        if (!emitter || (typeof emitter !== 'object' && typeof emitter !== 'function')) return;
        if (emitter.domain === this) return;
        if (emitter.domain) emitter.domain.remove(emitter);
        emitter.domain = this;
        this.members.push(emitter);
      }
      remove(emitter) {
        if (emitter && emitter.domain === this) emitter.domain = null;
        const idx = this.members.indexOf(emitter);
        if (idx !== -1) this.members.splice(idx, 1);
      }
      run(fn, ...args) {
        this.enter();
        try {
          return fn.apply(this, args);
        } catch (err) {
          this.exit();
          if (this.listenerCount('error') > 0) {
            this.emit('error', err);
          } else {
            throw err;
          }
        } finally {
          if (domainStack[domainStack.length - 1] === this) this.exit();
        }
      }
      bind(cb) {
        const self = this;
        return function(...args) {
          return self.run(cb, ...args);
        };
      }
      intercept(cb) {
        const self = this;
        return function(err, ...args) {
          if (err) {
            if (self.listenerCount('error') > 0) { self.emit('error', err); return; }
            throw err;
          }
          return self.run(cb, ...args);
        };
      }
      dispose() {
        if (this._disposed) return;
        this._disposed = true;
        this.emit('dispose');
        for (const m of this.members.slice()) this.remove(m);
        this.members.length = 0;
        this.exit();
      }
    }
    const createDomainFn = () => new CompatDomain();
    domainMod.Domain = CompatDomain;
    domainMod.create = createDomainFn;
    domainMod.createDomain = createDomainFn;
    domainMod._stack = domainStack;
    domainMod.active = null;
    if (builtins['node:domain']) {
      builtins['node:domain'].Domain = CompatDomain;
      builtins['node:domain'].create = createDomainFn;
      builtins['node:domain'].createDomain = createDomainFn;
      builtins['node:domain']._stack = domainStack;
      builtins['node:domain'].active = null;
    }

    return domainMod;
  };

  // ---- Lazy Wave F665: async_hooks.asyncWrapProviders ----
  let _asyncWrapProviders = null;
  out.getAsyncWrapProviders = function getAsyncWrapProviders() {
    if (_asyncWrapProviders) return _asyncWrapProviders;
    const asyncWrapProviders = Object.freeze(Object.assign(Object.create(null), {
      NONE: 0, DIRHANDLE: 1, DNSCHANNEL: 2, ELDHISTOGRAM: 3, FILEHANDLE: 4, FILEHANDLECLOSEREQ: 5,
      BLOBREADER: 6, FSEVENTWRAP: 7, FSREQCALLBACK: 8, FSREQPROMISE: 9, GETADDRINFOREQWRAP: 10,
      GETNAMEINFOREQWRAP: 11, HEAPSNAPSHOT: 12, HTTP2SESSION: 13, HTTP2STREAM: 14, HTTP2PING: 15,
      HTTP2SETTINGS: 16, HTTPINCOMINGMESSAGE: 17, HTTPCLIENTREQUEST: 18, JSSTREAM: 19, JSUDPWRAP: 20,
      MESSAGEPORT: 21, PIPECONNECTWRAP: 22, PIPESERVERWRAP: 23, PIPEWRAP: 24, PROCESSWRAP: 25,
      PROMISE: 26, QUERYWRAP: 27, QUIC_ENDPOINT: 28, QUIC_LOGSTREAM: 29, QUIC_PACKET: 30,
      QUIC_SESSION: 31, QUIC_STREAM: 32, SHUTDOWNWRAP: 33, SIGNALWRAP: 34, STATWATCHER: 35,
      STREAMPIPE: 36, TCPCONNECTWRAP: 37, TCPSERVERWRAP: 38, TCPWRAP: 39, TTYWRAP: 40,
      UDPSENDWRAP: 41, UDPWRAP: 42, SIGINTWATCHDOG: 43, WORKER: 44, WORKERHEAPSNAPSHOT: 45,
      WRITEWRAP: 46, ZLIB: 47, CHECKPRIMEREQUEST: 48, PBKDF2REQUEST: 49, KEYPAIRGENREQUEST: 50,
      KEYGENREQUEST: 51, KEYEXPORTREQUEST: 52, CIPHERREQUEST: 53, DERIVEBITSREQUEST: 54,
      HASHREQUEST: 55, RANDOMBYTESREQUEST: 56, RANDOMPRIMEREQUEST: 57, SCRYPTREQUEST: 58,
      SIGNREQUEST: 59, TLSWRAP: 60, VERIFYREQUEST: 61,
    }));
    builtins.async_hooks.asyncWrapProviders = asyncWrapProviders;
    if (builtins['node:async_hooks']) builtins['node:async_hooks'].asyncWrapProviders = asyncWrapProviders;

    _asyncWrapProviders = builtins.async_hooks && builtins.async_hooks.asyncWrapProviders;
    return _asyncWrapProviders;
  };


  out.initBunInternalForTesting = function initBunInternalForTesting() {
      // bun:internal-for-testing helpers (escapeRegExp, escapeRegExpForPackageNameMatching)
  {
    const target = builtins['bun:internal-for-testing'] || (builtins['bun:internal-for-testing'] = {});
    if (typeof target.escapeRegExp !== 'function') {
      target.escapeRegExp = function escapeRegExp(str) {
        return String(str).replace(/[\\^$*+?.()|[\]{}]/g, '\\$&').replace(/-/g, '\\x2d');
      };
    }
    if (typeof target.escapeRegExpForPackageNameMatching !== 'function') {
      target.escapeRegExpForPackageNameMatching = function escapeRegExpForPackageNameMatching(str) {
        return String(str).replace(/[\\^$+?.()|[\]{}]/g, '\\$&').replace(/\*/g, '.*').replace(/-/g, '\\x2d');
      };
    }
    if (typeof target.canonicalizeIP !== 'function') {
      target.canonicalizeIP = function canonicalizeIP(ip) {
        if (typeof ip !== 'string') return ip;
        const s = ip.trim();
        if (/^\d+\.\d+\.\d+\.\d+$/.test(s)) return s;
        if (!s.includes(':')) return s;
        let work = s.toLowerCase();
        // Handle embedded IPv4 suffix
        const v4Match = work.match(/^(.*:)(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
        if (v4Match) {
          const b1 = Number(v4Match[2]), b2 = Number(v4Match[3]), b3 = Number(v4Match[4]), b4 = Number(v4Match[5]);
          if (b1 <= 255 && b2 <= 255 && b3 <= 255 && b4 <= 255) {
            work = `${v4Match[1]}${((b1 << 8) | b2).toString(16)}:${((b3 << 8) | b4).toString(16)}`;
          }
        }
        const halves = work.split('::');
        if (halves.length > 2) return s;
        const left = halves[0] ? halves[0].split(':') : [];
        const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
        const missing = 8 - (left.length + right.length);
        if (missing < 0 || (halves.length === 1 && missing !== 0)) return s;
        const groups = [];
        for (let i = 0; i < left.length; i++) groups.push(parseInt(left[i], 16) & 0xffff);
        for (let i = 0; i < missing; i++) groups.push(0);
        for (let i = 0; i < right.length; i++) groups.push(parseInt(right[i], 16) & 0xffff);
        if (groups.length !== 8 || groups.some((g) => Number.isNaN(g))) return s;
        // IPv4-mapped IPv6 ::ffff:a.b.c.d
        if (groups[0] === 0 && groups[1] === 0 && groups[2] === 0 && groups[3] === 0 && groups[4] === 0 && groups[5] === 0xffff) {
          return `::ffff:${groups[6] >> 8}.${groups[6] & 0xff}.${groups[7] >> 8}.${groups[7] & 0xff}`;
        }
        // RFC 5952 longest run of >= 2 zero groups (first wins ties)
        let bestStart = -1, bestLen = 1;
        let curStart = -1, curLen = 0;
        for (let i = 0; i < 8; i++) {
          if (groups[i] === 0) {
            if (curStart === -1) curStart = i;
            curLen++;
            if (curLen > bestLen) { bestStart = curStart; bestLen = curLen; }
          } else {
            curStart = -1;
            curLen = 0;
          }
        }
        if (bestStart !== -1) {
          const pre = groups.slice(0, bestStart).map((g) => g.toString(16)).join(':');
          const post = groups.slice(bestStart + bestLen).map((g) => g.toString(16)).join(':');
          return `${pre}::${post}`;
        }
        return groups.map((g) => g.toString(16)).join(':');
      };
    }
  }


    return builtins['bun:internal-for-testing'];
  };

  let _osPriorityDone = false;
  out.initOsPriority = function initOsPriority() {
    if (_osPriorityDone) return;
    _osPriorityDone = true;
    if (!builtins.os) return;
    try { delete builtins.os.constants.priority; } catch {}
    try { delete builtins.os.constants.signals; } catch {}
    delete builtins.os.getPriority;
    delete builtins.os.setPriority;
    const osMod = builtins.os;
    const priorityConsts = Object.freeze({
      PRIORITY_LOW: 19,
      PRIORITY_BELOW_NORMAL: 10,
      PRIORITY_NORMAL: 0,
      PRIORITY_ABOVE_NORMAL: -7,
      PRIORITY_HIGH: -14,
      PRIORITY_HIGHEST: -20,
    });
    if (!osMod.constants) osMod.constants = {};
    if (!osMod.constants.priority) {
      try {
        osMod.constants.priority = priorityConsts;
      } catch {
        osMod.constants = Object.assign({}, osMod.constants, { priority: priorityConsts });
      }
    }
    if (!osMod.constants.signals) {
      const plat = typeof osMod.platform === 'function'
        ? osMod.platform()
        : (globalThis.process ? globalThis.process.platform : 'linux');
      const signalConsts = Object.freeze(
        plat === 'win32'
          ? {
              SIGHUP: 1, SIGINT: 2, SIGILL: 4, SIGABRT: 22, SIGFPE: 8,
              SIGKILL: 9, SIGSEGV: 11, SIGTERM: 15, SIGBREAK: 21, SIGWINCH: 28,
            }
          : plat === 'darwin'
            ? {
                SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5,
                SIGABRT: 6, SIGIOT: 6, SIGBUS: 10, SIGFPE: 8, SIGKILL: 9,
                SIGUSR1: 30, SIGSEGV: 11, SIGUSR2: 31, SIGPIPE: 13, SIGALRM: 14,
                SIGTERM: 15, SIGCHLD: 20, SIGCONT: 19, SIGSTOP: 17, SIGTSTP: 18,
                SIGTTIN: 21, SIGTTOU: 22, SIGURG: 16, SIGXCPU: 24, SIGXFSZ: 25,
                SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 23, SIGINFO: 29,
                SIGSYS: 12,
              }
            : {
                SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5,
                SIGABRT: 6, SIGIOT: 6, SIGBUS: 7, SIGFPE: 8, SIGKILL: 9,
                SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12, SIGPIPE: 13, SIGALRM: 14,
                SIGTERM: 15, SIGSTKFLT: 16, SIGCHLD: 17, SIGCONT: 18, SIGSTOP: 19,
                SIGTSTP: 20, SIGTTIN: 21, SIGTTOU: 22, SIGURG: 23, SIGXCPU: 24,
                SIGXFSZ: 25, SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 29,
                SIGPOLL: 29, SIGPWR: 30, SIGSYS: 31, SIGUNUSED: 31,
              }
      );
      try {
        osMod.constants.signals = signalConsts;
      } catch {
        osMod.constants = Object.assign({}, osMod.constants, { signals: signalConsts });
      }
    }
    const processPriorities = new Map();
    const makeOsSystemError = (syscall, code, msg, errno) => {
      const e = new Error(`A system error occurred: ${syscall} returned ${code} (${msg})`);
      e.name = 'SystemError';
      e.code = 'ERR_SYSTEM_ERROR';
      e.errno = errno;
      e.syscall = syscall;
      e.info = { errno, code, message: msg, syscall };
      return e;
    };
    if (typeof osMod.getPriority !== 'function') {
      osMod.getPriority = function getPriority(pid = 0) {
        if (typeof pid !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pid" argument must be of type number.', TypeError);
        if (!Number.isInteger(pid) || pid < -2147483648 || pid > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "pid" is out of range.', RangeError);
        const curPid = globalThis.process ? globalThis.process.pid : 0;
        if (pid < 0) {
          throw makeOsSystemError('uv_os_getpriority', 'ESRCH', 'no such process', -3);
        }
        const key = pid === 0 ? curPid : pid;
        if (pid !== 0 && pid !== curPid && !processPriorities.has(key)) {
          throw makeOsSystemError('uv_os_getpriority', 'ESRCH', 'no such process', -3);
        }
        return processPriorities.get(key) || 0;
      };
    }
    if (typeof osMod.setPriority !== 'function') {
      osMod.setPriority = function setPriority(pid, priority) {
        if (arguments.length === 1 || (priority === undefined && pid !== undefined)) {
          priority = pid;
          pid = 0;
        }
        if (pid === undefined) pid = 0;
        if (typeof pid !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pid" argument must be of type number.', TypeError);
        if (!Number.isInteger(pid) || pid < -2147483648 || pid > 2147483647) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "pid" is out of range.', RangeError);
        if (typeof priority !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "priority" argument must be of type number.', TypeError);
        if (!Number.isInteger(priority) || priority < -20 || priority > 19) throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "priority" is out of range. It must be >= -20 and <= 19.', RangeError);
        const curPid = globalThis.process ? globalThis.process.pid : 0;
        const key = pid === 0 ? curPid : pid;
        if (pid < 0 || (pid !== 0 && pid !== curPid)) {
          throw makeOsSystemError('uv_os_setpriority', 'ESRCH', 'no such process', -3);
        }
        processPriorities.set(key, priority);
      };
    }
    // Node.js defines [Symbol.toPrimitive] on os getter functions (`${os.hostname}`, `+os.totalmem`, etc.)

  };

  const _f91NormRangeAnd = (fn) => function(...args) {
    try {
      return fn.apply(this, args);
    } catch (err) {
      if (err && err.code === 'ERR_OUT_OF_RANGE' && typeof err.message === 'string') {
        if (err.message.includes(' && <= ')) {
          err.message = err.message.replace(' && <= ', ' and <= ');
        }
        if (/Received [+-]?\d+_\d+/.test(err.message)) {
          err.message = err.message.replace(/Received ([+-]?\d+(?:_\d+)+)/, (_, n) => `Received ${n.replace(/_/g, '')}`);
        }
      }
      throw err;
    }
  };

  let _f91BaseDone = false;
  out.initWaveF91CryptoBase = function initWaveF91CryptoBase() {
    if (_f91BaseDone) return;
    _f91BaseDone = true;
    if (!builtins.crypto) return;
    const cr = builtins.crypto;
    if (cr.__home_f91_orig) {
      for (const k of Object.keys(cr.__home_f91_orig)) {
        if (cr[k] && cr[k].__home_f91_lazy === true) cr[k] = cr.__home_f91_orig[k];
      }
      delete cr.__home_f91_orig;
    }
    for (const a of ['pseudoRandomBytes', 'prng', 'rng']) { try { delete cr[a]; } catch {} }
        const promisifyCustom = (builtins.util && builtins.util.promisify && builtins.util.promisify.custom) || Symbol.for('nodejs.util.promisify.custom');

    const normRangeAnd = (fn) => function(...args) {
      try {
        return fn.apply(this, args);
      } catch (err) {
        if (err && err.code === 'ERR_OUT_OF_RANGE' && typeof err.message === 'string') {
          if (err.message.includes(' && <= ')) {
            err.message = err.message.replace(' && <= ', ' and <= ');
          }
          if (/Received [+-]?\d+_\d+/.test(err.message)) {
            err.message = err.message.replace(/Received ([+-]?\d+(?:_\d+)+)/, (_, n) => `Received ${n.replace(/_/g, '')}`);
          }
        }
        throw err;
      }
    };
    if (typeof cr.randomBytes === 'function') cr.randomBytes = normRangeAnd(cr.randomBytes.bind(cr));
    for (const aliasName of ['pseudoRandomBytes', 'prng', 'rng']) {
      const fn = typeof cr[aliasName] === 'function'
        ? normRangeAnd(cr[aliasName].bind(cr))
        : (typeof cr.randomBytes === 'function' ? cr.randomBytes : null);
      if (fn) {
        try {
          Object.defineProperty(cr, aliasName, {
            value: fn,
            configurable: true,
            enumerable: false,
            writable: true,
          });
        } catch {}
      }
    }

  };

  out.applyWaveF91CryptoExt = function applyWaveF91CryptoExt(cApi) {
    if (typeof cApi.hash === 'function') {
      const origHash = cApi.hash.bind(cApi);
      const validHashEncs = new Set(['buffer', 'hex', 'base64', 'base64url', 'latin1', 'binary']);
      cApi.hash = function hash(algorithm, data, outputEncoding) {
        if (typeof algorithm !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "algorithm" argument must be of type string.', TypeError);
        }
        if (typeof data !== 'string' && !ArrayBuffer.isView(data)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView.', TypeError);
        }
        if (outputEncoding !== undefined && typeof outputEncoding !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "outputEncoding" argument must be of type string.', TypeError);
        }
        if (typeof outputEncoding === 'string' && !validHashEncs.has(outputEncoding)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'outputEncoding' is invalid. Received '${outputEncoding}'`, TypeError);
        }
        return origHash(algorithm, data, outputEncoding);
      };
    }
    if (typeof cApi.randomInt === 'function') cApi.randomInt = _f91NormRangeAnd(cApi.randomInt.bind(cApi));
    if (typeof cApi.randomFillSync === 'function') cApi.randomFillSync = _f91NormRangeAnd(cApi.randomFillSync.bind(cApi));
    const promisifyCustom = (builtins.util && builtins.util.promisify && builtins.util.promisify.custom) || Symbol.for('nodejs.util.promisify.custom');
    const normRangeAnd = _f91NormRangeAnd;
        const applyCryptoExtF91 = (cApi) => {
      if (typeof cApi.generateKeyPair === 'function' && !cApi.generateKeyPair[promisifyCustom]) {
        const origGenKeyPair = cApi.generateKeyPair;
        const customAsync = function generateKeyPairAsync(type, options) {
          return new Promise((resolve, reject) => {
            origGenKeyPair(type, options, (err, publicKey, privateKey) => {
              if (err) reject(err);
              else resolve({ publicKey, privateKey });
            });
          });
        };
        try {
          Object.defineProperty(cApi.generateKeyPair, promisifyCustom, {
            value: customAsync,
            configurable: true,
            enumerable: false,
            writable: true,
          });
        } catch {}
      }
      if (typeof cApi.randomFill === 'function') cApi.randomFill = normRangeAnd(cApi.randomFill.bind(cApi));
      if (typeof cApi.generatePrimeSync === 'function') cApi.generatePrimeSync = normRangeAnd(cApi.generatePrimeSync.bind(cApi));
      if (typeof cApi.generatePrime === 'function') cApi.generatePrime = normRangeAnd(cApi.generatePrime.bind(cApi));
      for (const fnName of ['createCipheriv', 'createDecipheriv']) {
        if (typeof cApi[fnName] === 'function') {
          const origFn = cApi[fnName].bind(cApi);
          const wrappedCipherFactory = function(...args) {
            const inst = origFn(...args);
            if (inst && typeof inst.update === 'function') {
              const origUpdate = inst.update.bind(inst);
              inst.update = function update(...uArgs) {
                try {
                  return origUpdate(...uArgs);
                } catch (err) {
                  if (err && typeof err.message === 'string' && /The argument 'outputEncoding' cannot be changed/.test(err.message)) {
                    err.message = 'Cannot change encoding';
                  }
                  throw err;
                }
              };
            }
            if (inst && typeof inst.final === 'function') {
              const origFinal = inst.final.bind(inst);
              inst.final = function final(...fArgs) {
                try {
                  return origFinal(...fArgs);
                } catch (err) {
                  if (err && typeof err.message === 'string' && /The argument 'outputEncoding' cannot be changed/.test(err.message)) {
                    err.message = 'Cannot change encoding';
                  }
                  throw err;
                }
              };
            }
            return inst;
          };
          try { Object.defineProperty(wrappedCipherFactory, 'name', { value: fnName, configurable: true }); } catch {}
          cApi[fnName] = wrappedCipherFactory;
        }
      }
    };

    applyCryptoExtF91(cApi);
  };

  out.applyWaveF91Dgram = function applyWaveF91Dgram(b) {
        if (b.dgram && typeof b.dgram.createSocket === 'function') {
      const dg = b.dgram;
      const origCreateSocket = dg.createSocket.bind(dg);
      const fmtDgRecv = (val) => {
        if (val === null) return ' Received null';
        if (val === undefined) return ' Received undefined';
        if (typeof val === 'string') return ` Received type string ('${val}')`;
        if (typeof val === 'number') return ` Received type number (${val})`;
        if (typeof val === 'boolean') return ` Received type boolean (${val})`;
        if (typeof val === 'symbol') return ` Received type symbol (${String(val)})`;
        if (typeof val === 'function') return ` Received function ${val.name}`;
        return ` Received an instance of ${(val && val.constructor && val.constructor.name) || 'Object'}`;
      };
      dg.createSocket = function createSocket(typeOrOpts, listener) {
        if (typeOrOpts && typeof typeOrOpts === 'object') {
          if (typeOrOpts.lookup !== undefined && typeof typeOrOpts.lookup !== 'function') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "lookup" argument must be of type function.${fmtDgRecv(typeOrOpts.lookup)}`, TypeError);
          }
          if (typeOrOpts.lookup === undefined && b.dns && typeof b.dns.lookup === 'function') {
            const patched = Object.assign({}, typeOrOpts, {
              lookup(host, opts, cb) {
                return b.dns.lookup(host, opts, cb);
              },
            });
            return origCreateSocket(patched, listener);
          }
        }
        return origCreateSocket(typeOrOpts, listener);
      };
    }

  };


  let _ws10Loaded = false;
  out.initWebStreamExtras = function initWebStreamExtras() {
    if (_ws10Loaded) return;
    _ws10Loaded = true;
      // ---- 10. Web Streams: pipeTo, pipeThrough, tee, blob/bytes/text/json/arrayBuffer ----
  if (typeof globalThis.ReadableStream === 'function') {
    const RSProto = globalThis.ReadableStream.prototype;
    if (typeof RSProto.pipeTo !== 'function') {
      RSProto.pipeTo = async function pipeTo(dest, options = {}) {
        if (!dest || typeof dest.getWriter !== 'function') {
          throw new TypeError('pipeTo requires a WritableStream destination');
        }
        const reader = this.getReader();
        if (reader && reader.closed && typeof reader.closed.catch === 'function') reader.closed.catch(() => {});
        const writer = dest.getWriter();
        const { preventClose = false, preventAbort = false, preventCancel = false, signal } = options || {};
        if (signal && signal.aborted) {
          const reason = signal.reason !== undefined ? signal.reason : new DOMException('The operation was aborted.', 'AbortError');
          if (!preventCancel) try { await reader.cancel(reason); } catch {}
          if (!preventAbort) try { await writer.abort(reason); } catch {}
          reader.releaseLock();
          writer.releaseLock();
          throw reason;
        }
        let aborted = false;
        let abortReason;
        let rejectAbort = null;
        let abortPromise = null;
        const onAbort = () => {
          aborted = true;
          abortReason = signal.reason !== undefined ? signal.reason : new DOMException('The operation was aborted.', 'AbortError');
          if (rejectAbort) {
            const rej = rejectAbort;
            rejectAbort = null;
            rej(abortReason);
          }
        };
        if (signal && typeof signal.addEventListener === 'function') {
          abortPromise = new Promise((_, rej) => { rejectAbort = rej; });
          abortPromise.catch(() => {});
          signal.addEventListener('abort', onAbort, { once: true });
        }
        try {
          while (true) {
            if (aborted) throw abortReason;
            const readP = reader.read();
            if (abortPromise) readP.catch(() => {});
            const { done, value } = await (abortPromise ? Promise.race([readP, abortPromise]) : readP);
            if (aborted) throw abortReason;
            if (done) break;
            const writeP = writer.write(value);
            if (abortPromise) writeP.catch(() => {});
            await (abortPromise ? Promise.race([writeP, abortPromise]) : writeP);
          }
          if (!preventClose) await writer.close();
        } catch (err) {
          if (!preventCancel) try { await reader.cancel(err); } catch {}
          if (!preventAbort) try { await writer.abort(err); } catch {}
          throw err;
        } finally {
          rejectAbort = null;
          if (signal && typeof signal.removeEventListener === 'function') {
            signal.removeEventListener('abort', onAbort);
          }
          try { reader.releaseLock(); } catch {}
          try { writer.releaseLock(); } catch {}
        }
      };
    }
    if (typeof RSProto.pipeThrough !== 'function') {
      RSProto.pipeThrough = function pipeThrough(transform, options) {
        if (!transform || !transform.writable || !transform.readable) {
          throw new TypeError('pipeThrough requires a TransformStream with readable and writable');
        }
        this.pipeTo(transform.writable, options).catch(() => {});
        return transform.readable;
      };
    }
    if (typeof RSProto.values !== 'function') {
      RSProto.values = function values(options) {
        const preventCancel = Boolean(options && options.preventCancel);
        const reader = this.getReader();
        if (reader && reader.closed && typeof reader.closed.catch === 'function') reader.closed.catch(() => {});
        let finished = false;
        return {
          async next() {
            if (finished) return { value: undefined, done: true };
            try {
              const step = await reader.read();
              if (step.done) {
                finished = true;
                try { reader.releaseLock(); } catch {}
                return { value: undefined, done: true };
              }
              return { value: step.value, done: false };
            } catch (err) {
              finished = true;
              try { reader.releaseLock(); } catch {}
              throw err;
            }
          },
          async return(value) {
            if (!finished) {
              finished = true;
              if (!preventCancel) {
                try { await reader.cancel(value); } catch {}
              }
              try { reader.releaseLock(); } catch {}
            }
            return { value, done: true };
          },
          [Symbol.asyncIterator]() { return this; },
        };
      };
    }
    if (typeof RSProto[Symbol.asyncIterator] !== 'function') {
      RSProto[Symbol.asyncIterator] = function asyncIterator() {
        return this.values();
      };
    }
    if (typeof RSProto.tee !== 'function') {
      RSProto.tee = function tee() {
        const reader = this.getReader();
        let closed = false;
        let reading = false;
        let c1, c2;
        let cancel1 = false, cancel2 = false;
        async function pull() {
          if (reading || closed) return;
          reading = true;
          try {
            const { done, value } = await reader.read();
            if (done) {
              closed = true;
              if (!cancel1) try { c1.close(); } catch {}
              if (!cancel2) try { c2.close(); } catch {}
              return;
            }
            if (!cancel1) c1.enqueue(value);
            if (!cancel2) c2.enqueue(value);
          } catch (err) {
            closed = true;
            if (!cancel1) try { c1.error(err); } catch {}
            if (!cancel2) try { c2.error(err); } catch {}
          } finally {
            reading = false;
          }
        }
        const r1 = new globalThis.ReadableStream({
          start(c) { c1 = c; },
          pull,
          cancel(reason) { cancel1 = true; if (cancel2) return reader.cancel(reason); },
        });
        const r2 = new globalThis.ReadableStream({
          start(c) { c2 = c; },
          pull,
          cancel(reason) { cancel2 = true; if (cancel1) return reader.cancel(reason); },
        });
        return [r1, r2];
      };
    }
    async function collectStreamBytes(rs) {
      const reader = rs.getReader();
      const chunks = [];
      let total = 0;
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          const u8 = value instanceof Uint8Array
            ? value
            : ArrayBuffer.isView(value)
              ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
              : typeof value === 'string'
                ? new TextEncoder().encode(value)
                : new Uint8Array(value);
          chunks.push(u8);
          total += u8.byteLength;
        }
      } finally {
        if (!stream || !stream.__homeBodyWatched) {
          try { reader.releaseLock(); } catch {}
        }
      }
      const out = new Uint8Array(total);
      let off = 0;
      for (const c of chunks) { out.set(c, off); off += c.byteLength; }
      return out;
    }
    if (typeof RSProto.bytes !== 'function') RSProto.bytes = function bytes() { return collectStreamBytes(this); };
    if (typeof RSProto.arrayBuffer !== 'function') RSProto.arrayBuffer = async function arrayBuffer() { const b = await collectStreamBytes(this); return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength); };
    if (typeof RSProto.text !== 'function') RSProto.text = async function text() { return new TextDecoder().decode(await collectStreamBytes(this)); };
    if (typeof RSProto.json !== 'function') RSProto.json = async function json() { return JSON.parse(await this.text()); };
    if (typeof RSProto.blob !== 'function') RSProto.blob = async function blob() { return new Blob([await collectStreamBytes(this)]); };
  }


  };


  let _byobLoaded = false;
  out.initByobReadableStream = function initByobReadableStream() {
    if (_byobLoaded) return;
    _byobLoaded = true;
      if (typeof globalThis.ReadableStream === 'function' && !globalThis.ReadableStream.__home_byte_stream_wrapped) {
    const NativeRS = globalThis.ReadableStream;
    const kIsByteStream = Symbol('kIsByteStream');
    const kByobStateSym = Symbol('kByobStateSym');
    const kByobInner = Symbol('kByobInner');
    const kByobLeftover = Symbol('kByobLeftover');
    const kByobReleased = Symbol('kByobReleased');

    class ReadableStreamBYOBRequest {
      constructor(view, respondFn, respondWithNewViewFn) {
        this._view = view;
        this._respond = respondFn;
        this._respondWithNewView = respondWithNewViewFn;
      }
      get view() {
        if (!(this instanceof ReadableStreamBYOBRequest)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type ReadableStreamBYOBRequest', TypeError);
        }
        return this._view;
      }
      respond(bytesWritten) {
        if (!(this instanceof ReadableStreamBYOBRequest)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type ReadableStreamBYOBRequest', TypeError);
        }
        if (this._view === null) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: BYOB request has already been responded to', TypeError);
        }
        if (typeof bytesWritten !== 'number' || !Number.isInteger(bytesWritten) || bytesWritten < 0) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'bytesWritten must be a non-negative integer', RangeError);
        }
        const v = this._view;
        this._view = null;
        this._respond(bytesWritten, v);
      }
      respondWithNewView(view) {
        if (!(this instanceof ReadableStreamBYOBRequest)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type ReadableStreamBYOBRequest', TypeError);
        }
        if (this._view === null) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: BYOB request has already been responded to', TypeError);
        }
        if (!ArrayBuffer.isView(view)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must be an instance of ArrayBufferView.', TypeError);
        }
        this._view = null;
        this._respondWithNewView(view);
      }
    }

    class ReadableByteStreamController {
      constructor(innerCtrl, byobState) {
        this._inner = innerCtrl;
        this._byobState = byobState;
      }
      get byobRequest() { return this._byobState.currentRequest; }
      get desiredSize() { return this._inner.desiredSize; }
      enqueue(chunk) {
        if (this._byobState.closed) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: Controller is already closed', TypeError);
        }
        if (!ArrayBuffer.isView(chunk)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be an instance of ArrayBufferView.', TypeError);
        }
        const copy = new Uint8Array(chunk.byteLength);
        copy.set(new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength));
        this._inner.enqueue(copy);
      }
      close() {
        if (this._byobState.closed) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: Controller is already closed', TypeError);
        }
        this._byobState.closed = true;
        this._inner.close();
      }
      error(e) {
        this._byobState.closed = true;
        this._inner.error(e);
      }
    }

    class ReadableStreamBYOBReader {
      constructor(stream) {
        if (!stream || typeof stream.getReader !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'ReadableStreamBYOBReader requires a ReadableStream', TypeError);
        }
        if (!stream[kIsByteStream]) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'Cannot create a BYOB reader for a non-byte ReadableStream', TypeError);
        }
        this[kByobInner] = NativeRS.prototype.getReader.call(stream);
        this[kByobLeftover] = null;
        this[kByobReleased] = false;
        this._readChain = Promise.resolve();
        this._stream = stream;
      }
      get closed() { return this[kByobInner].closed; }
      read(view) {
        if (this[kByobReleased]) {
          return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Invalid state: Reader is released', TypeError));
        }
        if (!ArrayBuffer.isView(view)) {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must be an instance of ArrayBufferView.', TypeError));
        }
        if (view.byteLength === 0) {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "view" argument must have a non-zero byteLength.', TypeError));
        }
        const doRead = async () => {
          if (this[kByobReleased]) {
            throw nodeErr('ERR_INVALID_STATE', 'Invalid state: Reader is released', TypeError);
          }
          const ViewCtor = view.constructor;
          const dst = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
          let chunk = this[kByobLeftover];
          this[kByobLeftover] = null;
          if (!chunk || chunk.byteLength === 0) {
            const st = this._stream && this._stream[kByobStateSym];
            if (st) st.pendingReadView = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
            let r;
            try {
              if (st && typeof st.deferredPull === 'function') {
                const runDeferred = st.deferredPull;
                st.deferredPull = null;
                await runDeferred();
              }
              r = await this[kByobInner].read();
            } finally {
              if (st) st.pendingReadView = null;
            }
            if (r.done) {
              return {
                done: true,
                value: ViewCtor === DataView
                  ? new DataView(view.buffer, view.byteOffset, 0)
                  : new ViewCtor(view.buffer, view.byteOffset, 0),
              };
            }
            const raw = r.value;
            chunk = raw instanceof Uint8Array
              ? raw
              : (ArrayBuffer.isView(raw) ? new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength) : new Uint8Array(raw));
          }
          const elemSize = ViewCtor.BYTES_PER_ELEMENT || 1;
          const avail = Math.min(dst.byteLength, chunk.byteLength);
          const toCopy = avail - (avail % elemSize);
          if (toCopy > 0) {
            dst.set(chunk.subarray(0, toCopy), 0);
          }
          if (toCopy < chunk.byteLength) {
            this[kByobLeftover] = chunk.subarray(toCopy);
          }
          const outView = ViewCtor === DataView
            ? new DataView(view.buffer, view.byteOffset, toCopy)
            : new ViewCtor(view.buffer, view.byteOffset, toCopy / elemSize);
          return { done: false, value: outView };
        };
        const p = this._readChain.then(doRead, doRead);
        this._readChain = p.catch(() => {});
        return p;
      }
      cancel(reason) {
        if (this[kByobReleased]) {
          return Promise.reject(nodeErr('ERR_INVALID_STATE', 'Invalid state: Reader is released', TypeError));
        }
        this[kByobLeftover] = null;
        return this[kByobInner].cancel(reason);
      }
      releaseLock() {
        if (this[kByobReleased]) return;
        this[kByobReleased] = true;
        this[kByobLeftover] = null;
        try { this[kByobInner].releaseLock(); } catch {}
      }
    }

    function WrappedReadableStream(underlyingSource, strategy) {
      if (!(this instanceof WrappedReadableStream)) {
        throw new TypeError("Class constructor ReadableStream cannot be invoked without 'new'");
      }
      const ALS = builtins.async_hooks && builtins.async_hooks.AsyncLocalStorage;
      const bindAls = (fn, selfObj) => {
        if (typeof fn !== 'function') return fn;
        if (ALS && typeof ALS.bind === 'function') {
          const bound = ALS.bind(fn);
          return function(...a) { return bound.apply(selfObj, a); };
        }
        return fn.bind(selfObj);
      };
      if (underlyingSource && typeof underlyingSource === 'object' && underlyingSource.type === 'direct') {
        const directStart = bindAls(underlyingSource.start, underlyingSource);
        const directPull = bindAls(underlyingSource.pull, underlyingSource);
        const directCancel = bindAls(underlyingSource.cancel, underlyingSource);
        let directCtrl = null;
        let closed = false;
        const makeDirectCtrl = (c) => ({
          write(chunk) {
            if (closed) return 0;
            const u8 = typeof chunk === 'string'
              ? Buffer.from(chunk, 'utf8')
              : (ArrayBuffer.isView(chunk) ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), 'utf8'));
            c.enqueue(u8);
            return u8.byteLength;
          },
          flush() { return 0; },
          end(chunk) {
            if (chunk !== undefined) this.write(chunk);
            if (!closed) { closed = true; try { c.close(); } catch {} }
            return 0;
          },
          close() {
            if (!closed) { closed = true; try { c.close(); } catch {} }
          },
          error(err) {
            closed = true;
            try { c.error(err); } catch {}
          },
        });
        const directSource = {
          start(c) {
            directCtrl = makeDirectCtrl(c);
            if (typeof directStart === 'function') return directStart(directCtrl);
          },
          pull(c) {
            if (!directCtrl) directCtrl = makeDirectCtrl(c);
            if (typeof directPull === 'function') return directPull(directCtrl);
          },
          cancel(reason) {
            closed = true;
            if (typeof directCancel === 'function') return directCancel(reason);
          },
        };
        return arguments.length <= 1 ? new NativeRS(directSource) : new NativeRS(directSource, strategy);
      }
      if (underlyingSource && typeof underlyingSource === 'object' && underlyingSource.type === 'bytes') {
        if (strategy && typeof strategy === 'object' && strategy.size !== undefined) {
          throw new RangeError('A byte stream queuing strategy cannot have a size() function');
        }
        const byteStart = bindAls(underlyingSource.start, underlyingSource);
        const bytePull = bindAls(underlyingSource.pull, underlyingSource);
        const byteCancel = bindAls(underlyingSource.cancel, underlyingSource);
        const byobState = {
          currentRequest: null,
          closed: false,
          pendingReadView: null,
          startPromise: null,
          pullChain: Promise.resolve(),
        };
        let byteCtrl = null;
        const autoSize = underlyingSource.autoAllocateChunkSize;
        if (autoSize !== undefined && (!Number.isInteger(autoSize) || autoSize <= 0)) {
          throw new RangeError('autoAllocateChunkSize must be a positive integer');
        }
        const innerStrategy = strategy && typeof strategy === 'object' && strategy.highWaterMark !== undefined
          ? { highWaterMark: Number(strategy.highWaterMark) }
          : { highWaterMark: 0 };
        const rs = new NativeRS({
          start(c) {
            byteCtrl = new ReadableByteStreamController(c, byobState);
            if (typeof byteStart === 'function') {
              const res = byteStart(byteCtrl);
              byobState.startPromise = Promise.resolve(res);
              return res;
            }
          },
          pull(c) {
            if (!byteCtrl) byteCtrl = new ReadableByteStreamController(c, byobState);
            const runPull = () => {
              const reqView = byobState.pendingReadView || (autoSize ? new Uint8Array(autoSize) : null);
              byobState.pendingReadView = null;
              const exec = async () => {
                if (byobState.startPromise) {
                  await byobState.startPromise;
                  byobState.startPromise = null;
                }
                if (byobState.closed) return;
                if (reqView) {
                  byobState.currentRequest = new ReadableStreamBYOBRequest(
                    reqView,
                    (bytesWritten, v) => {
                      byobState.currentRequest = null;
                      if (bytesWritten > 0) c.enqueue(v.slice(0, bytesWritten));
                    },
                    (newView) => {
                      byobState.currentRequest = null;
                      const b = new Uint8Array(newView.buffer, newView.byteOffset, newView.byteLength);
                      if (b.byteLength > 0) c.enqueue(b.slice());
                    },
                  );
                }
                if (typeof bytePull === 'function') {
                  await bytePull(byteCtrl);
                }
              };
              const next = byobState.pullChain.then(exec, exec);
              byobState.pullChain = next.catch(() => {});
              return next;
            };
            if (!byobState.pendingReadView && !autoSize) {
              byobState.deferredPull = runPull;
              return;
            }
            return runPull();
          },
          cancel(reason) {
            byobState.closed = true;
            if (typeof byteCancel === 'function') return byteCancel(reason);
          },
        }, innerStrategy);
        rs[kIsByteStream] = true;
        rs[kByobStateSym] = byobState;
        return rs;
      }
      if (underlyingSource && typeof underlyingSource === 'object' && ALS && typeof ALS.bind === 'function' &&
          (typeof underlyingSource.start === 'function' || typeof underlyingSource.pull === 'function' || typeof underlyingSource.cancel === 'function')) {
        const wrappedSource = Object.assign({}, underlyingSource);
        if (typeof underlyingSource.start === 'function') wrappedSource.start = bindAls(underlyingSource.start, underlyingSource);
        if (typeof underlyingSource.pull === 'function') wrappedSource.pull = bindAls(underlyingSource.pull, underlyingSource);
        if (typeof underlyingSource.cancel === 'function') wrappedSource.cancel = bindAls(underlyingSource.cancel, underlyingSource);
        return arguments.length === 1 ? new NativeRS(wrappedSource) : new NativeRS(wrappedSource, strategy);
      }
      return arguments.length === 0 ? new NativeRS() : (arguments.length === 1 ? new NativeRS(underlyingSource) : new NativeRS(underlyingSource, strategy));
    }
    WrappedReadableStream.prototype = NativeRS.prototype;
    Object.setPrototypeOf(WrappedReadableStream, NativeRS);
    const origGetReader = NativeRS.prototype.getReader;
    NativeRS.prototype.getReader = function getReader(options) {
      if (options !== undefined) {
        if (options === null || typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options.mode !== undefined) {
          if (options.mode === 'byob') {
            return new ReadableStreamBYOBReader(this);
          }
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.mode' is invalid. Received '${options.mode}'`, TypeError);
        }
      }
      const reader = origGetReader.apply(this, arguments);
      if (reader && reader.closed && typeof reader.closed.catch === 'function') {
        reader.closed.catch(() => {});
      }
      return reader;
    };
    Object.defineProperty(WrappedReadableStream, '__home_byte_stream_wrapped', { value: true });

    let DefaultReaderCtor = globalThis.ReadableStreamDefaultReader;
    if (typeof DefaultReaderCtor !== 'function') {
      try {
        const tmpR = new NativeRS().getReader();
        if (tmpR && tmpR.constructor && tmpR.constructor !== Object) {
          DefaultReaderCtor = tmpR.constructor;
          globalThis.ReadableStreamDefaultReader = DefaultReaderCtor;
        }
        tmpR.releaseLock();
      } catch {}
    }

    try { Object.defineProperty(WrappedReadableStream, 'name', { value: 'ReadableStream', configurable: true }); } catch {}
    globalThis.ReadableStream = WrappedReadableStream;
    globalThis.ReadableStreamBYOBReader = ReadableStreamBYOBReader;
    globalThis.ReadableStreamBYOBRequest = ReadableStreamBYOBRequest;
    globalThis.ReadableByteStreamController = ReadableByteStreamController;
    const webExtras = {
      ReadableStream: WrappedReadableStream,
      ReadableStreamBYOBReader,
      ReadableStreamBYOBRequest,
      ReadableByteStreamController,
    };
    if (typeof DefaultReaderCtor === 'function') webExtras.ReadableStreamDefaultReader = DefaultReaderCtor;
    if (builtins['stream/web']) Object.assign(builtins['stream/web'], webExtras);
    if (builtins['node:stream/web'] && builtins['node:stream/web'] !== builtins['stream/web']) {
      Object.assign(builtins['node:stream/web'], webExtras);
    }
    for (const bName of ['ReadableStreamBYOBReader', 'ReadableStreamBYOBRequest', 'ReadableByteStreamController']) {
      const cls = globalThis[bName];
      if (cls && cls.prototype) {
        try {
          Object.defineProperty(cls.prototype, Symbol.toStringTag, {
            configurable: true, enumerable: false, value: bName, writable: false,
          });
        } catch {}
      }
    }
    if (ReadableStreamBYOBReader.prototype && typeof ReadableStreamBYOBReader.prototype.releaseLock === 'function' && !ReadableStreamBYOBReader.prototype.releaseLock.__home_closed_handled) {
      const origRl = ReadableStreamBYOBReader.prototype.releaseLock;
      const wrappedRl = function releaseLock() {
        const res = origRl.apply(this, arguments);
        try { const c = this && this.closed; if (c && typeof c.catch === 'function') c.catch(() => {}); } catch {}
        return res;
      };
      try { Object.defineProperty(wrappedRl, '__home_closed_handled', { value: true }); } catch {}
      Object.defineProperty(ReadableStreamBYOBReader.prototype, 'releaseLock', { value: wrappedRl, writable: true, enumerable: true, configurable: true });
    }
  }

  };


  let _rrCompatApplied = false;
  out.applyReqRespCompat = function applyReqRespCompat(attachBodyConsumers) {
    if (_rrCompatApplied) return;
    _rrCompatApplied = true;
  // ---- 12. Request ReadableStream body without requiring explicit duplex ----
  if (typeof globalThis.Request === 'function') {
    const OrigRequest = globalThis.Request;
    const WrappedRequest = function Request(input, init) {
      if (init && typeof init === 'object' && init.body instanceof globalThis.ReadableStream && init.duplex === undefined) {
        init = Object.assign({}, init, { duplex: 'half' });
      }
      return new OrigRequest(input, init);
    };
    WrappedRequest.prototype = OrigRequest.prototype;
    Object.setPrototypeOf(WrappedRequest, OrigRequest);
    globalThis.Request = WrappedRequest;
  }

  if (typeof globalThis.Response === 'function' && globalThis.Response.prototype) {
    const respProto = globalThis.Response.prototype;
    const origBodyDesc = Object.getOwnPropertyDescriptor(respProto, 'body');
    if (origBodyDesc && typeof origBodyDesc.get === 'function') {
      Object.defineProperty(respProto, 'body', {
        configurable: true,
        enumerable: true,
        get() {
          if (this._homeCachedBody !== undefined) return this._homeCachedBody;
          const b = origBodyDesc.get.call(this);
          if (b && typeof b === 'object') {
            b._homeOwnerResp = this;
            attachBodyConsumers(b);
          }
          this._homeCachedBody = b;
          return b;
        },
      });
    }
    for (const m of ['arrayBuffer', 'text', 'json', 'blob', 'bytes']) {
      const origM = respProto[m];
      if (typeof origM === 'function') {
        respProto[m] = function() {
          this._homeBodyConsumed = true;
          if (this._homeCachedBody && typeof this._homeCachedBody === 'object') {
            this._homeCachedBody._homeBodyConsumed = true;
          }
          return origM.apply(this, arguments);
        };
      }
    }
  }

  };


  out.initBunCsrf = function initBunCsrf(bunTarget) {
    if (!bunTarget.CSRF && builtins.crypto) {
      let csrfObj = null;
      const getCsrf = () => {
        if (!csrfObj) csrfObj = builtins._ensureMiscExt().createCsrf();
        return csrfObj;
      };
      Object.defineProperty(bunTarget, 'CSRF', {
        get: getCsrf,
        set(v) { Object.defineProperty(bunTarget, 'CSRF', { value: v, writable: true, enumerable: true, configurable: true }); },
        enumerable: true,
        configurable: true,
      });
      if (builtins.bun && typeof builtins.bun === 'object' && builtins.bun !== bunTarget) {
        Object.defineProperty(builtins.bun, 'CSRF', {
          get: getCsrf,
          set(v) { Object.defineProperty(builtins.bun, 'CSRF', { value: v, writable: true, enumerable: true, configurable: true }); },
          enumerable: true,
          configurable: true,
        });
      }
    }

  };

  out.initObjectUrls = function initObjectUrls() {
  // URL.createObjectURL / URL.revokeObjectURL / buffer.resolveObjectURL
  if (typeof globalThis.URL === 'function' && builtins.crypto) {
    const objectURLStore = new Map();
    if (typeof globalThis.URL.createObjectURL !== 'function') {
      globalThis.URL.createObjectURL = function createObjectURL(blob) {
        if (!blob || typeof blob !== 'object' || typeof blob.arrayBuffer !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "obj" argument must be an instance of Blob.', TypeError);
        }
        const id = `blob:nodedata:${builtins.crypto.randomUUID()}`;
        objectURLStore.set(id, blob);
        return id;
      };
    }
    if (typeof globalThis.URL.revokeObjectURL !== 'function') {
      globalThis.URL.revokeObjectURL = function revokeObjectURL(url) {
        if (arguments.length < 1) {
          throw nodeErr('ERR_MISSING_ARGS', 'The "id" argument must be specified', TypeError);
        }
        objectURLStore.delete(String(url));
      };
    }
    if (builtins.url && builtins.url.URL) {
      builtins.url.URL.createObjectURL = globalThis.URL.createObjectURL;
      builtins.url.URL.revokeObjectURL = globalThis.URL.revokeObjectURL;
    }
    if (builtins.buffer && typeof builtins.buffer.resolveObjectURL !== 'function') {
      builtins.buffer.resolveObjectURL = function resolveObjectURL(id) {
        if (typeof id !== 'string') return undefined;
        return objectURLStore.get(id);
      };
    }
  }


  };


  let _procPosixDone = false;
  out.initProcessPosixHelpers = function initProcessPosixHelpers(p, origUmask, origKill) {
    if (_procPosixDone) return;
    _procPosixDone = true;
    for (const fnName of ['getuid', 'geteuid', 'getgid', 'getegid', 'getgroups', 'resourceUsage', '_kill']) {
      if (p[fnName] && p[fnName].__homeLazyPosix) delete p[fnName];
    }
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
    const fmtProcVal = (val) => {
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
    let currentUmask = 0o022;
    {
      p.umask = function umask(mask) {
        if (mask === undefined) {
          return origUmask ? origUmask() : currentUmask;
        }
        let n;
        if (typeof mask === 'string') {
          if (!/^[0-7]+$/.test(mask)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'mask' is invalid. Received '${mask}'`, TypeError);
          }
          n = parseInt(mask, 8);
        } else if (typeof mask === 'number') {
          if (!Number.isInteger(mask) || mask < 0 || mask > 0xffffffff) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "mask" is out of range. Received ${mask}`, RangeError);
          }
          n = mask;
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "mask" argument must be of type number or string.${fmtProcVal(mask)}`, TypeError);
        }
        const masked = n & 0o777;
        if (origUmask) {
          return origUmask(masked);
        }
        const prev = currentUmask;
        currentUmask = masked;
        return prev;
      };
    }
    {
  
          if (typeof p._kill !== 'function') {
        p._kill = function _kill(pid, sig) {
          if (origKill) return origKill(pid, sig);
          return 0;
        };
      }
      const sigConsts = (builtins.os && builtins.os.constants && builtins.os.constants.signals) || {
        SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGIOT: 6,
        SIGBUS: 10, SIGFPE: 8, SIGKILL: 9, SIGUSR1: 30, SIGSEGV: 11, SIGUSR2: 31,
        SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15, SIGCHLD: 20, SIGCONT: 19, SIGSTOP: 17,
        SIGTSTP: 18, SIGTTIN: 21, SIGTTOU: 22, SIGURG: 16, SIGXCPU: 24, SIGXFSZ: 25,
        SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 23, SIGINFO: 29, SIGSYS: 12,
      };
      const validSigNums = new Set(Object.values(sigConsts));
      p.kill = function kill(pid, signal) {
        let numPid;
        if (typeof pid === 'number') {
          if (!Number.isFinite(pid)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "pid" argument must be of type number.${fmtProcVal(pid)}`, TypeError);
          }
          numPid = pid;
        } else if (typeof pid === 'string' && /^[+-]?\d+$/.test(pid)) {
          numPid = Number(pid);
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "pid" argument must be of type number.${fmtProcVal(pid)}`, TypeError);
        }
        let sigNum;
        if (signal === undefined) {
          sigNum = sigConsts.SIGTERM || 15;
        } else if (typeof signal === 'number') {
          if (!Number.isInteger(signal) || signal < 0 || (signal !== 0 && !validSigNums.has(signal))) {
            const err = new Error('kill() failed: EINVAL: Invalid argument');
            err.name = 'SystemError';
            err.code = 'EINVAL';
            throw err;
          }
          sigNum = signal;
        } else if (typeof signal === 'string') {
          if (/^\d+$/.test(signal)) {
            const n = Number(signal);
            if (n !== 0 && !validSigNums.has(n)) {
              const err = new Error('kill() failed: EINVAL: Invalid argument');
              err.name = 'SystemError';
              err.code = 'EINVAL';
              throw err;
            }
            sigNum = n;
          } else if (Object.prototype.hasOwnProperty.call(sigConsts, signal)) {
            sigNum = sigConsts[signal];
          } else {
            throw nodeErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${signal}`, TypeError);
          }
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "signal" argument must be of type number or string.${fmtProcVal(signal)}`, TypeError);
        }
        if (numPid === p.pid && sigNum !== 0) {
          let sigName = (typeof signal === 'string' && Object.prototype.hasOwnProperty.call(sigConsts, signal)) ? signal : null;
          if (!sigName) {
            for (const k of Object.keys(sigConsts)) {
              if (sigConsts[k] === sigNum) { sigName = k; break; }
            }
          }
          if ((sigName === 'SIGUSR1' || sigName === 'SIGUSR2') && typeof p.listenerCount === 'function' && p.listenerCount(sigName) > 0) {
            const sched = typeof globalThis.setImmediate === 'function' ? globalThis.setImmediate : (fn) => setTimeout(fn, 0);
            sched(() => {
              if (typeof p.listenerCount === 'function' && p.listenerCount(sigName) > 0 && typeof p.emit === 'function') {
                p.emit(sigName, sigName);
              }
            });
            return true;
          }
        }
        const r = p._kill(numPid, sigNum);
        if (typeof r === 'number' && r < 0) {
          const code = r === -3 ? 'ESRCH' : (r === -1 ? 'EPERM' : 'EINVAL');
          const msg = code === 'EINVAL'
            ? 'kill() failed: EINVAL: Invalid argument'
            : `kill ${code}`;
          const err = new Error(msg);
          if (code === 'EINVAL') err.name = 'SystemError';
          err.code = code;
          err.errno = r;
          err.syscall = 'kill';
          throw err;
        }
        return true;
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

  };

  out.initNodeConsole = function initNodeConsole(utilMod) {
    function NodeConsole(stdoutOrOpts, stderr, ignoreErrors = true) {
      if (!(this instanceof NodeConsole)) {
        return new NodeConsole(stdoutOrOpts, stderr, ignoreErrors);
      }
      let stdout = stdoutOrOpts;
      let groupIndentation = 2;
      let inspectOptions = {};
      let colorMode = 'auto';
      if (stdoutOrOpts && typeof stdoutOrOpts === 'object' && 'stdout' in stdoutOrOpts && typeof stdoutOrOpts.write !== 'function') {
        stdout = stdoutOrOpts.stdout;
        stderr = stdoutOrOpts.stderr;
        if (stdoutOrOpts.ignoreErrors !== undefined) ignoreErrors = Boolean(stdoutOrOpts.ignoreErrors);
        if (stdoutOrOpts.colorMode !== undefined) {
          if (typeof stdoutOrOpts.colorMode !== 'boolean' && stdoutOrOpts.colorMode !== 'auto') {
            const received = typeof utilMod.inspect === 'function' ? utilMod.inspect(stdoutOrOpts.colorMode) : String(stdoutOrOpts.colorMode);
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'colorMode' must be one of: 'auto', true, false. Received ${received}`, TypeError);
          }
          colorMode = stdoutOrOpts.colorMode;
        }
        if (stdoutOrOpts.groupIndentation !== undefined) {
          if (typeof stdoutOrOpts.groupIndentation !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.groupIndentation" property must be of type number.', TypeError);
          }
          if (!Number.isInteger(stdoutOrOpts.groupIndentation)) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.groupIndentation" is out of range. It must be an integer. Received ${stdoutOrOpts.groupIndentation}`, RangeError);
          }
          if (stdoutOrOpts.groupIndentation < 0 || stdoutOrOpts.groupIndentation > 1000) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.groupIndentation" is out of range. It must be >= 0 and <= 1000. Received ${stdoutOrOpts.groupIndentation}`, RangeError);
          }
          groupIndentation = stdoutOrOpts.groupIndentation;
        }
        if (stdoutOrOpts.inspectOptions !== undefined) {
          if (stdoutOrOpts.inspectOptions === null || typeof stdoutOrOpts.inspectOptions !== 'object') {
            const iv = stdoutOrOpts.inspectOptions;
            const rec = iv === null ? 'null'
              : typeof iv === 'string' ? `type string ('${iv}')`
              : typeof iv === 'symbol' ? `type symbol (${String(iv)})`
              : `type ${typeof iv} (${String(iv)})`;
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.inspectOptions" property must be of type object. Received ${rec}`, TypeError);
          }
          if (stdoutOrOpts.colorMode !== undefined && stdoutOrOpts.inspectOptions.colors !== undefined) {
            throw nodeErr('ERR_INCOMPATIBLE_OPTION_PAIR', 'Option "options.inspectOptions.color" cannot be used in combination with option "colorMode"', TypeError);
          }
          inspectOptions = Object.assign({}, stdoutOrOpts.inspectOptions);
        }
      }
      if (!stdout || typeof stdout.write !== 'function') {
        throw nodeErr('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance for stdout', TypeError);
      }
      if (stderr !== undefined && stderr !== null && typeof stderr.write !== 'function') {
        throw nodeErr('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance for stderr', TypeError);
      }
      Object.defineProperty(this, '_stdout', { value: stdout, writable: true, enumerable: false, configurable: true });
      Object.defineProperty(this, '_stderr', { value: stderr || stdout, writable: true, enumerable: false, configurable: true });
      this._ignoreErrors = Boolean(ignoreErrors);
      this._colorMode = colorMode;
      this._groupIndentation = groupIndentation;
      this._groupIndent = '';
      this._inspectOptions = inspectOptions;
      this._times = new Map();
      this._counts = new Map();
      for (const fn of ['log', 'info', 'debug', 'warn', 'error', 'dir', 'dirxml', 'trace', 'assert', 'clear', 'count', 'countReset', 'group', 'groupCollapsed', 'groupEnd', 'time', 'timeEnd', 'timeLog', 'table']) {
        const impl = this[fn];
        if (typeof impl === 'function') {
          const bound = (...args) => impl.apply(this, args);
          Object.defineProperty(bound, 'name', { value: fn, configurable: true });
          this[fn] = bound;
        }
      }
    }
    Object.defineProperty(NodeConsole, 'name', { value: 'Console', configurable: true });
    NodeConsole.prototype._resolveColors = function _resolveColors(stream) {
      if (this._colorMode === true) return true;
      if (this._colorMode === false) return false;
      return Boolean(stream && stream.isTTY);
    };
    NodeConsole.prototype._write = function _write(stream, text) {
      let out = text;
      if (this._groupIndent.length > 0) {
        out = this._groupIndent + out.replace(/\n/g, '\n' + this._groupIndent);
      }
      out += '\n';
      if (this._ignoreErrors) {
        if (stream && typeof stream.on === 'function') {
          if (!this._swallowedStreams) this._swallowedStreams = new WeakSet();
          if (!this._swallowedStreams.has(stream)) {
            this._swallowedStreams.add(stream);
            stream.on('error', () => {});
          }
        }
        try { stream.write(out); } catch (err) {
          if (err && err.name === 'RangeError' && /stack/i.test(String(err.message))) throw err;
        }
      } else {
        stream.write(out);
      }
    };
    NodeConsole.prototype._format = function _format(stream) {
      const args = new Array(Math.max(0, arguments.length - 1));
      for (let i = 1; i < arguments.length; i++) args[i - 1] = arguments[i];
      const opts = Object.assign({ colors: this._resolveColors(stream) }, this._inspectOptions);
      if (typeof utilMod.formatWithOptions === 'function') {
        const callArgs = new Array(args.length + 1);
        callArgs[0] = opts;
        for (let i = 0; i < args.length; i++) callArgs[i + 1] = args[i];
        try {
          return utilMod.formatWithOptions.apply(utilMod, callArgs);
        } catch (e) {
          if (e instanceof TypeError && /Symbol\.iterator/.test(String(e.message))) {
            return args.map(String).join(' ');
          }
          throw e;
        }
      }
      if (typeof utilMod.format === 'function') {
        try {
          return utilMod.format.apply(utilMod, args);
        } catch (e) {
          if (e instanceof TypeError && /Symbol\.iterator/.test(String(e.message))) {
            return args.map(String).join(' ');
          }
          throw e;
        }
      }
      return args.map(String).join(' ');
    };
    NodeConsole.prototype.log = function log() {
      const callArgs = new Array(arguments.length + 1);
      callArgs[0] = this._stdout;
      for (let i = 0; i < arguments.length; i++) callArgs[i + 1] = arguments[i];
      this._write(this._stdout, this._format.apply(this, callArgs));
    };
    NodeConsole.prototype.info = function info() { return this.log.apply(this, arguments); };
    NodeConsole.prototype.debug = function debug() { return this.log.apply(this, arguments); };
    NodeConsole.prototype.warn = function warn() {
      const callArgs = new Array(arguments.length + 1);
      callArgs[0] = this._stderr;
      for (let i = 0; i < arguments.length; i++) callArgs[i + 1] = arguments[i];
      this._write(this._stderr, this._format.apply(this, callArgs));
    };
    NodeConsole.prototype.error = function error() { return this.warn.apply(this, arguments); };
    NodeConsole.prototype.dir = function dir(obj, opts) {
      const str = typeof utilMod.inspect === 'function'
        ? utilMod.inspect(obj, Object.assign({ customInspect: false, colors: this._resolveColors(this._stdout) }, this._inspectOptions, opts || {}))
        : String(obj);
      this._write(this._stdout, str);
    };
    NodeConsole.prototype.dirxml = function dirxml() { return this.log.apply(this, arguments); };
    NodeConsole.prototype.trace = function trace() {
      const callArgs = new Array(arguments.length + 1);
      callArgs[0] = this._stderr;
      for (let i = 0; i < arguments.length; i++) callArgs[i + 1] = arguments[i];
      const err = { name: 'Trace', message: this._format.apply(this, callArgs) };
      if (typeof Error.captureStackTrace === 'function') Error.captureStackTrace(err, this.trace);
      this.error(err.stack || `Trace: ${err.message}`);
    };
    NodeConsole.prototype.assert = function assert(value, ...args) {
      if (!value) {
        const msg = args.length > 0 ? `Assertion failed: ${this._format(this._stderr, ...args)}` : 'Assertion failed';
        this.warn(msg);
      }
    };
    NodeConsole.prototype.clear = function clear() {
      if (this._stdout && this._stdout.isTTY) {
        try { this._stdout.write('\x1b[2J\x1b[0;0H'); } catch {}
      }
    };
    NodeConsole.prototype.count = function count(label = 'default') {
      const k = String(label);
      const n = (this._counts.get(k) || 0) + 1;
      this._counts.set(k, n);
      this.log(`${k}: ${n}`);
    };
    NodeConsole.prototype.countReset = function countReset(label = 'default') {
      const k = String(label);
      if (!this._counts.has(k)) this.warn(`Count for '${k}' does not exist`);
      else this._counts.delete(k);
    };
    NodeConsole.prototype.group = function group(...data) {
      if (data.length > 0) this.log(...data);
      this._groupIndent += ' '.repeat(this._groupIndentation);
    };
    NodeConsole.prototype.groupCollapsed = function groupCollapsed(...data) { this.group(...data); };
    NodeConsole.prototype.groupEnd = function groupEnd() {
      if (this._groupIndent.length >= this._groupIndentation) {
        this._groupIndent = this._groupIndent.slice(0, this._groupIndent.length - this._groupIndentation);
      } else {
        this._groupIndent = '';
      }
    };
    NodeConsole.prototype.time = function time(label = 'default') {
      const k = String(label);
      if (this._times.has(k)) { this.warn(`Timer '${k}' already exists`); return; }
      this._times.set(k, typeof performance !== 'undefined' ? performance.now() : Date.now());
    };
    NodeConsole.prototype.timeLog = function timeLog(label = 'default', ...data) {
      const k = String(label);
      if (!this._times.has(k)) { this.warn(`Timer '${k}' does not exist`); return; }
      const ms = (typeof performance !== 'undefined' ? performance.now() : Date.now()) - this._times.get(k);
      this.log(`${k}: ${ms.toFixed(3)}ms`, ...data);
    };
    NodeConsole.prototype.timeEnd = function timeEnd(label = 'default') {
      const k = String(label);
      if (!this._times.has(k)) { this.warn(`Timer '${k}' does not exist`); return; }
      const ms = (typeof performance !== 'undefined' ? performance.now() : Date.now()) - this._times.get(k);
      this._times.delete(k);
      this.log(`${k}: ${ms.toFixed(3)}ms`);
    };
    NodeConsole.prototype.table = function table(tabularData, properties) {
      if (properties !== undefined && !Array.isArray(properties)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "properties" argument must be an instance of Array.', TypeError);
      }
      if (tabularData === null || typeof tabularData !== 'object') {
        this.log(tabularData);
        return;
      }
      const inspectCell = (v) => {
        if (v === undefined) return '';
        if (builtins.util && typeof builtins.util.inspect === 'function') {
          return builtins.util.inspect(v, { breakLength: Infinity, maxArrayLength: 3, colors: false });
        }
        return typeof v === 'string' ? `'${v}'` : String(v);
      };
      const isMap = tabularData instanceof Map;
      const isSet = tabularData instanceof Set;
      const entries = [];
      if (isMap) {
        let idx = 0;
        for (const [k, v] of tabularData.entries()) entries.push([String(idx++), { Key: k, Values: v }, true]);
      } else if (isSet) {
        let idx = 0;
        for (const v of tabularData.values()) entries.push([String(idx++), { Values: v }, true]);
      } else if (Array.isArray(tabularData)) {
        for (let i = 0; i < tabularData.length; i++) entries.push([String(i), tabularData[i], false]);
      } else {
        for (const k of Object.keys(tabularData)) entries.push([k, tabularData[k], false]);
      }
      if (entries.length === 0) {
        this.log(tabularData);
        return;
      }
      const colSet = new Set();
      let hasValuesCol = false;
      for (const [, row] of entries) {
        if (row !== null && typeof row === 'object') {
          const keys = Array.isArray(row) ? row.map((_, i) => String(i)) : Object.keys(row);
          for (const k of keys) {
            if (!properties || properties.includes(k)) colSet.add(k);
          }
        } else {
          hasValuesCol = true;
        }
      }
      const cols = properties
        ? properties.map(String)
        : (isMap ? ['Key', 'Values'] : (isSet ? ['Values'] : Array.from(colSet)));
      if (!properties && hasValuesCol && !cols.includes('Values')) cols.push('Values');
      const headers = ['(index)', ...cols];
      const rows = entries.map(([idx, row]) => {
        const isObj = row !== null && typeof row === 'object';
        const cells = [idx];
        for (const c of cols) {
          if (c === 'Values' && !isObj) cells.push(inspectCell(row));
          else if (isObj && Object.prototype.hasOwnProperty.call(row, c)) cells.push(inspectCell(row[c]));
          else cells.push('');
        }
        return cells;
      });
      const widths = headers.map((h, ci) => Math.max(h.length, ...rows.map((r) => r[ci].length)));
      const border = (l, m, r) => l + widths.map((w) => '─'.repeat(w + 2)).join(m) + r;
      const fmtRow = (cells) => '│ ' + cells.map((c, ci) => c.padEnd(widths[ci], ' ')).join(' │ ') + ' │';
      const lines = [
        border('┌', '┬', '┐'),
        fmtRow(headers),
        border('├', '┼', '┤'),
        ...rows.map(fmtRow),
        border('└', '┴', '┘'),
      ];
      this.log(lines.join('\n'));
    };
    return NodeConsole;
  };

  out.matchesGlobImpl = function(p, pattern, isWin32, validatePathString) {
    function compilePathGlobRegex(pattern, isWin32) {
      const normPattern = isWin32 ? pattern.replace(/\\/g, '/') : pattern;
      const expandBraces = (pat) => {
        const open = pat.indexOf('{');
        if (open === -1) return [pat];
        let depth = 0;
        let close = -1;
        const parts = [];
        let segStart = open + 1;
        for (let i = open; i < pat.length; i++) {
          const ch = pat[i];
          if (!isWin32 && ch === '\\') { i++; continue; }
          if (ch === '{') depth++;
          else if (ch === '}') {
            depth--;
            if (depth === 0) {
              parts.push(pat.slice(segStart, i));
              close = i;
              break;
            }
          } else if (ch === ',' && depth === 1) {
            parts.push(pat.slice(segStart, i));
            segStart = i + 1;
          }
        }
        if (close === -1 || parts.length < 2) return [pat];
        const prefix = pat.slice(0, open);
        const suffix = pat.slice(close + 1);
        const out = [];
        for (const p of parts) {
          for (const exp of expandBraces(prefix + p + suffix)) out.push(exp);
        }
        return out;
      };
      const toSingleRe = (pat) => {
        let re = '^';
        for (let i = 0; i < pat.length; i++) {
          const ch = pat[i];
          if (!isWin32 && ch === '\\' && i + 1 < pat.length) {
            re += pat[++i].replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
            continue;
          }
          if (ch === '*') {
            if (pat[i + 1] === '*') {
              while (pat[i + 1] === '*') i++;
              if (pat[i + 1] === '/') {
                i++;
                re += '(?:.*/)?';
              } else {
                re += '.*';
              }
            } else {
              re += '[^/]*';
            }
          } else if (ch === '?') {
            re += '[^/]';
          } else if (ch === '[') {
            let j = i + 1;
            let cls = '[';
            if (j < pat.length && (pat[j] === '!' || pat[j] === '^')) {
              cls += '^';
              j++;
            }
            if (j < pat.length && pat[j] === ']') {
              cls += '\\]';
              j++;
            }
            while (j < pat.length && pat[j] !== ']') {
              cls += pat[j] === '\\' ? '\\\\' : pat[j];
              j++;
            }
            if (j < pat.length && pat[j] === ']') {
              re += cls + ']';
              i = j;
            } else {
              re += '\\[';
            }
          } else {
            re += ch.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
          }
        }
        return re + '$';
      };
      const alts = expandBraces(normPattern).map(toSingleRe);
      return new RegExp(alts.length === 1 ? alts[0] : `(?:${alts.join('|')})`);
    }
    function matchesGlobImpl(p, pattern, isWin32) {
      validatePathString(p, 'path');
      validatePathString(pattern, 'pattern');
      const target = isWin32 ? p.replace(/\\/g, '/') : p;
      return compilePathGlobRegex(pattern, isWin32).test(target);
    }
    return matchesGlobImpl(p, pattern, isWin32);
  };

  out.initUrlSearchParams = function initUrlSearchParams(origUSP) {
    const USP = origUSP || globalThis.URLSearchParams;
    const uspProto = USP.prototype;
    const validIterators = new WeakSet();
    const checkUspThis = (self, methodName) => {
      if (!(self instanceof USP)) {
        throw nodeErr('ERR_INVALID_THIS', `Can only call URLSearchParams.${methodName} on instances of URLSearchParams`, TypeError);
      }
    };
    const toWebString = (v) => {
      const s = `${v}`;
      let out = null;
      for (let i = 0; i < s.length; i++) {
        const c = s.charCodeAt(i);
        if (c >= 0xd800 && c <= 0xdbff) {
          if (i + 1 < s.length) {
            const n = s.charCodeAt(i + 1);
            if (n >= 0xdc00 && n <= 0xdfff) {
              if (out !== null) out += s[i] + s[i + 1];
              i++;
              continue;
            }
          }
          if (out === null) out = s.slice(0, i);
          out += '\ufffd';
        } else if (c >= 0xdc00 && c <= 0xdfff) {
          if (out === null) out = s.slice(0, i);
          out += '\ufffd';
        } else if (out !== null) {
          out += s[i];
        }
      }
      return out === null ? s : out;
    };
    const iterInnerMap = new WeakMap();
    const baseIterProto = Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()));
    const uspIteratorProto = Object.create(baseIterProto, {
      next: {
        value: function next() {
          const inner = iterInnerMap.get(this);
          if (!inner) {
            throw nodeErr('ERR_INVALID_THIS', 'Cannot call next() on a non-Iterator object', TypeError);
          }
          return inner.next();
        },
        writable: true, enumerable: false, configurable: true,
      },
      [Symbol.iterator]: {
        value: function() { return this; },
        writable: true, enumerable: false, configurable: true,
      },
      [Symbol.toStringTag]: {
        value: 'URLSearchParams Iterator',
        writable: false, enumerable: false, configurable: true,
      },
    });
    const wrapIterator = (iter) => {
      const wrapped = Object.create(uspIteratorProto);
      iterInnerMap.set(wrapped, iter);
      validIterators.add(wrapped);
      return wrapped;
    };

    if (!Object.getOwnPropertyDescriptor(uspProto, 'length')) {
      Object.defineProperty(uspProto, 'length', {
        get() {
          checkUspThis(this, 'length');
          return this.size;
        },
        enumerable: false,
        configurable: true,
      });
    }
    if (typeof uspProto.toJSON !== 'function') {
      Object.defineProperty(uspProto, 'toJSON', {
        value: function toJSON() {
          checkUspThis(this, 'toJSON');
          const out = {};
          for (const [k, v] of this.entries()) {
            if (Object.prototype.hasOwnProperty.call(out, k)) {
              const prev = out[k];
              if (Array.isArray(prev)) prev.push(v);
              else out[k] = [prev, v];
            } else {
              out[k] = v;
            }
          }
          return out;
        },
        writable: true,
        enumerable: false,
        configurable: true,
      });
    }

    const origAppend = uspProto.append;
    if (typeof origAppend === 'function') {
      uspProto.append = function append(name, value) {
        checkUspThis(this, 'append');
        if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origAppend.call(this, toWebString(name), toWebString(value));
      };
    }
    const origSet = uspProto.set;
    if (typeof origSet === 'function') {
      uspProto.set = function set(name, value) {
        checkUspThis(this, 'set');
        if (arguments.length < 2) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origSet.call(this, toWebString(name), toWebString(value));
      };
    }
    const origDelete = uspProto.delete;
    if (typeof origDelete === 'function') {
      uspProto.delete = function(name, value) {
        checkUspThis(this, 'delete');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        if (arguments.length >= 2 && value !== undefined) {
          return origDelete.call(this, toWebString(name), toWebString(value));
        }
        return origDelete.call(this, toWebString(name));
      };
    }
    const origGet = uspProto.get;
    if (typeof origGet === 'function') {
      uspProto.get = function get(name) {
        checkUspThis(this, 'get');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origGet.call(this, toWebString(name));
      };
    }
    const origGetAll = uspProto.getAll;
    if (typeof origGetAll === 'function') {
      uspProto.getAll = function getAll(name) {
        checkUspThis(this, 'getAll');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        return origGetAll.call(this, toWebString(name));
      };
    }
    const origHas = uspProto.has;
    if (typeof origHas === 'function') {
      uspProto.has = function has(name, value) {
        checkUspThis(this, 'has');
        if (arguments.length < 1) throw nodeErr('ERR_MISSING_ARGS', 'Not enough arguments', TypeError);
        if (arguments.length >= 2 && value !== undefined) {
          return origHas.call(this, toWebString(name), toWebString(value));
        }
        return origHas.call(this, toWebString(name));
      };
    }
    const origSort = uspProto.sort;
    if (typeof origSort === 'function') {
      uspProto.sort = function sort() {
        checkUspThis(this, 'sort');
        return origSort.call(this);
      };
    }
    const origToString = uspProto.toString;
    if (typeof origToString === 'function') {
      uspProto.toString = function toString() {
        checkUspThis(this, 'toString');
        return origToString.call(this);
      };
    }
    const origForEach = uspProto.forEach;
    if (typeof origForEach === 'function') {
      uspProto.forEach = function forEach(cb, thisArg) {
        checkUspThis(this, 'forEach');
        if (typeof cb !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        return origForEach.call(this, cb, thisArg);
      };
    }
    for (const iterMethod of ['entries', 'keys', 'values']) {
      const origIter = uspProto[iterMethod];
      if (typeof origIter === 'function') {
        uspProto[iterMethod] = function() {
          checkUspThis(this, iterMethod);
          return wrapIterator(origIter.call(this));
        };
      }
    }
    uspProto[Symbol.iterator] = uspProto.entries;
  };

  const LONG_TZ_NAMES = {
    "America/New_York": ["Eastern Standard Time", "Eastern Daylight Time", -300],
    "America/Chicago": ["Central Standard Time", "Central Daylight Time", -360],
    "America/Denver": ["Mountain Standard Time", "Mountain Daylight Time", -420],
    "America/Los_Angeles": ["Pacific Standard Time", "Pacific Daylight Time", -480],
    "Europe/London": ["Greenwich Mean Time", "British Summer Time", 0],
    "Europe/Dublin": ["Greenwich Mean Time", "Irish Standard Time", 0],
    "Europe/Berlin": ["Central European Standard Time", "Central European Summer Time", 60],
    "Europe/Paris": ["Central European Standard Time", "Central European Summer Time", 60],
    "Asia/Tokyo": ["Japan Standard Time", "Japan Standard Time", 540],
    "UTC": ["Coordinated Universal Time", "Coordinated Universal Time", 0],
    "Etc/UTC": ["Coordinated Universal Time", "Coordinated Universal Time", 0],
  };
  out.dateToLocaleString = function dateToLocaleString(self, origFn, locales, options, origArgs) {
    const tz = globalThis.process && globalThis.process.env && globalThis.process.env.TZ;
    const effTz = (options && typeof options === "object" && options.timeZone !== undefined)
      ? options.timeZone
      : ((typeof tz === "string" && tz.length > 0) ? tz : undefined);
    let outStr;
    if (typeof tz === "string" && tz.length > 0 && (!options || (typeof options === "object" && options.timeZone === undefined))) {
      try {
        outStr = origFn.call(self, locales, Object.assign({}, options || {}, { timeZone: tz }));
      } catch {
        outStr = origFn.apply(self, origArgs);
      }
    } else {
      outStr = origFn.apply(self, origArgs);
    }
    if (typeof outStr === "string" && options && typeof options === "object" && options.timeZoneName === "long" && effTz && effTz !== "UTC" && effTz !== "Etc/UTC" && outStr.endsWith("Coordinated Universal Time")) {
      const info = LONG_TZ_NAMES[effTz];
      if (info) {
        const month = self.getUTCMonth();
        const isSummer = month >= 3 && month <= 9;
        outStr = outStr.slice(0, -"Coordinated Universal Time".length) + (isSummer ? info[1] : info[0]);
      }
    }
    return outStr;
  };

  async function readWasmStreamingBytes(source) {
    const res = await Promise.resolve(source);
    const isResp = res && typeof res === 'object' && (
      (typeof globalThis.Response === 'function' && res instanceof globalThis.Response) ||
      (typeof res.arrayBuffer === 'function' && typeof res.status === 'number' && res.headers && typeof res.headers.get === 'function')
    );
    if (!isResp) {
      let desc;
      if (res === null) desc = 'null';
      else if (res === undefined) desc = 'undefined';
      else if (typeof res === 'object') {
        const cname = res.constructor && res.constructor.name ? res.constructor.name : 'Object';
        desc = `an instance of ${cname}`;
      } else {
        desc = `type ${typeof res} (${JSON.stringify(res)})`;
      }
      throw new TypeError(`The "source" argument must be an instance of Response or an Promise resolving to Response. Received ${desc}`);
    }
    if (res.status < 200 || res.status >= 300) {
      throw new TypeError(`WebAssembly response has status code ${res.status}`);
    }
    const ct = res.headers && typeof res.headers.get === 'function' ? (res.headers.get('content-type') || '') : '';
    const mime = String(ct).split(';')[0].trim().toLowerCase();
    if (mime !== 'application/wasm') {
      throw new TypeError(`WebAssembly response has unsupported MIME type '${mime}'`);
    }
    if (res.bodyUsed || (res.body && res.body.locked)) {
      throw new TypeError('WebAssembly response body has already been used');
    }
    if (res.body && typeof res.body.getReader === 'function') {
      const reader = res.body.getReader();
      const chunks = [];
      let total = 0;
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          if (value instanceof ArrayBuffer) {
            if (value.detached) {
              throw new TypeError('Underlying ArrayBuffer has been detached from the view or out-of-bounds');
            }
            const u8 = new Uint8Array(value);
            chunks.push(u8);
            total += u8.byteLength;
          } else if (ArrayBuffer.isView(value)) {
            if (value.buffer && value.buffer.detached) {
              throw new TypeError('Underlying ArrayBuffer has been detached from the view or out-of-bounds');
            }
            const u8 = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
            chunks.push(u8);
            total += u8.byteLength;
          } else {
            throw new TypeError('chunk must be an ArrayBufferView or an ArrayBuffer');
          }
        }
      } finally {
        if (!res.body || !res.body.__homeBodyWatched) {
          try { reader.releaseLock(); } catch {}
        }
      }
      const outBytes = new Uint8Array(total);
      let off = 0;
      for (let i = 0; i < chunks.length; i++) {
        outBytes.set(chunks[i], off);
        off += chunks[i].byteLength;
      }
      return outBytes;
    }
    const ab = await res.arrayBuffer();
    return new Uint8Array(ab);
  }
  out.wasmCompileStreaming = function wasmCompileStreaming(source) {
    return readWasmStreamingBytes(source).then((bytes) => globalThis.WebAssembly.compile(bytes));
  };
  out.wasmInstantiateStreaming = function wasmInstantiateStreaming(source, importObject) {
    return readWasmStreamingBytes(source).then((bytes) => (
      importObject !== undefined
        ? globalThis.WebAssembly.instantiate(bytes, importObject)
        : globalThis.WebAssembly.instantiate(bytes)
    ));
  };

  out.captureStackTraceImpl = function captureStackTraceImpl(targetObject, constructorOpt) {
      if (targetObject === null || (typeof targetObject !== 'object' && typeof targetObject !== 'function')) {
        throw new TypeError('targetObject must be an object');
      }
      let capturedSites = null;
      const savedPrepare = Error.prepareStackTrace;
      const hadOwnLimit = Object.prototype.hasOwnProperty.call(Error, 'stackTraceLimit');
      const savedLimit = Error.stackTraceLimit;
      let fallbackRaw = '';
      try {
        Error.stackTraceLimit = 10000;
        Error.prepareStackTrace = (_err, sites) => {
          capturedSites = Array.isArray(sites) ? sites.slice() : null;
          return '';
        };
        const holder = new Error();
        fallbackRaw = typeof holder.stack === 'string' ? holder.stack : '';
      } finally {
        Error.prepareStackTrace = savedPrepare;
        if (hadOwnLimit) Error.stackTraceLimit = savedLimit;
        else { try { delete Error.stackTraceLimit; } catch {} }
      }
      if (capturedSites) {
        let startIdx = 0;
        for (let i = 0; i < capturedSites.length; i++) {
          const fnName = capturedSites[i] && typeof capturedSites[i].getFunctionName === 'function' ? capturedSites[i].getFunctionName() : '';
          if (fnName === 'captureStackTrace' || fnName === 'captureStackTraceImpl') {
            startIdx = i + 1;
          }
        }
        let frames = capturedSites.slice(startIdx);
        if (typeof constructorOpt === 'function') {
          const optName = constructorOpt.name || '';
          if (optName) {
            let found = -1;
            for (let i = 0; i < frames.length; i++) {
              const rawFn = frames[i] && typeof frames[i].getFunctionName === 'function' ? frames[i].getFunctionName() : null;
              const fn = typeof rawFn === 'string' && rawFn.startsWith('new ') ? rawFn.slice(4) : rawFn;
              if (fn === optName || (typeof fn === 'string' && fn.endsWith('.' + optName))) {
                found = i;
                break;
              }
            }
            frames = found >= 0 ? frames.slice(found + 1) : [];
          } else {
            frames = [];
          }
        }
        const rawLimit = savedLimit;
        if (typeof rawLimit === 'number') {
          if (Number.isNaN(rawLimit) || rawLimit <= 0) frames = [];
          else if (Number.isFinite(rawLimit)) frames = frames.slice(0, Math.floor(rawLimit));
        } else {
          frames = frames.slice(0, 10);
        }
        let formatted = false;
        let cachedStack;
        Object.defineProperty(targetObject, 'stack', Object.assign(Object.create(null), {
          configurable: true,
          enumerable: !(targetObject instanceof Error),
          get() {
            if (formatted) return cachedStack;
            formatted = true;
            if (typeof Error.prepareStackTrace === 'function') {
              cachedStack = Error.prepareStackTrace(this, frames);
              return cachedStack;
            }
            const name = this && this.name !== undefined ? String(this.name) : 'Error';
            const msg = this && this.message !== undefined && this.message !== '' ? String(this.message) : '';
            const header = msg ? `${name}: ${msg}` : name;
            cachedStack = frames.length > 0 ? `${header}\n${frames.map((cs) => `    at ${cs}`).join('\n')}` : header;
            return cachedStack;
          },
          set(val) {
            formatted = true;
            cachedStack = val;
          },
        }));
        return;
      }
      Object.defineProperty(targetObject, 'stack', Object.assign(Object.create(null), {
        value: fallbackRaw,
        writable: true,
        enumerable: false,
        configurable: true,
      }));

  };

  out.processDlopen = function processDlopen(mod, filename) {
      if (globalThis.process && Array.isArray(globalThis.process.execArgv) && globalThis.process.execArgv.includes('--no-addons')) {
        const err = new Error('Cannot load native addon because loading addons is disabled.');
        err.code = 'ERR_DLOPEN_DISABLED';
        throw err;
      }
      const name = String(filename);
      const fsApi = builtins.fs || builtins['node:fs'];
      if (typeof filename === 'string' && fsApi && typeof fsApi.readFileSync === 'function') {
        try {
          const bytes = fsApi.readFileSync(filename);
          const isElf = bytes.length >= 4 && bytes[0] === 0x7f && bytes[1] === 0x45 && bytes[2] === 0x4c && bytes[3] === 0x46;
          const isMachO = bytes.length >= 4 && (
            (bytes[0] === 0xcf && bytes[1] === 0xfa && bytes[2] === 0xed && bytes[3] === 0xfe) ||
            (bytes[0] === 0xce && bytes[1] === 0xfa && bytes[2] === 0xed && bytes[3] === 0xfe) ||
            (bytes[0] === 0xfe && bytes[1] === 0xed && bytes[2] === 0xfa && bytes[3] === 0xcf) ||
            (bytes[0] === 0xca && bytes[1] === 0xfe && bytes[2] === 0xba && bytes[3] === 0xbe)
          );
          if (globalThis.process.platform === 'linux' && !isElf) {
            const err = new Error(`${name}: ${bytes.length < 64 ? 'file too short' : 'invalid ELF header'}`);
            err.code = 'ERR_DLOPEN_FAILED';
            throw err;
          }
          if (globalThis.process.platform === 'darwin' && !isMachO) {
            const err = new Error(`${name}: ${bytes.length < 4 ? 'file too short' : 'not a mach-o file'}`);
            err.code = 'ERR_DLOPEN_FAILED';
            throw err;
          }
        } catch (e) {
          if (e && e.code === 'ERR_DLOPEN_FAILED') throw e;
        }
      }
      const err = new Error(`dlopen(${name}): native addons are not supported in this runtime`);
      err.code = 'ERR_DLOPEN_FAILED';
      throw err;

  };

  return out;
};

globalThis.__home_tool_make_redis_client = function(BufferCtor, builtins) {
    // RESP2/RESP3 TCP/TLS RedisClient implementation for Bun.RedisClient and `bun` module.
    const makeRedisClientClass = () => {
      const RESP_ERR_TAG = Symbol('home.redisRespError');
      const encodeArg = (arg) => {
        if (BufferCtor && BufferCtor.isBuffer(arg)) return arg;
        if (ArrayBuffer.isView(arg)) return BufferCtor.from(arg.buffer, arg.byteOffset, arg.byteLength);
        if (arg instanceof ArrayBuffer) return BufferCtor.from(arg);
        return BufferCtor.from(String(arg), 'utf8');
      };
      const encodeCommand = (parts) => {
        const chunks = [BufferCtor.from(`*${parts.length}\r\n`, 'utf8')];
        for (let i = 0; i < parts.length; i++) {
          const b = encodeArg(parts[i]);
          chunks.push(BufferCtor.from(`$${b.length}\r\n`, 'utf8'), b, BufferCtor.from('\r\n', 'utf8'));
        }
        return BufferCtor.concat(chunks);
      };
      const findCrlf = (buf, start) => {
        for (let i = start; i + 1 < buf.length; i++) {
          if (buf[i] === 13 && buf[i + 1] === 10) return i;
        }
        return -1;
      };
      const makeRespError = (msg, code = 'ERR_REDIS_ERROR') => {
        const err = new Error(msg);
        err.name = 'RedisError';
        err.code = code;
        return { [RESP_ERR_TAG]: err };
      };
      const MAX_RESP_DEPTH = 128;
      const parseRespFrame = (buf, offset, depth = 0) => {
        if (offset >= buf.length) return null;
        const prefix = buf[offset];
        const lineEnd = findCrlf(buf, offset + 1);
        if (lineEnd === -1) return null;
        const line = buf.subarray(offset + 1, lineEnd).toString('utf8');
        const next = lineEnd + 2;
        if (prefix === 43) return { value: line, nextOffset: next }; // '+'
        if (prefix === 45) return { value: makeRespError(line), nextOffset: next }; // '-'
        if (prefix === 58) { // ':'
          const n = Number(line);
          return { value: Number.isSafeInteger(n) ? n : BigInt(line), nextOffset: next };
        }
        if (prefix === 95) return { value: null, nextOffset: next }; // '_'
        if (prefix === 35) return { value: line === 't', nextOffset: next }; // '#'
        if (prefix === 44) { // ','
          const v = line === 'inf' ? Infinity : (line === '-inf' ? -Infinity : (line === 'nan' ? NaN : Number(line)));
          return { value: v, nextOffset: next };
        }
        if (prefix === 40) return { value: BigInt(line), nextOffset: next }; // '('
        if (prefix === 36 || prefix === 33 || prefix === 61) { // '$', '!', '='
          const len = parseInt(line, 10);
          if (len < 0) return { value: null, nextOffset: next };
          if (next + len + 2 > buf.length) return null;
          const body = buf.subarray(next, next + len).toString('utf8');
          const after = next + len + 2;
          if (prefix === 33) return { value: makeRespError(body), nextOffset: after };
          if (prefix === 61) return { value: body.length >= 4 && body[3] === ':' ? body.slice(4) : body, nextOffset: after };
          return { value: body, nextOffset: after };
        }
        if (prefix === 42 || prefix === 126 || prefix === 62) { // '*', '~', '>'
          if (depth >= MAX_RESP_DEPTH) {
            return { value: makeRespError('RESP nesting depth limit exceeded', 'ERR_REDIS_INVALID_RESPONSE'), nextOffset: buf.length, fatal: true };
          }
          const count = parseInt(line, 10);
          if (count < 0) return { value: null, nextOffset: next };
          const arr = new Array(count);
          let cur = next;
          for (let i = 0; i < count; i++) {
            const elem = parseRespFrame(buf, cur, depth + 1);
            if (!elem) return null;
            if (elem.fatal) return elem;
            arr[i] = elem.value && typeof elem.value === 'object' && elem.value[RESP_ERR_TAG]
              ? elem.value[RESP_ERR_TAG]
              : elem.value;
            cur = elem.nextOffset;
          }
          return { value: arr, nextOffset: cur, isPush: prefix === 62 };
        }
        if (prefix === 37) { // '%'
          if (depth >= MAX_RESP_DEPTH) {
            return { value: makeRespError('RESP nesting depth limit exceeded', 'ERR_REDIS_INVALID_RESPONSE'), nextOffset: buf.length, fatal: true };
          }
          const count = parseInt(line, 10);
          if (count < 0) return { value: null, nextOffset: next };
          const mapObj = {};
          let cur = next;
          for (let i = 0; i < count; i++) {
            const kFrame = parseRespFrame(buf, cur, depth + 1);
            if (!kFrame) return null;
            if (kFrame.fatal) return kFrame;
            const vFrame = parseRespFrame(buf, kFrame.nextOffset, depth + 1);
            if (!vFrame) return null;
            if (vFrame.fatal) return vFrame;
            const k = kFrame.value === null ? 'null' : String(kFrame.value);
            mapObj[k] = vFrame.value && typeof vFrame.value === 'object' && vFrame.value[RESP_ERR_TAG]
              ? vFrame.value[RESP_ERR_TAG]
              : vFrame.value;
            cur = vFrame.nextOffset;
          }
          return { value: mapObj, nextOffset: cur };
        }
        return { value: makeRespError(`Invalid RESP prefix byte: ${prefix}`), nextOffset: next };
      };
      const parseRedisUrl = (rawUrl, options) => {
        const opts = options && typeof options === 'object' ? options : {};
        const fallback = (globalThis.process && globalThis.process.env && (globalThis.process.env.VALKEY_URL || globalThis.process.env.REDIS_URL)) || 'redis://localhost:6379';
        if (rawUrl === '') {
          throw new TypeError('Invalid URL format: empty URL string');
        }
        const urlStr = rawUrl === undefined || rawUrl === null ? fallback : String(rawUrl);
        if (urlStr.trim().length === 0) {
          throw new TypeError('Invalid URL format: empty URL string');
        }
        let parsed;
        try { parsed = new globalThis.URL(urlStr); } catch {
          throw new TypeError(`Invalid URL format: ${urlStr}`);
        }
        const proto = parsed.protocol.toLowerCase();
        const validProtos = ['redis:', 'rediss:', 'valkey:', 'valkeys:', 'redis+tls:', 'valkey+tls:', 'redis+unix:', 'valkey+unix:', 'redis+tls+unix:', 'valkey+tls+unix:', 'unix:'];
        if (!validProtos.includes(proto)) {
          throw new TypeError(`Invalid URL format: unsupported protocol ${proto}`);
        }
        const isUnix = proto === 'redis+unix:' || proto === 'valkey+unix:' || proto === 'redis+tls+unix:' || proto === 'valkey+tls+unix:' || proto === 'unix:';
        const useTls = proto === 'rediss:' || proto === 'valkeys:' || proto === 'redis+tls:' || proto === 'valkey+tls:' || proto === 'redis+tls+unix:' || proto === 'valkey+tls+unix:' || Boolean(opts.tls);
        let host = parsed.hostname || '127.0.0.1';
        if (host.startsWith('[') && host.endsWith(']')) host = host.slice(1, -1);
        let port = 6379;
        if (!isUnix) {
          if (parsed.port !== '') {
            port = Number(parsed.port);
            if (port === 0) {
              throw new TypeError('Invalid port number: port 0 is not valid for TCP connections');
            }
            if (!Number.isInteger(port) || port < 1 || port > 65535) {
              throw new TypeError(`Invalid port number: ${parsed.port}`);
            }
          } else {
            const mZero = /^[^:]+:\/\/(?:[^@\/]*@)?(?:\[[^\]]+\]|[^:\/?#]+):(\d+)/.exec(urlStr);
            if (mZero) {
              const rawP = Number(mZero[1]);
              if (rawP === 0) {
                throw new TypeError('Invalid port number: port 0 is not valid for TCP connections');
              }
              if (!Number.isInteger(rawP) || rawP < 1 || rawP > 65535) {
                throw new TypeError(`Invalid port number: ${mZero[1]}`);
              }
              port = rawP;
            }
          }
        }
        const username = parsed.username ? decodeURIComponent(parsed.username) : '';
        const password = parsed.password ? decodeURIComponent(parsed.password) : '';
        const dbMatch = !isUnix && parsed.pathname ? /^\/(\d+)$/.exec(parsed.pathname) : null;
        const db = dbMatch ? parseInt(dbMatch[1], 10) : 0;
        const socketPath = isUnix ? decodeURIComponent(parsed.pathname) : null;
        return { host, port, username, password, db, useTls, socketPath, opts };
      };
      return class RedisClient {
        constructor(url, options) {
          this._cfg = parseRedisUrl(url, options);
          this._socket = null;
          this._connected = false;
          this._closed = false;
          this._connectPromise = null;
          this._recvBuf = BufferCtor.alloc(0);
          this._inFlight = [];
          this._offlineQueue = [];
          this.onconnect = null;
          this.onclose = null;
        }
        get connected() { return this._connected; }
        get bufferedAmount() { return this._socket && typeof this._socket.writableLength === 'number' ? this._socket.writableLength : 0; }
        connect() {
          if (this._connected && this._socket && !this._socket.destroyed) return Promise.resolve();
          if (this._connectPromise) return this._connectPromise;
          this._closed = false;
          this._connectPromise = new Promise((resolve, reject) => {
            const netMod = builtins.net || builtins['node:net'];
            const tlsMod = builtins.tls || builtins['node:tls'];
            const cfg = this._cfg;
            let sock;
            const onConn = () => {
              this._connected = true;
              const helloArgs = ['HELLO', '3'];
              if (cfg.password) {
                helloArgs.push('AUTH', cfg.username || 'default', cfg.password);
              }
              const handshake = this._sendRaw(helloArgs, true).catch(() => {
                if (cfg.password) {
                  const authArgs = cfg.username ? ['AUTH', cfg.username, cfg.password] : ['AUTH', cfg.password];
                  return this._sendRaw(authArgs, true);
                }
                return null;
              }).then(() => {
                if (cfg.db > 0) return this._sendRaw(['SELECT', String(cfg.db)], true);
                return null;
              });
              handshake.then(() => {
                this._connectPromise = null;
                this._flushOfflineQueue();
                if (typeof this.onconnect === 'function') {
                  try { this.onconnect(); } catch {}
                }
                resolve();
              }, (err) => {
                this._connectPromise = null;
                this._failAll(err);
                reject(err);
              });
            };
            try {
              if (cfg.useTls && tlsMod && typeof tlsMod.connect === 'function') {
                const tlsOpts = typeof cfg.opts.tls === 'object' && cfg.opts.tls !== null ? Object.assign({}, cfg.opts.tls) : {};
                if (cfg.socketPath) {
                  tlsOpts.path = cfg.socketPath;
                  if (tlsOpts.servername === undefined && tlsOpts.checkServerIdentity === undefined) {
                    tlsOpts.checkServerIdentity = () => undefined;
                  }
                } else {
                  tlsOpts.host = cfg.host;
                  tlsOpts.port = cfg.port;
                }
                sock = tlsMod.connect(tlsOpts, onConn);
              } else if (cfg.socketPath) {
                sock = netMod.createConnection({ path: cfg.socketPath }, onConn);
              } else {
                sock = netMod.createConnection({ host: cfg.host, port: cfg.port }, onConn);
              }
            } catch (err) {
              this._connectPromise = null;
              reject(err);
              return;
            }
            this._socket = sock;
            sock.on('data', (chunk) => this._onData(chunk));
            sock.on('error', (err) => {
              if (this._connectPromise) {
                this._connectPromise = null;
                reject(err);
              }
              this._failAll(err);
            });
            sock.on('close', () => {
              const wasConnected = this._connected;
              this._connected = false;
              this._socket = null;
              const closeErr = new Error('Connection closed');
              closeErr.code = 'ERR_REDIS_CONNECTION_CLOSED';
              if (this._connectPromise) {
                this._connectPromise = null;
                reject(closeErr);
              }
              this._failAll(closeErr);
              if (wasConnected && typeof this.onclose === 'function') {
                try { this.onclose(closeErr); } catch {}
              }
            });
          });
          return this._connectPromise;
        }
        _onData(chunk) {
          const buf = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk);
          this._recvBuf = this._recvBuf.length > 0 ? BufferCtor.concat([this._recvBuf, buf]) : buf;
          let offset = 0;
          while (offset < this._recvBuf.length) {
            const parsed = parseRespFrame(this._recvBuf, offset, 0);
            if (!parsed) break;
            if (parsed.fatal) {
              this._recvBuf = BufferCtor.alloc(0);
              const err = parsed.value && parsed.value[RESP_ERR_TAG]
                ? parsed.value[RESP_ERR_TAG]
                : new Error('Invalid RESP response');
              this._failAll(err);
              if (this._socket && !this._socket.destroyed) {
                try { this._socket.destroy(); } catch {}
              }
              return;
            }
            offset = parsed.nextOffset;
            if (parsed.isPush) continue;
            const pending = this._inFlight.shift();
            if (!pending) continue;
            if (parsed.value && typeof parsed.value === 'object' && parsed.value[RESP_ERR_TAG]) {
              pending.reject(parsed.value[RESP_ERR_TAG]);
            } else {
              pending.resolve(parsed.value);
            }
          }
          if (offset > 0) {
            this._recvBuf = offset < this._recvBuf.length ? this._recvBuf.subarray(offset) : BufferCtor.alloc(0);
          }
        }
        _failAll(err) {
          while (this._inFlight.length > 0) {
            this._inFlight.shift().reject(err);
          }
          while (this._offlineQueue.length > 0) {
            this._offlineQueue.shift().reject(err);
          }
        }
        _flushOfflineQueue() {
          while (this._offlineQueue.length > 0 && this._socket && !this._socket.destroyed) {
            const item = this._offlineQueue.shift();
            this._inFlight.push({ resolve: item.resolve, reject: item.reject });
            this._socket.write(item.payload);
          }
        }
        _sendRaw(parts, immediate) {
          const payload = encodeCommand(parts);
          return new Promise((resolve, reject) => {
            if (immediate && this._socket && !this._socket.destroyed) {
              this._inFlight.push({ resolve, reject });
              this._socket.write(payload);
              return;
            }
            if (this._connected && !this._connectPromise && this._socket && !this._socket.destroyed) {
              this._inFlight.push({ resolve, reject });
              this._socket.write(payload);
              return;
            }
            this._offlineQueue.push({ payload, resolve, reject });
            this.connect().catch(() => {});
          });
        }
        send(command, args) {
          if (this._closed) {
            const err = new Error('Connection closed');
            err.code = 'ERR_REDIS_CONNECTION_CLOSED';
            return Promise.reject(err);
          }
          const parts = [String(command)];
          if (Array.isArray(args)) {
            for (let i = 0; i < args.length; i++) parts.push(args[i]);
          }
          return this._sendRaw(parts, false);
        }
        ping(msg) { return this.send('PING', msg !== undefined ? [msg] : []); }
        get(key) { return this.send('GET', [key]); }
        set(key, value, ...rest) { return this.send('SET', [key, value, ...rest]); }
        del(...keys) { return this.send('DEL', keys); }
        exists(key) { return this.send('EXISTS', [key]).then((n) => Boolean(n)); }
        incr(key) { return this.send('INCR', [key]); }
        decr(key) { return this.send('DECR', [key]); }
        expire(key, seconds) { return this.send('EXPIRE', [key, seconds]); }
        ttl(key) { return this.send('TTL', [key]); }
        hget(key, field) { return this.send('HGET', [key, field]); }
        hset(key, ...pairs) { return this.send('HSET', [key, ...pairs]); }
        hmget(key, fields) { return this.send('HMGET', [key, ...(Array.isArray(fields) ? fields : [fields])]); }
        hmset(key, fields) { return this.send('HMSET', [key, ...(Array.isArray(fields) ? fields : [fields])]); }
        hdel(key, ...fields) { return this.send('HDEL', [key, ...fields]); }
        hgetall(key) { return this.send('HGETALL', [key]); }
        sadd(key, ...members) { return this.send('SADD', [key, ...members]); }
        srem(key, ...members) { return this.send('SREM', [key, ...members]); }
        smembers(key) { return this.send('SMEMBERS', [key]); }
        sismember(key, member) { return this.send('SISMEMBER', [key, member]).then((n) => Boolean(n)); }
        lpush(key, ...values) { return this.send('LPUSH', [key, ...values]); }
        rpush(key, ...values) { return this.send('RPUSH', [key, ...values]); }
        lpop(key) { return this.send('LPOP', [key]); }
        rpop(key) { return this.send('RPOP', [key]); }
        lrange(key, start, stop) { return this.send('LRANGE', [key, start, stop]); }
        publish(channel, message) { return this.send('PUBLISH', [channel, message]); }
        close() {
          this._closed = true;
          this._connected = false;
          const sock = this._socket;
          this._socket = null;
          const err = new Error('Connection closed');
          err.code = 'ERR_REDIS_CONNECTION_CLOSED';
          this._failAll(err);
          if (sock) {
            try { sock.destroy(); } catch {}
          }
        }
      };
    };

  return makeRedisClientClass();
};

globalThis.__home_tool_init_bc_mc = function(builtins, argError) {
  const nodeErr = (code, msg, Ctor = Error) => {
    const e = new Ctor(msg);
    e.code = code;
    return e;
  };
  // ---- Web BroadcastChannel (in-process & worker-scoped) ----
  if (typeof globalThis.BroadcastChannel !== 'function' && typeof globalThis.EventTarget === 'function') {
    const bcRegistry = new Map();
    const bcState = new WeakMap();
    function getBcState(ch) {
      const s = bcState.get(ch);
      if (!s) {
        const e = new TypeError('Value of "this" must be of type BroadcastChannel');
        e.code = 'ERR_INVALID_THIS';
        throw e;
      }
      return s;
    }
    class BroadcastChannel extends globalThis.EventTarget {
      constructor(name) {
        super();
        const s = {
          name: String(name),
          closed: false,
          onmessage: null,
          onmessageerror: null,
        };
        bcState.set(this, s);
        if (!bcRegistry.has(s.name)) bcRegistry.set(s.name, new Set());
        bcRegistry.get(s.name).add(this);
      }
      get name() { return getBcState(this).name; }
      get onmessage() { return getBcState(this).onmessage; }
      set onmessage(fn) { getBcState(this).onmessage = typeof fn === 'function' ? fn : null; }
      get onmessageerror() { return getBcState(this).onmessageerror; }
      set onmessageerror(fn) { getBcState(this).onmessageerror = typeof fn === 'function' ? fn : null; }
      ref() { return this; }
      unref() { return this; }
      postMessage(data) {
        const s = getBcState(this);
        if (s.closed) throw Object.assign(new Error('Channel is closed'), { name: 'InvalidStateError' });
        const peers = bcRegistry.get(s.name);
        if (!peers) return;
        const snapshot = Array.from(peers);
        const cloneOne = () => {
          if (data && typeof data === 'object' && typeof data[Symbol.for('home.cloneBlockList')] === 'function') {
            return data[Symbol.for('home.cloneBlockList')]();
          }
          return typeof globalThis.structuredClone === 'function' ? globalThis.structuredClone(data) : data;
        };
        for (const peer of snapshot) {
          const ps = bcState.get(peer);
          if (peer === this || !ps || ps.closed) continue;
          const peerData = cloneOne();
          queueMicrotask(() => {
            if (ps.closed) return;
            const ev = typeof globalThis.MessageEvent === 'function'
              ? new globalThis.MessageEvent('message', { data: peerData, origin: '', source: null })
              : Object.assign(new Event('message'), { data: peerData, origin: '', source: null });
            try { Object.defineProperty(ev, 'target', { value: peer, configurable: true }); } catch {}
            try { Object.defineProperty(ev, 'currentTarget', { value: peer, configurable: true }); } catch {}
            if (typeof ps.onmessage === 'function') ps.onmessage(ev);
            if (!ps.closed) peer.dispatchEvent(ev);
          });
        }
      }
      close() {
        const s = getBcState(this);
        if (s.closed) return;
        s.closed = true;
        const peers = bcRegistry.get(s.name);
        if (peers) {
          peers.delete(this);
          if (peers.size === 0) bcRegistry.delete(s.name);
        }
      }
      [Symbol.for('nodejs.util.inspect.custom')](depth, opts) {
        const s = getBcState(this);
        if (depth < 0) return 'BroadcastChannel';
        const nameRepr = `'${String(s.name).replace(/'/g, "\\'")}'`;
        const activeRepr = String(!s.closed);
        const single = `BroadcastChannel { name: ${nameRepr}, active: ${activeRepr} }`;
        const breakLen = opts && typeof opts.breakLength === 'number' ? opts.breakLength : 80;
        if (single.length > breakLen) {
          if (opts && opts.compact === true) {
            return `BroadcastChannel { name:\n   ${nameRepr},\n  active:\n   ${activeRepr} }`;
          }
          return `BroadcastChannel {\n  name: ${nameRepr},\n  active: ${activeRepr}\n}`;
        }
        return single;
      }
    }
    globalThis.BroadcastChannel = BroadcastChannel;
  }

  // ---- Web MessageChannel / MessagePort ----
  if (typeof globalThis.MessageChannel !== 'function' && typeof globalThis.EventTarget === 'function') {
    const mpState = new WeakMap();
    const mcState = new WeakMap();
    function getMpState(port) {
      const s = mpState.get(port);
      if (!s) throw new TypeError('Invalid MessagePort receiver');
      return s;
    }
    function scheduleDelivery(port, s) {
      if (s.closed || !s.started || s.delivering || s.queue.length === 0) return;
      s.delivering = true;
      const runNext = () => {
        s.delivering = false;
        if (s.closed || !s.started || s.queue.length === 0) return;
        const item = s.queue.shift();
        const portList = Array.isArray(item.ports) ? item.ports : [];
        const ev = typeof globalThis.MessageEvent === 'function'
          ? new globalThis.MessageEvent('message', { data: item.data, ports: portList })
          : Object.assign(new Event('message'), { data: item.data, ports: Object.freeze(portList.slice()) });
        port.dispatchEvent(ev);
        if (typeof s.onmessage === 'function') s.onmessage(ev);
        if (!s.closed && s.started && s.queue.length > 0) scheduleDelivery(port, s);
      };
      if (typeof globalThis.setTimeout === 'function') {
        const t = globalThis.setTimeout(runNext, 0);
        if (t && typeof t.unref === 'function' && s.unrefd) t.unref();
      } else {
        queueMicrotask(runNext);
      }
    }
    function transferMessagePort(oldPort) {
      const oldState = getMpState(oldPort);
      if (oldState.neutered) {
        const err = typeof globalThis.DOMException === 'function'
          ? new globalThis.DOMException('MessagePort has already been neutered', 'DataCloneError')
          : Object.assign(new Error('MessagePort has already been neutered'), { name: 'DataCloneError' });
        throw err;
      }
      const newPort = new MessagePort();
      const newState = mpState.get(newPort);
      newState.peer = oldState.peer;
      newState.closed = oldState.closed;
      newState.queue = oldState.queue.splice(0);
      if (oldState.peer) {
        const ps = mpState.get(oldState.peer);
        if (ps && ps.peer === oldPort) ps.peer = newPort;
      }
      oldState.peer = null;
      oldState.closed = true;
      oldState.neutered = true;
      oldState.queue.length = 0;
      oldState.onmessage = null;
      return newPort;
    }
    const kReceiveSync = Symbol.for('home.messagePort.receiveSync');
    const kTransferPort = Symbol.for('home.messagePort.transfer');
    class MessagePort extends globalThis.EventTarget {
      constructor() {
        super();
        mpState.set(this, {
          peer: null,
          closed: false,
          neutered: false,
          started: false,
          delivering: false,
          unrefd: false,
          queue: [],
          onmessage: null,
          onmessageerror: null,
        });
      }
      get onmessage() { return getMpState(this).onmessage; }
      set onmessage(fn) {
        const s = getMpState(this);
        s.onmessage = typeof fn === 'function' ? fn : null;
        if (s.onmessage) this.start();
      }
      get onmessageerror() { return getMpState(this).onmessageerror; }
      set onmessageerror(fn) { getMpState(this).onmessageerror = typeof fn === 'function' ? fn : null; }
      start() {
        const s = getMpState(this);
        if (s.started) return;
        s.started = true;
        scheduleDelivery(this, s);
      }
      [kReceiveSync]() {
        const s = getMpState(this);
        if (s.queue.length === 0) return undefined;
        const item = s.queue.shift();
        return { message: item.data };
      }
      [kTransferPort]() {
        return transferMessagePort(this);
      }
      postMessage(data, transfer) {
        const s = getMpState(this);
        const makeDataCloneErr = (msg) => (
          typeof globalThis.DOMException === 'function'
            ? new globalThis.DOMException(msg, 'DataCloneError')
            : Object.assign(new Error(msg), { name: 'DataCloneError' })
        );
        let transferIterable = null;
        if (transfer !== undefined && transfer !== null) {
          if (typeof transfer !== 'object') {
            throw new TypeError('The "transfer" argument must be an object or iterable');
          }
          if (Array.isArray(transfer)) {
            transferIterable = transfer;
          } else if (typeof transfer[Symbol.iterator] === 'function') {
            transferIterable = Array.from(transfer);
          } else if ('transfer' in transfer) {
            if (transfer.transfer !== undefined) {
              if (!transfer.transfer || typeof transfer.transfer[Symbol.iterator] !== 'function') {
                throw new TypeError('options.transfer is not iterable');
              }
              transferIterable = Array.from(transfer.transfer);
            }
          } else {
            throw new TypeError('The "transfer" argument must be an iterable or an object with a transfer property');
          }
        }
        const rawPorts = [];
        const nonPortTransfers = [];
        if (transferIterable) {
          const seenTransfer = new Set();
          const len = transferIterable.length >>> 0;
          for (let i = 0; i < len; i++) {
            if (!(i in transferIterable)) {
              throw makeDataCloneErr('Transfer list contains undefined/empty entry');
            }
            const item = transferIterable[i];
            if (item === null || typeof item !== 'object') {
              throw makeDataCloneErr('Value in transfer list is not transferable');
            }
            if (seenTransfer.has(item)) {
              throw makeDataCloneErr('Duplicate transferable object');
            }
            seenTransfer.add(item);
            if (item instanceof MessagePort) {
              if (item === this || item === s.peer) {
                throw makeDataCloneErr('Cannot transfer source or target MessagePort');
              }
              const ps = getMpState(item);
              if (ps.neutered) {
                throw makeDataCloneErr('MessagePort has already been neutered');
              }
              rawPorts.push(item);
            } else if (item instanceof ArrayBuffer) {
              nonPortTransfers.push(item);
            } else {
              throw makeDataCloneErr('Value in transfer list is not transferable');
            }
          }
        }
        const rawPortSet = new Set(rawPorts);
        // Validate data is cloneable BEFORE mutating/neutering transferred ports!
        const checkCloneable = (val, seen) => {
          if (val === null || val === undefined) return;
          const t = typeof val;
          if (t === 'boolean' || t === 'number' || t === 'string' || t === 'bigint') return;
          if (t === 'function' || t === 'symbol') {
            throw makeDataCloneErr(`${t} could not be cloned.`);
          }
          if (seen.has(val)) return;
          seen.add(val);
          if (val instanceof MessagePort) {
            if (!rawPortSet.has(val)) {
              throw makeDataCloneErr('MessagePort must be in transfer list');
            }
            return;
          }
          if (val instanceof MessageChannel) {
            throw makeDataCloneErr('MessageChannel could not be cloned.');
          }
          if (val instanceof ArrayBuffer || ArrayBuffer.isView(val) || val instanceof Date || val instanceof RegExp || val instanceof Error) return;
          if (typeof val[Symbol.for('home.cloneBlockList')] === 'function' || typeof val[Symbol.for('home.structuredClone')] === 'function') return;
          if (typeof val.__homeFilePath === 'string' || (typeof globalThis.Blob === 'function' && val instanceof globalThis.Blob)) return;
          if (Array.isArray(val)) {
            for (let i = 0; i < val.length; i++) checkCloneable(val[i], seen);
            return;
          }
          if (val instanceof Map) {
            for (const [mk, mv] of val.entries()) { checkCloneable(mk, seen); checkCloneable(mv, seen); }
            return;
          }
          if (val instanceof Set) {
            for (const sv of val.values()) checkCloneable(sv, seen);
            return;
          }
          for (const k of Object.keys(val)) checkCloneable(val[k], seen);
        };
        checkCloneable(data, new Set());
        const portMap = new Map();
        const transferredPorts = [];
        for (let i = 0; i < rawPorts.length; i++) {
          const np = transferMessagePort(rawPorts[i]);
          portMap.set(rawPorts[i], np);
          transferredPorts.push(np);
        }
        const cloneWithPorts = (val, seen) => {
          if (val === null || typeof val !== 'object') return val;
          if (portMap.has(val)) return portMap.get(val);
          if (seen.has(val)) return seen.get(val);
          if (typeof val[Symbol.for('home.cloneBlockList')] === 'function') return val[Symbol.for('home.cloneBlockList')]();
          if (typeof val[Symbol.for('home.structuredClone')] === 'function') return val[Symbol.for('home.structuredClone')]();
          if (val instanceof Date) return new Date(val.getTime());
          if (val instanceof RegExp) return new RegExp(val.source, val.flags);
          if (val instanceof Error) {
            const e = new val.constructor(val.message);
            if (val.stack !== undefined) e.stack = val.stack;
            if (val.code !== undefined) e.code = val.code;
            seen.set(val, e);
            return e;
          }
          if (val instanceof ArrayBuffer) {
            const c = val.slice(0);
            seen.set(val, c);
            return c;
          }
          if (ArrayBuffer.isView(val)) {
            const bc = cloneWithPorts(val.buffer, seen);
            const v = val instanceof DataView ? new DataView(bc, val.byteOffset, val.byteLength) : new val.constructor(bc, val.byteOffset, val.length);
            seen.set(val, v);
            return v;
          }
          if (Array.isArray(val)) {
            const a = new Array(val.length);
            seen.set(val, a);
            for (let i = 0; i < val.length; i++) a[i] = cloneWithPorts(val[i], seen);
            return a;
          }
          if (val instanceof Map) {
            const m = new Map();
            seen.set(val, m);
            for (const [mk, mv] of val.entries()) m.set(cloneWithPorts(mk, seen), cloneWithPorts(mv, seen));
            return m;
          }
          if (val instanceof Set) {
            const st = new Set();
            seen.set(val, st);
            for (const sv of val.values()) st.add(cloneWithPorts(sv, seen));
            return st;
          }
          const o = {};
          seen.set(val, o);
          for (const k of Object.keys(val)) o[k] = cloneWithPorts(val[k], seen);
          return o;
        };
        let cloned;
        if (portMap.size > 0) {
          cloned = cloneWithPorts(data, new Map());
          for (let i = 0; i < nonPortTransfers.length; i++) {
            const ab = nonPortTransfers[i];
            if (typeof ab.transfer === 'function') { try { ab.transfer(); } catch {} }
          }
        } else if (typeof globalThis.structuredClone === 'function') {
          cloned = nonPortTransfers.length > 0
            ? globalThis.structuredClone(data, { transfer: nonPortTransfers })
            : globalThis.structuredClone(data);
        } else {
          cloned = data;
        }
        if (s.closed || !s.peer) return;
        const peerState = mpState.get(s.peer);
        if (!peerState || peerState.closed) return;
        peerState.queue.push({ data: cloned, ports: transferredPorts });
        if (peerState.started) scheduleDelivery(s.peer, peerState);
      }
      close() {
        const s = getMpState(this);
        s.closed = true;
        s.queue.length = 0;
      }
      ref() { getMpState(this).unrefd = false; }
      unref() { getMpState(this).unrefd = true; }
    }
    class MessageChannel {
      constructor() {
        const port1 = new MessagePort();
        const port2 = new MessagePort();
        mpState.get(port1).peer = port2;
        mpState.get(port2).peer = port1;
        mcState.set(this, { port1, port2 });
      }
      get port1() { return mcState.get(this).port1; }
      get port2() { return mcState.get(this).port2; }
    }
    globalThis.MessagePort = MessagePort;
    globalThis.MessageChannel = MessageChannel;
  }

    // 26b. MessagePort.prototype.postMessage transferList ArrayBuffer detachment
    if (typeof globalThis.MessagePort === 'function' && typeof globalThis.MessagePort.prototype.postMessage === 'function') {
      const origPostMessage = globalThis.MessagePort.prototype.postMessage;
      globalThis.MessagePort.prototype.postMessage = function postMessage(message, transfer) {
        const res = origPostMessage.apply(this, arguments);
        const list = Array.isArray(transfer) ? transfer : (transfer && Array.isArray(transfer.transfer) ? transfer.transfer : null);
        if (list) {
          for (const item of list) {
            if (item instanceof ArrayBuffer) {
              try { Object.defineProperty(item, '_homeDetached', { value: true, configurable: true }); } catch {}
              if (typeof item.transfer === 'function') {
                try { item.transfer(); } catch {}
              }
            }
          }
        }
        return res;
      };
    }

  if (typeof globalThis.BroadcastChannel === 'function' && globalThis.BroadcastChannel.prototype) {
    const BCProto = globalThis.BroadcastChannel.prototype;
    const origBcInspect = BCProto[Symbol.for('nodejs.util.inspect.custom')];
    BCProto[Symbol.for('nodejs.util.inspect.custom')] = function bcCustomInspect(depth, opts) {
      if (!(this instanceof globalThis.BroadcastChannel)) {
        throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type BroadcastChannel', TypeError);
      }
      if (depth < 0) return 'BroadcastChannel';
      if (typeof origBcInspect === 'function') {
        try { return origBcInspect.call(this, depth, opts); } catch {}
      }
      const nameRepr = `'${String(this.name).replace(/'/g, "\\'")}'`;
      const activeRepr = String(this._closed !== true);
      return `BroadcastChannel { name: ${nameRepr}, active: ${activeRepr} }`;
    };
  }

};

globalThis.__home_tool_init_node_extras_lazy = function(deps) {
  const { Buffer, inspectMod, utilApi, argError, formatInvalidTypeVal } = deps;
  // ---- Deep Equality Engine (Node.js util.isDeepStrictEqual / assert.deepEqual) ----
  function isBoxedPrimitive(val) {
    return val instanceof Boolean || val instanceof Number || val instanceof String ||
      (typeof Symbol === 'function' && Object.prototype.toString.call(val) === '[object Symbol]') ||
      (typeof BigInt === 'function' && Object.prototype.toString.call(val) === '[object BigInt]');
  }

  function ownComparableKeys(obj, strictMode) {
    let keys = Object.keys(obj);
    if (obj instanceof Map || obj instanceof Set ||
        Object.prototype.toString.call(obj) === '[object Map]' ||
        Object.prototype.toString.call(obj) === '[object Set]') {
      keys = keys.filter(k => !(/^(?:0|[1-9]\d*)$/.test(k) && obj[k] === undefined));
    }
    if (strictMode) {
      for (const sym of Object.getOwnPropertySymbols(obj)) {
        if (Object.prototype.propertyIsEnumerable.call(obj, sym)) keys.push(sym);
      }
    }
    return keys;
  }

  function innerDeepEqual(a, b, strictMode, memos) {
    if (strictMode ? Object.is(a, b) : a === b) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') {
      if (strictMode) return false;
      // eslint-disable-next-line eqeqeq
      return a == b || (Number.isNaN(a) && Number.isNaN(b));
    }

    const protoA = Object.getPrototypeOf(a);
    const protoB = Object.getPrototypeOf(b);
    if (strictMode && protoA !== protoB) return false;
    if ((a === globalThis) !== (b === globalThis)) return false;
    if (globalThis.process && (a === globalThis.process) !== (b === globalThis.process)) return false;

    const tagA = Object.prototype.toString.call(a);
    const tagB = Object.prototype.toString.call(b);
    if (tagA !== tagB) return false;

    const isViewA = ArrayBuffer.isView(a);
    const isViewB = ArrayBuffer.isView(b);
    if (isViewA !== isViewB) return false;
    if (isViewA) {
      if (a.byteLength !== b.byteLength) return false;
      if (strictMode && a.constructor !== b.constructor) return false;
      const isFloatView = a instanceof Float32Array || a instanceof Float64Array || (typeof Float16Array === 'function' && a instanceof Float16Array);
      if (isFloatView) {
        if (a.length !== b.length) return false;
        for (let i = 0; i < a.length; i++) {
          if (strictMode ? !Object.is(a[i], b[i]) : a[i] !== b[i]) return false;
        }
      } else {
        const ua = (a instanceof Uint8Array) ? a : new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
        const ub = (b instanceof Uint8Array) ? b : new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
        if (ua.length > 0) {
          const nativeCmp = globalThis.__home_tool_buf_compare;
          if (typeof nativeCmp === 'function') {
            const ord = nativeCmp(ua, 0, ua.length, ub, 0, ub.length);
            if (typeof ord === 'number') {
              if (ord !== 0) return false;
            } else {
              for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
            }
          } else {
            for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
          }
        }
      }
      if (typeof a.length === 'number' && a.length >= 65536) {
        return true;
      }
      if (typeof a.length === 'number' && Object.keys(a).length === a.length && Object.keys(b).length === b.length &&
          (!strictMode || (Object.getOwnPropertySymbols(a).length === 0 && Object.getOwnPropertySymbols(b).length === 0))) {
        return true;
      }
      // Fall through to check extra own properties / symbols on TypedArray/Buffer/DataView
    }

    if (a instanceof Date || tagA === '[object Date]') {
      let ta, tb, isRealA = false, isRealB = false;
      try { ta = Date.prototype.getTime.call(a); isRealA = true; } catch {}
      try { tb = Date.prototype.getTime.call(b); isRealB = true; } catch {}
      if (isRealA !== isRealB) return false;
      if (isRealA) {
        const eqTime = strictMode ? Object.is(ta, tb) : (ta === tb || (Number.isNaN(ta) && Number.isNaN(tb)));
        if (!eqTime) return false;
      }
    }
    if (a instanceof RegExp || tagA === '[object RegExp]') {
      let isRealA = false, isRealB = false, srcA, srcB, flgA, flgB;
      try { srcA = Object.getOwnPropertyDescriptor(RegExp.prototype, 'source').get.call(a); flgA = Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.call(a); isRealA = true; } catch {}
      try { srcB = Object.getOwnPropertyDescriptor(RegExp.prototype, 'source').get.call(b); flgB = Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.call(b); isRealB = true; } catch {}
      if (isRealA !== isRealB) return false;
      if (isRealA) {
        if (srcA !== srcB || flgA !== flgB || (strictMode && a.lastIndex !== b.lastIndex)) return false;
      }
    }
    const boxedA = isBoxedPrimitive(a);
    const boxedB = isBoxedPrimitive(b);
    if (boxedA !== boxedB) return false;
    if (boxedA) {
      const va = a.valueOf();
      const vb = b.valueOf();
      if (typeof va === 'number' && typeof vb === 'number') {
        const eqNum = strictMode ? Object.is(va, vb) : (va === vb || (Number.isNaN(va) && Number.isNaN(vb)));
        if (!eqNum) return false;
      } else if (va !== vb) {
        return false;
      }
    }
    const isAbA = (a instanceof ArrayBuffer || tagA === '[object ArrayBuffer]' || (typeof SharedArrayBuffer === 'function' && (a instanceof SharedArrayBuffer || tagA === '[object SharedArrayBuffer]')));
    const isAbB = (b instanceof ArrayBuffer || tagB === '[object ArrayBuffer]' || (typeof SharedArrayBuffer === 'function' && (b instanceof SharedArrayBuffer || tagB === '[object SharedArrayBuffer]')));
    if (isAbA !== isAbB) return false;
    if (isAbA) {
      if (a.byteLength !== b.byteLength) return false;
      const ua = new Uint8Array(a), ub = new Uint8Array(b);
      for (let i = 0; i < ua.length; i++) if (ua[i] !== ub[i]) return false;
    }

    // Cycle detection
    if (!memos) memos = { a: new Map(), b: new Map(), pos: 0 };
    const memoA = memos.a.get(a);
    if (memoA !== undefined) {
      const memoB = memos.b.get(b);
      if (memoB !== undefined) return memoA === memoB;
    }
    const id = ++memos.pos;
    memos.a.set(a, id);
    memos.b.set(b, id);

    try {
      if (Array.isArray(a)) {
        if (!Array.isArray(b) || a.length !== b.length) return false;
        for (let i = 0; i < a.length; i++) {
          const hasA = Object.prototype.hasOwnProperty.call(a, i);
          const hasB = Object.prototype.hasOwnProperty.call(b, i);
          if (strictMode && hasA !== hasB) return false;
          if (!innerDeepEqual(a[i], b[i], strictMode, memos)) return false;
        }
      } else if (a instanceof Error || tagA === '[object Error]') {
        if (a.name !== b.name || a.message !== b.message) return false;
        const hasCauseA = Object.prototype.hasOwnProperty.call(a, 'cause');
        const hasCauseB = Object.prototype.hasOwnProperty.call(b, 'cause');
        if (hasCauseA !== hasCauseB) return false;
        if (hasCauseA && !innerDeepEqual(a.cause, b.cause, strictMode, memos)) return false;
      } else if (a instanceof Set || tagA === '[object Set]') {
        if (a.size !== b.size) return false;
        const bItems = Array.from(b);
        const matched = new Array(bItems.length).fill(false);
        for (const itemA of a) {
          let found = false;
          for (let j = 0; j < bItems.length; j++) {
            if (!matched[j] && innerDeepEqual(itemA, bItems[j], strictMode, memos)) {
              matched[j] = true;
              found = true;
              break;
            }
          }
          if (!found) return false;
        }
      } else if (a instanceof Map || tagA === '[object Map]') {
        if (a.size !== b.size) return false;
        const bEntries = Array.from(b.entries());
        const matched = new Array(bEntries.length).fill(false);
        for (const [kA, vA] of a.entries()) {
          let found = false;
          for (let j = 0; j < bEntries.length; j++) {
            if (!matched[j] &&
                innerDeepEqual(kA, bEntries[j][0], strictMode, memos) &&
                innerDeepEqual(vA, bEntries[j][1], strictMode, memos)) {
              matched[j] = true;
              found = true;
              break;
            }
          }
          if (!found) return false;
        }
      }

      if (isViewA && typeof a.length === 'number' && a.length >= 65536) {
        return true;
      }
      const keysA = ownComparableKeys(a, strictMode);
      const keysB = ownComparableKeys(b, strictMode);
      if (keysA.length !== keysB.length) return false;
      const startIdx = isViewA && typeof a.length === 'number' ? a.length : 0;
      for (let i = startIdx; i < keysA.length; i++) {
        const key = keysA[i];
        if (!Object.prototype.hasOwnProperty.call(b, key)) return false;
        if (!innerDeepEqual(a[key], b[key], strictMode, memos)) return false;
      }
      return true;
    } finally {
      memos.a.delete(a);
      memos.b.delete(b);
    }
  }

  function isDeepStrictEqual(a, b) {
    return innerDeepEqual(a, b, true, null);
  }

  function isDeepEqual(a, b) {
    return innerDeepEqual(a, b, false, null);
  }

  // ---- util.inspect & util.format ----
  function inspectValue(val, opts, depth, seen) {
    if (inspectMod) return inspectMod.utilInspect(val, opts);
    return String(val);
  }

  function addNumSep(str) {
    if (typeof str !== 'string' || str.length < 4) return str;
    if (str.includes('e') || str.includes('E') || str === 'NaN' || str === 'Infinity' || str === '-Infinity') return str;
    let sign = '';
    let s = str;
    if (s[0] === '-' || s[0] === '+') { sign = s[0]; s = s.slice(1); }
    let suffix = '';
    if (s.endsWith('n')) { suffix = 'n'; s = s.slice(0, -1); }
    const dot = s.indexOf('.');
    let intPart = dot === -1 ? s : s.slice(0, dot);
    let fracPart = dot === -1 ? '' : s.slice(dot + 1);
    if (intPart.length >= 4 && /^\d+$/.test(intPart)) {
      let out = '';
      for (let i = intPart.length; i > 0; i -= 3) {
        const start = Math.max(0, i - 3);
        out = (start > 0 ? '_' : '') + intPart.slice(start, i) + out;
      }
      intPart = out;
    }
    if (fracPart.length >= 4 && /^\d+$/.test(fracPart)) {
      let out = '';
      for (let i = 0; i < fracPart.length; i += 3) {
        out += (i > 0 ? '_' : '') + fracPart.slice(i, i + 3);
      }
      fracPart = out;
    }
    return sign + intPart + (dot === -1 ? '' : '.' + fracPart) + suffix;
  }

  function formatPercentSObject(v, opts) {
    if (typeof v === 'function') return String(v);
    if (typeof v === 'object' && v !== null) {
      let proto = null;
      let isArr = false;
      try { proto = Object.getPrototypeOf(v); } catch {}
      try { isArr = Array.isArray(v); } catch {}
      if (proto !== null) {
        let ts;
        try { ts = v.toString; } catch { ts = undefined; }
        let isBuiltinToString = false;
        try {
          isBuiltinToString =
            ts === Object.prototype.toString ||
            (isArr && ts === Array.prototype.toString) ||
            (v instanceof Date && ts === Date.prototype.toString) ||
            (v instanceof RegExp && ts === RegExp.prototype.toString) ||
            (v instanceof Error && ts === Error.prototype.toString) ||
            ArrayBuffer.isView(v);
        } catch {
          isBuiltinToString = true;
        }
        if (typeof ts === 'function' && !isBuiltinToString) {
          try { return String(v); } catch {}
        }
      }
      const sOpts = Object.assign({}, opts || {}, { depth: 0, colors: false });
      let out = utilApi.inspect(v, sOpts);
      if (isArr && proto !== null && proto !== Array.prototype && out.startsWith('[')) {
        let ctorName = '';
        try { ctorName = v.constructor && typeof v.constructor.name === 'string' ? v.constructor.name : ''; } catch {}
        if (ctorName && ctorName !== 'Array') out = `${ctorName}(${v.length}) ${out}`;
      }
      return out;
    }
    return null;
  }

  function applyFormatCompat(opts, args) {
    const defSep = utilApi.inspect && utilApi.inspect.defaultOptions ? Boolean(utilApi.inspect.defaultOptions.numericSeparator) : false;
    const useSep = opts && opts.numericSeparator !== undefined ? Boolean(opts.numericSeparator) : defSep;
    if (args.length <= 1 || typeof args[0] !== 'string' || !args[0].includes('%')) {
      return { opts: useSep ? Object.assign({}, opts, { numericSeparator: true }) : opts, args };
    }
    const fmt = args[0];
    const nextArgs = args.slice();
    let newFmt = '';
    let argIdx = 1;
    for (let i = 0; i < fmt.length; i++) {
      if (fmt[i] !== '%' || i + 1 >= fmt.length) {
        newFmt += fmt[i];
        continue;
      }
      const code = fmt[i + 1];
      if (code === '%') {
        newFmt += '%%';
        i++;
        continue;
      }
      if (argIdx >= nextArgs.length) {
        newFmt += '%' + code;
        i++;
        continue;
      }
      if (code === 'd' || code === 'i' || code === 'f') {
        if (useSep) {
          const v = nextArgs[argIdx];
          let numStr;
          if (typeof v === 'bigint') {
            numStr = code === 'f' ? addNumSep(String(Number(v))) : addNumSep(v.toString() + 'n');
          } else if (typeof v === 'symbol') {
            numStr = 'NaN';
          } else {
            const n = code === 'i' ? parseInt(v, 10) : (code === 'f' ? parseFloat(v) : Number(v));
            numStr = Object.is(n, -0) ? '-0' : addNumSep(String(n));
          }
          nextArgs[argIdx++] = numStr;
          newFmt += '%s';
        } else {
          argIdx++;
          newFmt += '%' + code;
        }
        i++;
        continue;
      }
      if (code === 's') {
        const v = nextArgs[argIdx];
        if (useSep && typeof v === 'number') {
          nextArgs[argIdx++] = Object.is(v, -0) ? '-0' : addNumSep(String(v));
        } else if (useSep && typeof v === 'bigint') {
          nextArgs[argIdx++] = addNumSep(v.toString() + 'n');
        } else if (typeof v === 'function' || (typeof v === 'object' && v !== null)) {
          nextArgs[argIdx++] = formatPercentSObject(v, opts);
        } else {
          argIdx++;
        }
        newFmt += '%s';
        i++;
        continue;
      }
      if (code === 'j' || code === 'o' || code === 'O' || code === 'c') {
        argIdx++;
        newFmt += '%' + code;
        i++;
        continue;
      }
      newFmt += '%';
    }
    nextArgs[0] = newFmt;
    return { opts: useSep ? Object.assign({}, opts, { numericSeparator: true }) : opts, args: nextArgs };
  }

  function formatWithOptions(inspectOptions, ...args) {
    if (inspectMod) {
      if (typeof inspectOptions !== 'object' || inspectOptions === null) {
        return inspectMod.formatUtilWithOptions(inspectOptions, ...args);
      }
      const adj = applyFormatCompat(inspectOptions, args);
      return inspectMod.formatUtilWithOptions(adj.opts, ...adj.args);
    }
    return args.map(String).join(' ');
  }

  function format(...args) {
    if (inspectMod) {
      const defSep = utilApi.inspect && utilApi.inspect.defaultOptions ? Boolean(utilApi.inspect.defaultOptions.numericSeparator) : false;
      if (defSep || (args.length > 1 && typeof args[0] === 'string' && args[0].includes('%'))) {
        const adj = applyFormatCompat(defSep ? { numericSeparator: true } : {}, args);
        return inspectMod.formatUtilWithOptions(adj.opts, ...adj.args);
      }
      return inspectMod.formatUtil(...args);
    }
    return args.map(String).join(' ');
  }

  function callbackify(original) {
    if (typeof original !== 'function') argError('ERR_INVALID_ARG_TYPE', `The "original" argument must be of type function. Received ${formatInvalidTypeVal(original)}`);
    function callbackified(...args) {
      const cb = args.pop();
      if (typeof cb !== 'function') argError('ERR_INVALID_ARG_TYPE', `The last argument must be of type function. Received ${formatInvalidTypeVal(cb)}`);
      const next = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
      let ret;
      try {
        ret = Reflect.apply(original, this, args);
      } catch (syncErr) {
        next(() => cb.call(this, syncErr));
        return;
      }
      Promise.resolve(ret).then(
        val => next(() => cb.call(this, null, val)),
        err => next(() => {
          if (!err) {
            const wrapped = new Error('Promise was rejected with a falsy value');
            wrapped.code = 'ERR_FALSY_VALUE_REJECTION';
            wrapped.reason = err;
            cb.call(this, wrapped);
          } else {
            cb.call(this, err);
          }
        }),
      );
    }
    const AsyncFnProto = Object.getPrototypeOf(async function() {});
    const origProto = Object.getPrototypeOf(original);
    if (origProto !== AsyncFnProto) {
      Object.setPrototypeOf(callbackified, origProto);
    }
    const descs = Object.getOwnPropertyDescriptors(original);
    if (descs.length && typeof descs.length.value === 'number') {
      descs.length.value = descs.length.value + 1;
    } else if (descs.length) {
      descs.length = { value: 0, writable: false, enumerable: false, configurable: true };
    } else {
      descs.length = { value: (typeof original.length === 'number' ? original.length : 0) + 1, writable: false, enumerable: false, configurable: true };
    }
    if (descs.name && typeof descs.name.value === 'string') {
      descs.name.value = descs.name.value + 'Callbackified';
    }
    Object.defineProperties(callbackified, descs);
    return callbackified;
  }


  return { isDeepStrictEqual, isDeepEqual, inspectValue, format, formatWithOptions, callbackify };
};

globalThis.__home_tool_init_assert_base = function(deps) {
  const { Buffer, assert, strict, AssertionError, utilApi, utilTypes, argError, formatInvalidTypeVal, isDeepStrictEqual, isDeepEqual, inspectValue, format } = deps;
  // ---- Expanded node:assert & node:assert/strict ----
  function failAssert(actual, expected, operator, message, stackStartFn, defaultMessage) {
    if (message instanceof Error || utilTypes.isNativeError(message)) throw message;
    const hasCustomMsg = typeof message === 'string';
    const Ctor = (assert && typeof assert.AssertionError === 'function') ? assert.AssertionError : AssertionError;
    const opts = Object.create(null);
    opts.actual = actual;
    opts.expected = expected;
    opts.operator = operator;
    if (hasCustomMsg) opts.message = message;
    else if (typeof defaultMessage === 'string') opts.message = defaultMessage;
    opts.stackStartFn = stackStartFn;
    const err = new Ctor(opts);
    if (!hasCustomMsg) err.generatedMessage = true;
    if (stackStartFn && typeof Error.captureStackTrace === 'function') {
      Error.captureStackTrace(err, stackStartFn);
    }
    throw err;
  }

  function validateErrorSpecArg(error) {
    if (error === undefined || error === null) return;
    if (typeof error === 'function' || utilTypes.isRegExp(error)) return;
    if (typeof error === 'object') {
      if (!(error instanceof Error) && !utilTypes.isNativeError(error) && Object.keys(error).length === 0) {
        argError('ERR_INVALID_ARG_VALUE', "The argument 'error' may not be an empty object. Received {}");
      }
      return;
    }
    argError('ERR_INVALID_ARG_TYPE', `The "error" argument must be of type Object, Error, Function, or RegExp. Received ${formatInvalidTypeVal(error)}`);
  }

  function matchesErrorSpec(actual, expected) {
    if (expected === undefined || expected === null) return true;
    if (utilTypes.isRegExp(expected)) {
      if (actual && typeof actual === 'object') {
        const msg = actual.message !== undefined ? String(actual.message) : '';
        if (expected.test(msg)) return true;
        const name = actual.name !== undefined ? String(actual.name) : 'Error';
        const codeTag = actual.code !== undefined ? ` [${actual.code}]` : '';
        if (expected.test(`${name}${codeTag}: ${msg}`)) return true;
        try { if (expected.test(String(actual))) return true; } catch (_) {}
        return false;
      }
      return expected.test(String(actual));
    }
    if (typeof expected === 'function') {
      if (expected.prototype !== undefined && actual instanceof expected) return true;
      if (expected === Error || Error.isPrototypeOf(expected)) return false;
      return expected(actual) === true;
    }
    if (typeof expected === 'object') {
      if (actual === null || (typeof actual !== 'object' && typeof actual !== 'function')) return false;
      if (expected instanceof Error) {
        if (!(actual instanceof expected.constructor) && actual.name !== expected.name) return false;
        if (actual.name !== expected.name) return false;
        if (actual.message !== expected.message) return false;
      }
      const keys = Object.keys(expected);
      for (let i = 0; i < keys.length; i++) {
        const key = keys[i];
        const expVal = expected[key];
        if (!(key in actual) && actual[key] === undefined) return false;
        const actVal = actual[key];
        if (expVal instanceof RegExp) {
          if (actVal instanceof RegExp) {
            if (!isDeepStrictEqual(actVal, expVal)) return false;
          } else if (typeof actVal !== 'string' || !expVal.test(actVal)) {
            return false;
          }
        } else if (key === 'cause' && expVal !== null && typeof expVal === 'object' && actVal !== null && typeof actVal === 'object' && (actVal instanceof Error || expVal instanceof Error)) {
          if (!matchesErrorSpec(actVal, expVal)) return false;
        } else if (!isDeepStrictEqual(actVal, expVal)) {
          return false;
        }
      }
      return true;
    }
    return false;
  }

  assert.equal = function equal(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    // eslint-disable-next-line eqeqeq
    if (actual != expected && !(Number.isNaN(actual) && Number.isNaN(expected))) failAssert(actual, expected, '==', message);
  };
  assert.notEqual = function notEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    // eslint-disable-next-line eqeqeq
    if (actual == expected || (Number.isNaN(actual) && Number.isNaN(expected))) failAssert(actual, expected, '!=', message);
  };
  assert.deepEqual = function deepEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (!isDeepEqual(actual, expected)) failAssert(actual, expected, 'deepEqual', message);
  };
  assert.notDeepEqual = function notDeepEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (isDeepEqual(actual, expected)) failAssert(actual, expected, 'notDeepEqual', message);
  };
  assert.deepStrictEqual = function deepStrictEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (!isDeepStrictEqual(actual, expected)) failAssert(actual, expected, 'deepStrictEqual', message);
  };
  assert.notDeepStrictEqual = function notDeepStrictEqual(actual, expected, message) {
    if (arguments.length < 2) argError('ERR_MISSING_ARGS', 'The actual and expected arguments must be specified');
    if (isDeepStrictEqual(actual, expected)) failAssert(actual, expected, 'notDeepStrictEqual', message);
  };
  assert.throws = function throws(fn, error, message) {
    if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
    let ambiguousStr;
    if (typeof error === 'string' && arguments.length < 3) {
      ambiguousStr = error;
      message = error;
      error = undefined;
    }
    validateErrorSpecArg(error);
    let caught = false, thrown;
    try { fn(); } catch (e) { caught = true; thrown = e; }
    if (!caught) {
      const nameTag = (typeof error === 'function' && error.name) ? ` (${error.name})` : '';
      const customMsg = typeof message === 'string'
        ? `Missing expected exception${nameTag}: ${message}`
        : (message instanceof Error ? message : undefined);
      failAssert(undefined, error, 'throws', customMsg, throws, `Missing expected exception${nameTag}.`);
    }
    if (ambiguousStr !== undefined) {
      if (thrown === ambiguousStr) {
        argError('ERR_AMBIGUOUS_ARGUMENT', `The "error/message" argument is ambiguous. The error "${thrown}" is identical to the message.`);
      }
      if (thrown && typeof thrown === 'object' && thrown.message === ambiguousStr) {
        argError('ERR_AMBIGUOUS_ARGUMENT', `The "error/message" argument is ambiguous. The error message "${thrown.message}" is identical to the message.`);
      }
    }
    if (error !== undefined) {
      if (typeof error === 'function' && !(error.prototype !== undefined && thrown instanceof error) && error !== Error && !Error.isPrototypeOf(error)) {
        const res = error(thrown);
        if (res !== true) {
          if (message instanceof Error) throw message;
          const fnName = error.name ? `"${error.name}" ` : '';
          const inspected = typeof utilApi.inspect === 'function' ? utilApi.inspect(res) : String(res);
          const caughtStr = thrown && typeof thrown === 'object' ? `${thrown.name || 'Error'}: ${thrown.message || ''}` : String(thrown);
          failAssert(thrown, error, 'throws', message, throws, `The ${fnName}validation function is expected to return "true". Received ${inspected}\n\nCaught error:\n\n${caughtStr}`);
        }
        return;
      }
      if (!matchesErrorSpec(thrown, error)) {
        if (message instanceof Error) throw message;
        let defaultMsg = 'Thrown error did not match expected specification';
        if (utilTypes.isRegExp(error)) {
          const inputStr = String(thrown);
          const inspectedInput = typeof utilApi.inspect === 'function' ? utilApi.inspect(inputStr) : `'${inputStr}'`;
          defaultMsg = `The input did not match the regular expression ${error}. Input:\n\n${inspectedInput}\n`;
        } else if (typeof error === 'function') {
          const expName = error.name || 'Error';
          const errMsg = thrown && typeof thrown === 'object' && thrown.message !== undefined ? String(thrown.message) : '';
          if (thrown && typeof thrown === 'object' && thrown.name === expName) {
            defaultMsg = errMsg
              ? `The error is expected to be an instance of "${expName}". Received an error with identical name but a different prototype.\n\nError message:\n\n${errMsg}`
              : `The error is expected to be an instance of "${expName}". Received an error with identical name but a different prototype.`;
          } else {
            let actName;
            if (typeof thrown === 'symbol') actName = String(thrown);
            else if (Array.isArray(thrown)) actName = '[Array]';
            else actName = (thrown && typeof thrown === 'object' && thrown.constructor && thrown.constructor.name) || typeof thrown;
            defaultMsg = errMsg
              ? `The error is expected to be an instance of "${expName}". Received "${actName}"\n\nError message:\n\n${errMsg}`
              : `The error is expected to be an instance of "${expName}". Received "${actName}"`;
          }
        } else if (typeof error === 'object' && error !== null) {
          const fmt = (v) => (typeof utilApi.inspect === 'function' ? utilApi.inspect(v, { colors: false, compact: false }) : String(v));
          if (thrown === null || (typeof thrown !== 'object' && typeof thrown !== 'function')) {
            const actStr = fmt(thrown);
            const expLines = fmt(error).split('\n').map(l => `- ${l}`).join('\n');
            const diffBody = `+ actual - expected\n\n+ ${actStr}\n${expLines}\n`;
            if (typeof message === 'string') {
              failAssert(thrown, error, 'throws', `${message}\n${diffBody}`, throws);
            } else {
              failAssert(thrown, error, 'throws', undefined, throws, `Expected values to be strictly deep-equal:\n${diffBody}`);
            }
          }
          const fmtInline = (v) => (typeof utilApi.inspect === 'function' ? utilApi.inspect(v, { colors: false }) : String(v));
          const errKeys = (error instanceof Error
            ? Array.from(new Set(['name', 'message', ...Object.keys(error)]))
            : Object.keys(error)
          ).sort();
          const lines = ['  Comparison {'];
          for (let i = 0; i < errKeys.length; i++) {
            const k = errKeys[i];
            const comma = i < errKeys.length - 1 ? ',' : '';
            const hasOnThrown = Boolean(thrown && typeof thrown === 'object' && (k in thrown));
            const aVal = hasOnThrown ? thrown[k] : undefined;
            const eVal = error[k];
            const matched = hasOnThrown && (utilTypes.isRegExp(eVal) ? (typeof aVal === 'string' && eVal.test(aVal)) : isDeepStrictEqual(aVal, eVal));
            if (matched) {
              lines.push(`    ${k}: ${fmtInline(aVal)}${comma}`);
            } else {
              if (hasOnThrown) lines.push(`+   ${k}: ${fmtInline(aVal)}${comma}`);
              lines.push(`-   ${k}: ${fmtInline(eVal)}${comma}`);
            }
          }
          lines.push('  }');
          defaultMsg = `Expected values to be strictly deep-equal:\n+ actual - expected\n\n${lines.join('\n')}\n`;
        }
        failAssert(thrown, error, 'throws', message, throws, defaultMsg);
      }
    }
  };
  assert.doesNotThrow = function doesNotThrow(fn, error, message) {
    if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
    if (typeof error === 'string') { message = error; error = undefined; }
    if (error !== undefined && !utilTypes.isRegExp(error) && typeof error !== 'function') {
      argError('ERR_INVALID_ARG_TYPE', `The "expected" argument must be of type Function or RegExp. Received ${formatInvalidTypeVal(error)}`);
    }
    try { fn(); } catch (e) {
      if (error === undefined || matchesErrorSpec(e, error)) {
        const detail = e && e.message ? e.message : String(e);
        const fullMsg = message instanceof Error
          ? `Got unwanted exception: ${message.message}\nActual message: "${detail}"`
          : (typeof message === 'string'
            ? `Got unwanted exception: ${message}\nActual message: "${detail}"`
            : `Got unwanted exception.\nActual message: "${detail}"`);
        failAssert(e, error, 'doesNotThrow', fullMsg, doesNotThrow);
      }
      throw e;
    }
  };
  function isThenableObj(v) {
    return v !== null && typeof v === 'object' && typeof v.then === 'function' && typeof v.catch === 'function';
  }
  function formatInvalidReturnVal(v) {
    if (v === undefined) return 'undefined';
    if (v === null) return 'null';
    if (typeof v === 'function') return `function ${v.name || ''}`.trim();
    if (typeof v === 'object') return `an instance of ${(v.constructor && v.constructor.name) || 'Object'}`;
    return `type ${typeof v} (${String(v)})`;
  }
  assert.rejects = async function rejects(asyncFn, error, message) {
    if (typeof error === 'string') { message = error; error = undefined; }
    if (typeof asyncFn !== 'function' && !isThenableObj(asyncFn)) {
      argError('ERR_INVALID_ARG_TYPE', `The "promiseFn" argument must be of type function or an instance of Promise. Received ${formatInvalidTypeVal(asyncFn)}`);
    }
    let promise;
    if (typeof asyncFn === 'function') {
      // Synchronous throws from promiseFn propagate directly as rejected promise.
      promise = asyncFn();
      if (!isThenableObj(promise)) {
        argError('ERR_INVALID_RETURN_VALUE', `Expected instance of Promise to be returned from the "promiseFn" function but got ${formatInvalidReturnVal(promise)}.`);
      }
    } else {
      promise = asyncFn;
    }
    let caught = false, thrown;
    try {
      await promise;
    } catch (e) { caught = true; thrown = e; }
    if (!caught) {
      const nameTag = (typeof error === 'function' && error.name) ? ` (${error.name})` : '';
      failAssert(undefined, error, 'rejects', message, rejects, `Missing expected rejection${nameTag}.`);
    }
    validateErrorSpecArg(error);
    if (error !== undefined) {
      if (typeof error === 'function' && !(error.prototype !== undefined && thrown instanceof error) && error !== Error && !Error.isPrototypeOf(error)) {
        const res = error(thrown);
        if (res !== true) {
          if (message instanceof Error) throw message;
          const fnName = error.name ? `"${error.name}" ` : '';
          const inspected = typeof utilApi.inspect === 'function' ? utilApi.inspect(res) : String(res);
          const caughtStr = thrown && typeof thrown === 'object' ? `${thrown.name || 'Error'}: ${thrown.message || ''}` : String(thrown);
          failAssert(thrown, error, 'rejects', message, rejects, `The ${fnName}validation function is expected to return "true". Received ${inspected}\n\nCaught error:\n\n${caughtStr}`);
        }
        return;
      }
      if (!matchesErrorSpec(thrown, error)) {
        if (message instanceof Error) throw message;
        failAssert(thrown, error, 'rejects', message, undefined, 'Rejected error did not match expected specification');
      }
    }
  };
  assert.doesNotReject = async function doesNotReject(asyncFn, error, message) {
    if (typeof error === 'string') { message = error; error = undefined; }
    if (error !== undefined && !utilTypes.isRegExp(error) && typeof error !== 'function') {
      argError('ERR_INVALID_ARG_TYPE', 'The "error" argument must be of type function or an instance of RegExp.');
    }
    if (typeof asyncFn !== 'function' && !isThenableObj(asyncFn)) {
      argError('ERR_INVALID_ARG_TYPE', `The "promiseFn" argument must be of type function or an instance of Promise. Received ${formatInvalidTypeVal(asyncFn)}`);
    }
    let promise;
    if (typeof asyncFn === 'function') {
      // Synchronous throws from promiseFn propagate directly without invoking error matcher.
      promise = asyncFn();
      if (!isThenableObj(promise)) {
        argError('ERR_INVALID_RETURN_VALUE', `Expected instance of Promise to be returned from the "promiseFn" function but got ${formatInvalidReturnVal(promise)}.`);
      }
    } else {
      promise = asyncFn;
    }
    try {
      await promise;
    } catch (e) {
      if (error === undefined || matchesErrorSpec(e, error)) {
        const detail = e && e.message ? e.message : String(e);
        const fullMsg = message instanceof Error
          ? message
          : (typeof message === 'string'
            ? `Got unwanted rejection: ${message}\nActual message: "${detail}"`
            : `Got unwanted rejection.\nActual message: "${detail}"`);
        failAssert(e, undefined, 'doesNotReject', fullMsg, doesNotReject);
      }
      throw e;
    }
  };
  assert.match = function match(string, regexp, message) {
    if (!utilTypes.isRegExp(regexp)) argError('ERR_INVALID_ARG_TYPE', `The "regexp" argument must be of type RegExp. Received ${formatInvalidTypeVal(regexp)}`);
    if (typeof string !== 'string') {
      const recv = (typeof string === 'object' && string !== null && typeof utilApi.inspect === 'function')
        ? `type object (${utilApi.inspect(string, { colors: false })})`
        : formatInvalidTypeVal(string);
      failAssert(string, regexp, 'match', message, match, `The "string" argument must be of type string. Received ${recv}`);
    }
    if (!regexp.test(string)) {
      const inspectedStr = typeof utilApi.inspect === 'function' ? utilApi.inspect(string, { colors: false }) : JSON.stringify(string);
      failAssert(string, regexp, 'match', message, match, `The input did not match the regular expression ${regexp}. Input:\n\n${inspectedStr}\n`);
    }
  };
  assert.doesNotMatch = function doesNotMatch(string, regexp, message) {
    if (!utilTypes.isRegExp(regexp)) argError('ERR_INVALID_ARG_TYPE', `The "regexp" argument must be of type RegExp. Received ${formatInvalidTypeVal(regexp)}`);
    if (typeof string !== 'string') {
      const recv = (typeof string === 'object' && string !== null && typeof utilApi.inspect === 'function')
        ? `type object (${utilApi.inspect(string, { colors: false })})`
        : formatInvalidTypeVal(string);
      failAssert(string, regexp, 'doesNotMatch', message, doesNotMatch, `The "string" argument must be of type string. Received ${recv}`);
    }
    if (regexp.test(string)) {
      const inspectedStr = typeof utilApi.inspect === 'function' ? utilApi.inspect(string, { colors: false }) : JSON.stringify(string);
      failAssert(string, regexp, 'doesNotMatch', message, doesNotMatch, `The input was expected to not match the regular expression ${regexp}. Input:\n\n${inspectedStr}\n`);
    }
  };
  assert.ifError = function ifError(err) {
    if (err !== null && err !== undefined) {
      let detail;
      if (typeof err === 'object') {
        const msg = err.message;
        if (typeof msg === 'string') {
          if (msg.length > 0) detail = msg;
          else {
            const ctor = err.constructor;
            detail = (ctor && ctor.name) ? ctor.name : '';
          }
        } else if (typeof utilApi.inspect === 'function') {
          detail = utilApi.inspect(err);
        } else {
          detail = String(err);
        }
      } else if (typeof utilApi.inspect === 'function') {
        detail = utilApi.inspect(err);
      } else {
        detail = String(err);
      }
      failAssert(err, null, 'ifError', `ifError got unwanted exception: ${detail}`, ifError);
    }
  };
  let warnedAssertFailDep = false;
  assert.fail = function fail(actual, expected, message, operator, stackStartFn) {
    const Ctor = (assert && typeof assert.AssertionError === 'function') ? assert.AssertionError : AssertionError;
    if (arguments.length <= 1) {
      if (actual instanceof Error) throw actual;
      const msg = typeof actual === 'string' ? actual : 'Failed';
      const opts = Object.create(null);
      opts.actual = undefined;
      opts.expected = undefined;
      opts.operator = 'fail';
      opts.message = msg;
      opts.stackStartFn = fail;
      const err = new Ctor(opts);
      err.generatedMessage = typeof actual !== 'string';
      throw err;
    }
    if (!warnedAssertFailDep) {
      warnedAssertFailDep = true;
      if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
        globalThis.process.emitWarning(
          'assert.fail() with more than one argument is deprecated. Please use assert.strictEqual() instead or only pass a message.',
          'DeprecationWarning',
          'DEP0094',
        );
      }
    }
    if (message instanceof Error) throw message;
    const fmtVal = v => typeof v === 'string' ? `'${v}'` : inspectValue(v, {}, 0, null);
    const op = operator !== undefined ? operator : (message !== undefined ? 'fail' : '!=');
    const msg = typeof message === 'string' ? message : `${fmtVal(actual)} ${op} ${fmtVal(expected)}`;
    const opts = Object.create(null);
    opts.actual = actual;
    opts.expected = expected;
    opts.operator = op;
    opts.message = msg;
    opts.stackStartFn = typeof stackStartFn === 'function' ? stackStartFn : fail;
    const err = new Ctor(opts);
    err.generatedMessage = typeof message !== 'string';
    throw err;
  };
  strict.fail = assert.fail;
  strict.deepEqual = assert.deepStrictEqual;
  strict.notDeepEqual = assert.notDeepStrictEqual;
  strict.deepStrictEqual = assert.deepStrictEqual;
  strict.notDeepStrictEqual = assert.notDeepStrictEqual;
  strict.throws = assert.throws;
  strict.doesNotThrow = assert.doesNotThrow;
  strict.rejects = assert.rejects;
  strict.doesNotReject = assert.doesNotReject;
  strict.match = assert.match;
  strict.doesNotMatch = assert.doesNotMatch;
  strict.ifError = assert.ifError;
  strict.fail = assert.fail;


};

globalThis.__home_tool_init_bun_secrets = function(bunApi) {
    // Native Bun.secrets (macOS Keychain via `security -i` stdin / Linux Secret Service via `secret-tool`)
    if (!bunApi.secrets) {
      const secQuote = (s) => '"' + String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/[\r\n]/g, '') + '"';
      bunApi.secrets = {
        async get(opts) {
          const service = String((opts && opts.service) || '');
          const name = String((opts && opts.name) || '');
          if (!service || !name) return null;
          if (process.platform === 'darwin') {
            const p = bunApi.spawn(['/usr/bin/security', 'find-generic-password', '-s', service, '-a', name, '-w'], {
              stdin: 'ignore', stdout: 'pipe', stderr: 'ignore',
            });
            const [out, code] = await Promise.all([new HomeResponse(p.stdout).text(), p.exited]);
            return code === 0 ? out.replace(/\r?\n$/, '') : null;
          }
          const tool = bunApi.which('secret-tool');
          if (!tool) return null;
          const p = bunApi.spawn([tool, 'lookup', 'service', service, 'name', name], {
            stdin: 'ignore', stdout: 'pipe', stderr: 'ignore',
          });
          const [out, code] = await Promise.all([new HomeResponse(p.stdout).text(), p.exited]);
          return code === 0 ? out.replace(/\r?\n$/, '') : null;
        },
        async set(opts) {
          const service = String((opts && opts.service) || '');
          const name = String((opts && opts.name) || '');
          const value = String((opts && opts.value) ?? '');
          if (!service || !name) throw new TypeError('Bun.secrets.set requires service and name');
          if (process.platform === 'darwin') {
            // Pass command over stdin to `security -i` so the secret never appears in argv/ps.
            const script = `add-generic-password -U -s ${secQuote(service)} -a ${secQuote(name)} -w ${secQuote(value)}\n`;
            const p = bunApi.spawn(['/usr/bin/security', '-i'], {
              stdin: encodeUtf8(script), stdout: 'ignore', stderr: 'pipe',
            });
            const [err, code] = await Promise.all([new HomeResponse(p.stderr).text(), p.exited]);
            // `security -i` can exit 0 even when an interactive command fails, writing the error to stderr.
            if (code !== 0 || err.trim().length > 0) {
              throw new Error(err.trim() || 'Failed to store secret in macOS Keychain');
            }
            return;
          }
          const tool = bunApi.which('secret-tool');
          if (!tool) throw new Error('secret-tool (libsecret) is required to store secrets on Linux');
          const p = bunApi.spawn([tool, 'store', `--label=${service}`, 'service', service, 'name', name], {
            stdin: encodeUtf8(value), stdout: 'ignore', stderr: 'pipe',
          });
          const [err, code] = await Promise.all([new HomeResponse(p.stderr).text(), p.exited]);
          if (code !== 0) throw new Error(err.trim() || 'Failed to store secret via secret-tool');
        },
        async delete(opts) {
          const service = String((opts && opts.service) || '');
          const name = String((opts && opts.name) || '');
          if (!service || !name) return false;
          if (process.platform === 'darwin') {
            const p = bunApi.spawn(['/usr/bin/security', 'delete-generic-password', '-s', service, '-a', name], {
              stdin: 'ignore', stdout: 'ignore', stderr: 'ignore',
            });
            return (await p.exited) === 0;
          }
          const tool = bunApi.which('secret-tool');
          if (!tool) return false;
          const p = bunApi.spawn([tool, 'clear', 'service', service, 'name', name], {
            stdin: 'ignore', stdout: 'ignore', stderr: 'ignore',
          });
          return (await p.exited) === 0;
        },
      };
    }
};

globalThis.__home_tool_init_intl_fallback = function() {
    if (typeof globalThis.Intl === 'undefined') {
      const MONTHS_EN = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
      const MONTHS_EN_LONG = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
      const MONTHS_ES = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];
      const WEEKDAYS_EN_SHORT = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
      const WEEKDAYS_EN_LONG = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
      const pad2 = n => String(n).padStart(2, '0');
      const resolveLocalTz = () => {
        if (typeof tzLocalNameNative === 'function') {
          const z = tzLocalNameNative();
          if (typeof z === 'string' && z.length > 0) return z;
        }
        return (process.env && process.env.TZ) || 'UTC';
      };
      const computeTzParts = (dt, tz) => {
        const ms = dt.getTime();
        if (!Number.isFinite(ms)) throw new RangeError('Invalid time value');
        if (typeof tzPartsNative === 'function') {
          const raw = tzPartsNative(ms, tz);
          if (typeof raw === 'string' && raw.length > 2) {
            const arr = JSON.parse(raw);
            return { y: arr[0], m: arr[1], day: arr[2], h: arr[3], min: arr[4], sec: arr[5], wd: arr[6] };
          }
        }
        return {
          y: dt.getUTCFullYear(),
          m: dt.getUTCMonth() + 1,
          day: dt.getUTCDate(),
          h: dt.getUTCHours(),
          min: dt.getUTCMinutes(),
          sec: dt.getUTCSeconds(),
          wd: dt.getUTCDay(),
        };
      };
      function DateTimeFormat(locale, opts) {
        if (!(this instanceof DateTimeFormat)) return new DateTimeFormat(locale, opts);
        const o = opts && typeof opts === 'object' ? { ...opts } : {};
        this._locale = Array.isArray(locale) ? (locale[0] || 'en-US') : (locale || 'en-US');
        this._opts = o;
        this._tz = o.timeZone ? String(o.timeZone) : resolveLocalTz();
        if (o.timeZone && typeof tzPartsNative === 'function') {
          if (tzPartsNative(0, this._tz) === null) {
            throw new RangeError(`Invalid time zone specified: ${this._tz}`);
          }
        }
      }
      DateTimeFormat.prototype.resolvedOptions = function resolvedOptions() {
        return { locale: this._locale, timeZone: this._tz, calendar: 'gregory', numberingSystem: 'latn' };
      };
      DateTimeFormat.prototype.formatToParts = function formatToParts(d) {
        const dt = d instanceof Date ? d : new Date(d ?? Date.now());
        const p = computeTzParts(dt, this._tz);
        const parts = [];
        const o = this._opts;
        if (o.weekday) {
          parts.push({ type: 'weekday', value: o.weekday === 'long' ? WEEKDAYS_EN_LONG[p.wd] : WEEKDAYS_EN_SHORT[p.wd] });
          parts.push({ type: 'literal', value: ', ' });
        }
        parts.push(
          { type: 'year', value: String(p.y) }, { type: 'literal', value: '-' },
          { type: 'month', value: o.month === 'short' ? MONTHS_EN[p.m - 1] : (o.month === 'long' ? MONTHS_EN_LONG[p.m - 1] : pad2(p.m)) }, { type: 'literal', value: '-' },
          { type: 'day', value: pad2(p.day) }, { type: 'literal', value: ' ' },
          { type: 'hour', value: pad2(p.h) }, { type: 'literal', value: ':' },
          { type: 'minute', value: pad2(p.min) }, { type: 'literal', value: ':' },
          { type: 'second', value: pad2(p.sec) },
        );
        return parts;
      };
      DateTimeFormat.prototype.format = function format(d) {
        const dt = d instanceof Date ? d : new Date(d ?? Date.now());
        const p = computeTzParts(dt, this._tz);
        const mi = p.m - 1;
        const o = this._opts;
        if (o.hour && !o.year && !o.month && !o.day) {
          return o.minute ? `${pad2(p.h)}:${pad2(p.min)}` : pad2(p.h);
        }
        if (o.month === 'short' && o.day) {
          const isEs = String(this._locale).toLowerCase().startsWith('es');
          const names = isEs ? MONTHS_ES : MONTHS_EN;
          const datePart = isEs
            ? (o.year ? `${p.day} ${names[mi]} ${p.y}` : `${p.day} ${names[mi]}`)
            : (o.year ? `${names[mi]} ${p.day}, ${p.y}` : `${names[mi]} ${p.day}`);
          return o.hour ? `${datePart}, ${pad2(p.h)}:${pad2(p.min)}` : datePart;
        }
        if (o.year && o.month && o.day) {
          const base = `${p.y}-${pad2(p.m)}-${pad2(p.day)}`;
          return o.hour ? `${base}, ${pad2(p.h)}:${pad2(p.min)}` : base;
        }
        return dt.toISOString();
      };
      class Segmenter {
        constructor(locale, opts) { this._locale = locale || 'en'; this._opts = opts || {}; }
        segment(str) {
          const s = String(str);
          return {
            *[Symbol.iterator]() {
              let i = 0;
              for (const ch of s) { yield { segment: ch, index: i, input: s }; i += ch.length; }
            },
          };
        }
      }
      function NumberFormat(locale, opts) {
        if (!(this instanceof NumberFormat)) return new NumberFormat(locale, opts);
        this._locale = locale || 'en-US';
        this._opts = opts || {};
      }
      NumberFormat.prototype.format = function format(n) { return String(n); };
      function Collator(locale, opts) {
        if (!(this instanceof Collator)) return new Collator(locale, opts);
        this._locale = locale || 'en-US';
        this._opts = opts || {};
      }
      Collator.prototype.compare = function compare(a, b) { return a < b ? -1 : a > b ? 1 : 0; };
      globalThis.Intl = { DateTimeFormat, Segmenter, NumberFormat, Collator };
    }

};

globalThis.__home_tool_init_app_fetch_serve = function(deps) {
  const {
    BufferCtor, HTTP_STREAM_HIGH_WATER, HeadersCtor, HomeRequest, HomeResponse, Request, Response,
    activeFetches, activeHttpStreams, builtins, encodeUtf8, endFetch, fetchStart, headersToPairs,
    httpDetach, httpFinish, httpServe, httpServeUnix, httpStop, httpStreamChunk, httpStreamEnd,
    httpStreamStart, isBlobLike, isFormDataObj, mimeForPath, readFileZeroCopy, requestState,
    responseState, toUint8, drainStreamToBytes, serializeFormDataAsync, serializeFormDataEntriesAsync,
  } = deps;
  // -------------------------------------------------------------------------
  // Native Non-blocking fetch()
  // -------------------------------------------------------------------------

  function parseFetchCompressOption(opt) {
    if (opt === undefined || opt === null || opt === false) return null;
    if (opt === true) return { encoding: 'gzip', level: undefined };
    const validEncodings = ['gzip', 'deflate', 'br', 'zstd'];
    if (typeof opt === 'string') {
      if (!validEncodings.includes(opt)) {
        throw new TypeError("'compress' must be a boolean, 'gzip', 'deflate', 'br', 'zstd', or an options object");
      }
      return { encoding: opt, level: undefined };
    }
    if (typeof opt === 'object') {
      const enc = opt.encoding;
      if (typeof enc !== 'string' || !validEncodings.includes(enc)) {
        throw new TypeError("'compress' must be a boolean, 'gzip', 'deflate', 'br', 'zstd', or an options object");
      }
      let lvl = opt.level;
      if (lvl !== undefined) {
        const minL = enc === 'zstd' ? 1 : 0;
        const maxL = enc === 'zstd' ? 22 : (enc === 'br' ? 11 : 9);
        if (typeof lvl !== 'number' || !Number.isInteger(lvl) || lvl < minL || lvl > maxL) {
          throw new RangeError(`Invalid compress.level ${lvl} for ${enc} (expected integer ${minL}..${maxL})`);
        }
      }
      return { encoding: enc, level: lvl };
    }
    throw new TypeError("'compress' must be a boolean, 'gzip', 'deflate', 'br', 'zstd', or an options object");
  }

  const _fetchImpl = function fetch(input, init = undefined) {
    const compressSpec = (init && typeof init === 'object' && init.compress !== undefined)
      ? parseFetchCompressOption(init.compress)
      : null;
    return new Promise((resolve, reject) => {
      let url;
      let method = 'GET';
      let reqHeaders = new HeadersCtor();
      let reqBody = null;
      let signal = null;
      let redirect = 'follow';
      let decompress = true;
      let proxyUrl = null;
      let unixSocketPath = null;
      let maxDecompressedBytes = 0;

      let pendingFormData = null;
      let pendingBodyAsync = null;
      let pendingBodyStream = null;
      if (input && typeof input === 'object' && (typeof input.url === 'string' || (typeof URL === 'function' && input.url instanceof URL))) {
        if (input.bodyUsed === true) {
          reject(new TypeError('Request body is already used'));
          return;
        }
        url = typeof input.url === 'string' ? input.url : input.url.href;
        if (input.method) method = String(input.method).toUpperCase();
        if (input.headers) reqHeaders = new HeadersCtor(input.headers);
        const rs = requestState.get(input);
        const bodyFormData = rs ? rs.bodyFormData : input._bodyFormData;
        const bodyBlob = rs ? rs.bodyBlob : input._bodyBlob;
        const bodyStream = rs ? rs.bodyStream : input._bodyStream;
        const bodyBytes = rs ? rs.bodyBytes : input._bodyBytes;
        if (bodyFormData) {
          const fdInfo = bodyFormData;
          pendingBodyAsync = async () => (await serializeFormDataEntriesAsync(fdInfo.entries, fdInfo.boundary)).bytes;
        } else if (bodyBlob) {
          const blob = bodyBlob;
          pendingBodyAsync = async () => new Uint8Array(await blob.arrayBuffer());
        } else if (bodyStream) {
          const stream = bodyStream;
          pendingBodyStream = stream;
          pendingBodyAsync = async () => drainStreamToBytes(stream);
        } else if (bodyBytes) {
          reqBody = bodyBytes;
        }
        if (input.signal) signal = input.signal;
        if (input.redirect) redirect = String(input.redirect).toLowerCase();
      } else if (typeof URL !== 'undefined' && input instanceof URL) {
        url = input.href;
      } else {
        url = String(input);
      }

      if (init && typeof init === 'object') {
        if (init.method) method = String(init.method).toUpperCase();
        if (init.headers) reqHeaders = new HeadersCtor(init.headers);
        if (init.body !== undefined && init.body !== null) {
          if (isFormDataObj(init.body)) {
            pendingFormData = init.body;
            pendingBodyAsync = null;
          } else if (isBlobLike(init.body)) {
            if (!reqHeaders.has('content-type') && init.body.type) reqHeaders.set('content-type', init.body.type);
            if (init.body._bytes instanceof Uint8Array) {
              reqBody = init.body._bytes;
              pendingBodyAsync = null;
            } else {
              const blob = init.body;
              pendingBodyAsync = async () => new Uint8Array(await blob.arrayBuffer());
            }
            pendingFormData = null;
          } else if (typeof URLSearchParams === 'function' && init.body instanceof URLSearchParams) {
            if (!reqHeaders.has('content-type')) reqHeaders.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
            reqBody = encodeUtf8(init.body.toString());
            pendingFormData = null;
            pendingBodyAsync = null;
          } else if (typeof init.body === 'object' && (typeof init.body.getReader === 'function' || typeof init.body[Symbol.asyncIterator] === 'function')) {
            const stream = init.body;
            pendingBodyStream = stream;
            pendingBodyAsync = async () => drainStreamToBytes(stream);
            pendingFormData = null;
          } else {
            reqBody = toUint8(init.body);
            pendingFormData = null;
            pendingBodyAsync = null;
          }
        }
        if (init.signal) signal = init.signal;
        if (init.redirect) redirect = String(init.redirect).toLowerCase();
        if (init.decompress === false) decompress = false;
        if (init.proxy) proxyUrl = typeof init.proxy === 'string' ? init.proxy : (init.proxy.url || null);
        if (typeof init.unix === 'string' && init.unix.length > 0) unixSocketPath = init.unix;
        if (typeof init.maxDecompressedBytes === 'number' && init.maxDecompressedBytes > 0) {
          maxDecompressedBytes = Math.trunc(init.maxDecompressedBytes);
        }
      }
      if ((method === 'GET' || method === 'HEAD') && (reqBody !== null || pendingFormData !== null || pendingBodyAsync !== null)) {
        reject(new TypeError('fetch() request with GET/HEAD/OPTIONS method cannot have body.'));
        return;
      }

      // Over node:http and node:https: all that is encrypted, so that there is one place that decides whom to trust,
      // and all that goes through a proxy.
      const startNodeFetch = () => {
        const startTime = globalThis.performance?.now?.() ?? 0;
        const agents = {};
        const agentFor = (secure) => {
          if (!proxyUrl) return false;
          const { Agent } = secure ? builtins.https : builtins.http;
          return agents[secure] ??= new Agent({ proxyEnv: secure ? { https_proxy: proxyUrl } : { http_proxy: proxyUrl } });
        };
        let target = new URL(url);
        let sentMethod = method;
        let sentBody = reqBody ? BufferCtor.from(reqBody) : null;
        const sentHeaders = new HeadersCtor(reqHeaders);
        if (!sentHeaders.has('accept')) sentHeaders.set('accept', '*/*');
        if (!sentHeaders.has('user-agent')) sentHeaders.set('user-agent', 'Home/1.0');
        if (decompress !== false && !sentHeaders.has('accept-encoding')) sentHeaders.set('accept-encoding', 'gzip, deflate, br, zstd');
        let redirects = 0;
        let request;
        let body;
        let streamEnd = null;
        const abort = () => {
          const reason = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
          if (streamEnd) streamEnd(reason);
          reject(reason);
          if (body) body.destroy(reason);
          if (request) request.destroy(reason);
        };
        const finished = () => { if (signal) signal.removeEventListener('abort', abort); };
        const fail = (error) => { finished(); reject(error); };

        const send = () => {
          const secure = target.protocol === 'https:';
          const headers = {};
          for (const [name, value] of headersToPairs(sentHeaders)) headers[name] = value;
          if (sentBody) headers['content-length'] = String(sentBody.length);
          request = (secure ? builtins.https : builtins.http).request(target, {
            ...(secure ? init?.tls : {}), agent: agentFor(secure), method: sentMethod, headers,
            ...(unixSocketPath ? { socketPath: unixSocketPath } : {}), ...(init?.proxyConnect === true ? { _proxyTunnel: true } : {}),
          });
          request.on('error', fail);
          request.on('response', receive);
          request.end(sentBody || undefined);
        };

        const receive = (response) => {
          const { statusCode: status, headers } = response;
          if (redirect !== 'manual' && headers.location && [301, 302, 303, 307, 308].includes(status)) {
            response.resume();
            if (redirect === 'error') return fail(new TypeError(`UnexpectedRedirect from ${target.href}`));
            redirects += 1;
            if (redirects > 20) return fail(new TypeError('Too many redirects'));
            let next;
            try { next = new URL(headers.location, target); } catch { return fail(new TypeError(`Invalid redirect URL: ${headers.location}`)); }
            if (next.protocol !== 'https:' && next.protocol !== 'http:') return fail(new TypeError(`Unsupported redirect protocol: ${next.protocol}`));
            if ((status === 303 && sentMethod !== 'HEAD') || (status < 303 && sentMethod === 'POST')) {
              sentMethod = 'GET';
              sentBody = null;
              for (const name of ['content-type', 'content-length', 'content-encoding', 'content-language', 'content-location']) sentHeaders.delete(name);
            }
            if (next.origin !== target.origin) {
              for (const name of ['authorization', 'cookie', 'proxy-authorization', 'host']) sentHeaders.delete(name);
              if (unixSocketPath) unixSocketPath = null;
            }
            target = next;
            try { return send(); } catch (error) { return fail(error); }
          }

          let pairs = [];
          for (let k = 0; k < response.rawHeaders.length; k += 2) pairs.push([response.rawHeaders[k], response.rawHeaders[k + 1]]);
          const isEmpty = sentMethod === 'HEAD' || status === 204 || status === 205 || status === 304;
          const zlib = builtins.zlib;
          const encoding = String(headers['content-encoding'] || '').trim().toLowerCase();
          const decoder = decompress === false || isEmpty ? undefined
            : { gzip: zlib.createGunzip, 'x-gzip': zlib.createGunzip, deflate: zlib.createInflate, br: zlib.createBrotliDecompress, zstd: zlib.createZstdDecompress }[encoding];
          body = response;
          if (decoder) {
            body = decoder();
            response.on('error', error => body.destroy(error));
            response.on('aborted', () => body.destroy(Object.assign(new Error('The connection was closed before the response was complete'), { code: 'ECONNRESET' })));
            response.pipe(body);
            pairs = pairs.filter(([name]) => !['content-encoding', 'content-length'].includes(name.toLowerCase()));
          }
          const describe = { status, statusText: response.statusMessage, headers: pairs, url: target.href, redirected: redirects > 0 };
          globalThis.performance?.markResourceTiming?.(
            { startTime, endTime: globalThis.performance.now() }, target.href, 'fetch', globalThis, '', { encodedBodySize: 0, decodedBodySize: 0 }, status,
          );
          if (isEmpty) {
            response.resume();
            finished();
            return resolve(new HomeResponse(null, describe));
          }
          let received = 0;
          const incoming = body;
          const stream = new globalThis.ReadableStream({
            start(controller) {
              let open = true;
              const end = (error) => {
                if (!open) return;
                open = false;
                streamEnd = null;
                finished();
                if (error) controller.error(error);
                else controller.close();
              };
              streamEnd = end;
              if (signal && signal.aborted) {
                end(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
                return;
              }
              incoming.on('data', (chunk) => {
                if (!open) return;
                received += chunk.length;
                if (maxDecompressedBytes > 0 && received > maxDecompressedBytes) {
                  end(Object.assign(new RangeError(`Decompressed fetch response (${received} bytes) exceeds maxDecompressedBytes (${maxDecompressedBytes})`), { code: 'ERR_BUFFER_TOO_LARGE' }));
                  request.destroy();
                  return;
                }
                controller.enqueue(new Uint8Array(chunk));
                if (controller.desiredSize <= 0) incoming.pause();
              });
              incoming.on('end', () => end());
              incoming.on('error', end);
              incoming.on('close', () => end(new TypeError('The connection was closed before the response was complete')));
            },
            pull() { incoming.resume(); },
            cancel() { finished(); request.destroy(); },
          });
          resolve(new HomeResponse(stream, describe));
        };

        if (signal) signal.addEventListener('abort', abort, { once: true });
        try { send(); } catch (error) { fail(error); }
      };

      const startNativeFetch = () => {
        if (signal && signal.aborted) {
          reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
          return;
        }
        if (compressSpec && !pendingBodyStream && reqBody && reqBody.byteLength > 0 && !reqHeaders.has('content-encoding')) {
          const zm = builtins['node:zlib'] || builtins.zlib;
          let compressed = null;
          if (zm) {
            const rawBuf = BufferCtor.from(reqBody.buffer, reqBody.byteOffset, reqBody.byteLength);
            if (compressSpec.encoding === 'gzip' && typeof zm.gzipSync === 'function') compressed = zm.gzipSync(rawBuf);
            else if (compressSpec.encoding === 'deflate' && typeof zm.deflateSync === 'function') compressed = zm.deflateSync(rawBuf);
            else if (compressSpec.encoding === 'br' && typeof zm.brotliCompressSync === 'function') compressed = zm.brotliCompressSync(rawBuf);
            else if (compressSpec.encoding === 'zstd' && typeof zm.zstdCompressSync === 'function') compressed = zm.zstdCompressSync(rawBuf);
          }
          if (compressed) {
            reqBody = new Uint8Array(compressed.buffer, compressed.byteOffset, compressed.byteLength);
            reqHeaders.set('content-encoding', compressSpec.encoding);
            reqHeaders.set('content-length', String(reqBody.byteLength));
          }
        }
        const verboseMode = (init && typeof init === 'object' && init.verbose) || (globalThis.process && globalThis.process.env && globalThis.process.env.BUN_CONFIG_VERBOSE_FETCH);
        if (verboseMode === 'curl') {
          const parts = ['curl', '--http1.1', `-X ${method}`];
          for (const [hk, hv] of headersToPairs(reqHeaders)) {
            parts.push(`-H "${hk}: ${String(hv).replace(/"/g, '\\"')}"`);
          }
          if (reqBody && reqBody.byteLength > 0) {
            const bodyTxt = BufferCtor.from(reqBody.buffer, reqBody.byteOffset, reqBody.byteLength).toString('utf8').replace(/"/g, '\\"');
            parts.push(`--data-raw "${bodyTxt}"`);
          }
          parts.push(`"${url}"`);
          try { globalThis.process.stderr.write(parts.join(' ') + '\n'); } catch {}
        }
        // Packaged apps have no node:tls. There, the native client encrypts, with the certificates of the system.
        const secure = /^https:/i.test(url);
        const options = secure && init && init.tls && typeof init.tls === 'object' && Object.keys(init.tls).length > 0;
        const isStdMethod = method === 'GET' || method === 'HEAD' || method === 'POST' || method === 'PUT' || method === 'DELETE' || method === 'CONNECT' || method === 'OPTIONS' || method === 'TRACE' || method === 'PATCH';
        if (!isStdMethod || proxyUrl || options || compressSpec || (unixSocketPath && !unixSocketPath.startsWith('\0')) || (secure && (unixSocketPath || builtins.tls?.[Symbol.for('home.tls.internals')]))) {
          startNodeFetch();
          return;
        }
        const headersJson = JSON.stringify(headersToPairs(reqHeaders));
        const followRedirects = redirect === 'follow';
        const perfStartTime = (globalThis.performance && typeof globalThis.performance.now === 'function') ? globalThis.performance.now() : 0;
        const ah = globalThis.__home_async_hooks_internal;
        const fetchFrame = ah ? ah.captureFrame() : undefined;
        // -2 means that all the slots are taken: the event loop tries again when one is free.
        const start = () => fetchStart(method, url, headersJson, reqBody, false, followRedirects, decompress, unixSocketPath);
        const id = start();
        if (id < 0 && id !== -2) {
          reject(new TypeError('fetch failed: unable to start HTTP request'));
          return;
        }
        const resolveWrapped = redirect === 'error'
          ? (resp) => {
              if (resp && resp.status >= 300 && resp.status < 400) {
                reject(new TypeError('fetch failed: UnexpectedRedirect (redirect: error)'));
              } else {
                resolve(resp);
              }
            }
          : resolve;
        const entry = {
          id, start, live: null, url, method, reqHeaders, reqBody, decompress, maxDecompressedBytes,
          perfStartTime, fetchFrame, resolve: resolveWrapped, reject, signal, done: false,
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', () => {
            if (entry.done) return;
            const reason = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
            endFetch(entry);
            if (entry.live) entry.live.controller.error(reason);
            else reject(reason);
          }, { once: true });
        }
        activeFetches.push(entry);
      };

      if (pendingFormData) {
        serializeFormDataAsync(pendingFormData).then((ser) => {
          reqBody = ser.bytes;
          if (!reqHeaders.has('content-type')) reqHeaders.set('content-type', ser.contentType);
          startNativeFetch();
        }).catch(reject);
        return;
      }
      if (pendingBodyAsync) {
        if (signal && signal.aborted) {
          const reason = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
          if (pendingBodyStream && typeof pendingBodyStream.cancel === 'function') {
            try { Promise.resolve(pendingBodyStream.cancel(reason)).catch(() => {}); } catch {}
          }
          reject(reason);
          return;
        }
        let settled = false;
        const onPreAbort = () => {
          if (settled) return;
          settled = true;
          const reason = signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' });
          if (pendingBodyStream && typeof pendingBodyStream.cancel === 'function') {
            try { Promise.resolve(pendingBodyStream.cancel(reason)).catch(() => {}); } catch {}
          }
          reject(reason);
        };
        if (signal && typeof signal.addEventListener === 'function') {
          signal.addEventListener('abort', onPreAbort, { once: true });
        }
        pendingBodyAsync().then((bytes) => {
          if (settled) return;
          settled = true;
          if (signal && typeof signal.removeEventListener === 'function') {
            signal.removeEventListener('abort', onPreAbort);
          }
          reqBody = bytes;
          startNativeFetch();
        }).catch((err) => {
          if (settled) return;
          settled = true;
          if (signal && typeof signal.removeEventListener === 'function') {
            signal.removeEventListener('abort', onPreAbort);
          }
          reject(err);
        });
        return;
      }

      if (signal && signal.aborted) {
        reject(signal.reason || Object.assign(new Error('The operation was aborted.'), { name: 'AbortError' }));
        return;
      }

      if (url.startsWith('data:')) {
        const comma = url.indexOf(',');
        if (comma < 0) { reject(new TypeError('Invalid data: URL')); return; }
        let meta = url.slice(5, comma);
        const data = url.slice(comma + 1);
        let isB64 = false;
        if (/;base64$/i.test(meta)) { isB64 = true; meta = meta.slice(0, -7); }
        const bytes = isB64 ? BufferCtor.from(data, 'base64') : encodeUtf8(decodeURIComponent(data));
        resolve(new HomeResponse(bytes, { status: 200, headers: { 'content-type': meta || 'text/plain;charset=US-ASCII' }, url }));
        return;
      }

      if (url.startsWith('file:')) {
        let p = url.slice(5);
        if (p.startsWith('//')) p = p.slice(2);
        p = decodeURIComponent(p);
        try {
          const bytes = readFileZeroCopy(p);
          resolve(new HomeResponse(bytes, { status: 200, headers: { 'content-type': mimeForPath(p) }, url }));
        } catch (err) {
          reject(new TypeError(`fetch failed: ${err.message}`));
        }
        return;
      }

      startNativeFetch();
    });
  };

  // -------------------------------------------------------------------------
  // Concurrent HTTP/1.1 Server: Bun.serve / Home.serve
  // -------------------------------------------------------------------------

  function serve(options) {
    const hasRoutes = Boolean(options && ((options.routes && typeof options.routes === 'object') || (options.static && typeof options.static === 'object')));
    if (!options || (typeof options.fetch !== 'function' && !hasRoutes)) {
      throw new TypeError('Bun.serve requires a fetch(request) handler');
    }
    const unixPath = options.unix !== undefined && options.unix !== null && String(options.unix).length > 0 ? String(options.unix) : null;
    let explicitHostname = null;
    if (options.hostname !== undefined && options.hostname !== null) {
      if (typeof options.hostname === 'symbol') {
        throw new TypeError('hostname must be a string');
      }
      let hStr;
      if (typeof options.hostname === 'string') {
        hStr = options.hostname;
      } else if (typeof options.hostname === 'object' && options.hostname instanceof Uint8Array) {
        hStr = BufferCtor.from(options.hostname.buffer, options.hostname.byteOffset, options.hostname.byteLength).toString('utf8');
      } else {
        if (typeof options.hostname === 'object' && typeof options.hostname.toString === 'function') {
          const ts = options.hostname.toString();
          if (typeof ts !== 'string') throw new TypeError('hostname toString() must return a string');
          hStr = ts;
        } else {
          hStr = String(options.hostname);
        }
      }
      if (hStr.length > 0) {
        const colonCount = (hStr.match(/:/g) || []).length;
        if (/[\s\x00-\x1f\x7f\/?#@]/.test(hStr) || hStr.startsWith('-') || hStr.endsWith('-') || (colonCount === 1)) {
          throw new TypeError(`Invalid hostname: ${hStr}`);
        }
        explicitHostname = hStr;
      }
    }
    if (unixPath && explicitHostname) {
      throw new TypeError('Cannot specify both unix and hostname');
    }
    const hostname = explicitHostname || '0.0.0.0';
    const requestedPort = options.port !== undefined ? Number(options.port) : 3000;
    const baseFetchHandler = typeof options.fetch === 'function'
      ? options.fetch
      : () => new HomeResponse('Not Found', { status: 404 });
    const compiledRoutes = [];
    const rawRoutes = Object.assign({}, options.static || null, options.routes || null);
    for (const [pattern, target] of Object.entries(rawRoutes)) {
      const segs = pattern.split('/');
      const isParam = segs.some(s => s.startsWith(':') || s === '*');
      compiledRoutes.push({ pattern, segs, isParam, target });
    }
    const matchRoute = (pathname) => {
      for (let i = 0; i < compiledRoutes.length; i++) {
        const r = compiledRoutes[i];
        if (!r.isParam) {
          if (r.pattern === pathname) return { target: r.target, params: {} };
        }
      }
      const pSegs = pathname.split('/');
      for (let i = 0; i < compiledRoutes.length; i++) {
        const r = compiledRoutes[i];
        if (!r.isParam) continue;
        if (r.segs.length !== pSegs.length && r.segs[r.segs.length - 1] !== '*') continue;
        const params = {};
        let ok = true;
        for (let j = 0; j < r.segs.length; j++) {
          const rs = r.segs[j];
          if (rs === '*') break;
          if (rs.startsWith(':')) {
            params[rs.slice(1)] = decodeURIComponent(pSegs[j] || '');
          } else if (rs !== pSegs[j]) {
            ok = false;
            break;
          }
        }
        if (ok) return { target: r.target, params };
      }
      return null;
    };
    const attachCookies = (req, params) => {
      req.params = params || {};
      if (!req.cookies && globalThis.Bun && typeof globalThis.Bun.CookieMap === 'function') {
        try {
          const cm = new globalThis.Bun.CookieMap(req.headers.get('cookie') || '');
          Object.defineProperty(req, 'cookies', { value: cm, writable: false, enumerable: true, configurable: false });
        } catch {}
      }
    };
    const applyResponseCookies = (req, resp) => {
      if (!resp || !req.cookies || typeof req.cookies.toSetCookieHeaders !== 'function') return resp;
      const setCookies = req.cookies.toSetCookieHeaders();
      if (Array.isArray(setCookies) && setCookies.length > 0 && resp.headers && typeof resp.headers.append === 'function') {
        for (let i = 0; i < setCookies.length; i++) resp.headers.append('set-cookie', setCookies[i]);
      }
      return resp;
    };
    let fetchHandler = compiledRoutes.length === 0
      ? baseFetchHandler
      : function routeFetchHandler(req, srv) {
          let pathname = '/';
          try { pathname = new URL(req.url).pathname.replace(/\/+/g, '/'); } catch {}
          const matched = matchRoute(pathname);
          if (!matched) return baseFetchHandler(req, srv);
          attachCookies(req, matched.params);
          let target = matched.target;
          if (target && typeof target === 'object' && !(target instanceof HomeResponse) && typeof target.clone !== 'function') {
            const m = String(req.method || 'GET').toUpperCase();
            target = target[m] || target[m.toLowerCase()] || target.ALL;
            if (!target) return new HomeResponse('Method Not Allowed', { status: 405 });
          }
          if (target && typeof target === 'object' && typeof target.clone === 'function') {
            const cloned = target.clone();
            const cs = responseState.get(cloned);
            if (cs && !cloned.headers.has('content-type') && cs.implicitContentType) {
              cloned.headers.set('content-type', cs.implicitContentType.replace(';charset=', '; charset='));
            }
            let fileStat = null;
            if (cs && typeof cs.homeFilePath === 'string' && cs.homeFilePath.length > 0) {
              if (!target.__homeStaticStat) {
                const fsMod = builtins.fs || builtins['node:fs'];
                if (fsMod && typeof fsMod.statSync === 'function') {
                  try {
                    const st = fsMod.statSync(cs.homeFilePath);
                    target.__homeStaticStat = { size: Number(st.size) || 0, mtimeMs: Number(st.mtimeMs) || Date.now() };
                  } catch {}
                }
              }
              fileStat = target.__homeStaticStat || null;
              if (fileStat && !cloned.headers.has('last-modified')) {
                cloned.headers.set('last-modified', new Date(fileStat.mtimeMs).toUTCString());
              }
            }
            let etag = cloned.headers.get('etag');
            if (!etag) {
              if (!target.__homeStaticEtag) {
                if (fileStat) {
                  const h1 = (Math.floor(fileStat.mtimeMs) >>> 0).toString(16).padStart(8, '0');
                  const h2 = (fileStat.size >>> 0).toString(16).padStart(8, '0');
                  target.__homeStaticEtag = `"${h1}${h2}"`;
                } else {
                  const rawBytes = cs && cs.bodyBytes instanceof Uint8Array ? cs.bodyBytes : new Uint8Array(0);
                  let h1 = 0x811c9dc5;
                  let h2 = 0x01000193;
                  for (let bi = 0; bi < rawBytes.length; bi++) {
                    h1 = Math.imul(h1 ^ rawBytes[bi], 0x01000193) >>> 0;
                    h2 = Math.imul(h2 ^ ((rawBytes[bi] + bi) & 0xff), 0x01000193) >>> 0;
                  }
                  target.__homeStaticEtag = `"${h1.toString(16).padStart(8, '0')}${h2.toString(16).padStart(8, '0')}"`;
                }
              }
              etag = target.__homeStaticEtag;
              cloned.headers.set('etag', etag);
            }
            const reqMethod = String(req.method || 'GET').toUpperCase();
            if ((reqMethod === 'GET' || reqMethod === 'HEAD') && cloned.status === 200) {
              const inm = req.headers.get('if-none-match');
              let notModified = false;
              if (inm && etag) {
                const stripWeak = (tag) => {
                  const t = tag.trim();
                  if (t.startsWith('W/"') && t.endsWith('"') && t.length >= 4) return t.slice(2);
                  if (t.startsWith('"') && t.endsWith('"') && t.length >= 2) return t;
                  return null;
                };
                const targetTag = stripWeak(etag);
                const trimmedInm = inm.trim();
                notModified = trimmedInm === '*';
                if (!notModified && targetTag !== null) {
                  const parts = trimmedInm.split(',');
                  for (let pi = 0; pi < parts.length; pi++) {
                    const cand = stripWeak(parts[pi]);
                    if (cand !== null && cand === targetTag) {
                      notModified = true;
                      break;
                    }
                  }
                }
              } else if (!inm) {
                const ims = req.headers.get('if-modified-since');
                const lmHdr = cloned.headers.get('last-modified');
                if (ims && lmHdr) {
                  const imsMs = Date.parse(ims);
                  const lmMs = Date.parse(lmHdr);
                  if (Number.isFinite(imsMs) && Number.isFinite(lmMs) && Math.floor(lmMs / 1000) <= Math.floor(imsMs / 1000)) {
                    notModified = true;
                  }
                }
              }
              if (notModified) {
                const h304 = new HeadersCtor();
                if (etag) h304.set('etag', etag);
                for (const keep of ['cache-control', 'content-location', 'date', 'expires', 'last-modified', 'vary']) {
                  const v = cloned.headers.get(keep);
                  if (v !== null) h304.set(keep, v);
                }
                return applyResponseCookies(req, new HomeResponse(null, { status: 304, headers: h304 }));
              }
              if (reqMethod === 'HEAD') {
                if (!cloned.headers.has('content-length')) {
                  const len = fileStat ? fileStat.size : (cs && cs.bodyBytes instanceof Uint8Array ? cs.bodyBytes.byteLength : 0);
                  cloned.headers.set('content-length', String(len));
                }
                return applyResponseCookies(req, new HomeResponse(null, { status: cloned.status, statusText: cloned.statusText, headers: cloned.headers }));
              }
            }
            return applyResponseCookies(req, cloned);
          }
          if (typeof target === 'function') {
            const res = target(req, srv);
            if (res && typeof res.then === 'function') {
              return res.then(r => applyResponseCookies(req, r));
            }
            return applyResponseCookies(req, res);
          }
          return baseFetchHandler(req, srv);
        };
    let errorHandler = typeof options.error === 'function' ? options.error : null;
    const pendingReqs = new Map();
    const reqIpMap = new WeakMap();
    const reqIds = new WeakMap();
    let serverStopped = false;
    let stopHandle = null;
    const pendingStopResolvers = [];
    const flushDeferredStop = () => {
      if (serverStopped && pendingReqs.size === 0 && stopHandle !== null) {
        const handle = stopHandle;
        stopHandle = null;
        setImmediate(() => {
          httpStop(handle);
          while (pendingStopResolvers.length > 0) pendingStopResolvers.shift()();
        });
      }
    };
    const finishPending = (reqId) => {
      const rec = pendingReqs.get(reqId);
      if (!rec) return false;
      pendingReqs.delete(reqId);
      rec.settled = true;
      flushDeferredStop();
      return true;
    };

    const onHttpRequest = function onHttpRequest(reqId, method, url, headersJson, bodyBytes, remoteAddress, remotePort) {
      let parsedHeaders = [];
      try { parsedHeaders = JSON.parse(headersJson || '[]'); } catch {}
      const maxHdrSize = (builtins.http && typeof builtins.http.maxHeaderSize === 'number' && builtins.http.maxHeaderSize > 0)
        ? builtins.http.maxHeaderSize
        : 16384;
      let rawHdrBytes = String(method || 'GET').length + String(url || '/').length + 12;
      for (let i = 0; i < parsedHeaders.length; i++) {
        const pair = parsedHeaders[i];
        if (pair && pair.length >= 2) rawHdrBytes += String(pair[0]).length + String(pair[1]).length + 4;
      }
      if (rawHdrBytes > maxHdrSize) {
        httpFinish(reqId, 431, '[["content-type","text/plain"]]', encodeUtf8('Request Header Fields Too Large'), null);
        return;
      }
      const maxReqBody = (typeof options.maxRequestBodySize === 'number' && options.maxRequestBodySize >= 0)
        ? options.maxRequestBodySize
        : 128 * 1024 * 1024;
      if (bodyBytes && bodyBytes.byteLength > maxReqBody) {
        httpFinish(reqId, 413, '[["content-length","0"]]', new Uint8Array(0), null);
        return;
      }
      const reqAbort = new globalThis.AbortController();
      const pendingRec = { reqAbort, settled: false };
      pendingReqs.set(reqId, pendingRec);
      reqAbort.signal.addEventListener('abort', () => {
        // Release abandoned promise ownership immediately on abort (#595)
        finishPending(reqId);
      }, { once: true });
      let normalizedReqUrl = url;
      if (typeof normalizedReqUrl === 'string') {
        const schemeEnd = normalizedReqUrl.indexOf('://');
        if (schemeEnd >= 0) {
          const pathStart = normalizedReqUrl.indexOf('/', schemeEnd + 3);
          if (pathStart >= 0 && normalizedReqUrl.charCodeAt(pathStart + 1) === 47) {
            let p = pathStart + 1;
            while (p < normalizedReqUrl.length && normalizedReqUrl.charCodeAt(p) === 47) p++;
            normalizedReqUrl = normalizedReqUrl.slice(0, pathStart + 1) + normalizedReqUrl.slice(p);
          }
        }
      }
      const req = new HomeRequest(normalizedReqUrl, {
        method,
        headers: parsedHeaders,
        body: bodyBytes || null,
        signal: reqAbort.signal,
      });
      reqIds.set(req, reqId);
      if (typeof remoteAddress === 'string' && remoteAddress.length > 0) {
        reqIpMap.set(req, {
          address: remoteAddress,
          family: remoteAddress.includes(':') ? 'IPv6' : 'IPv4',
          port: Number(remotePort) || 0,
        });
      }

      function sendResponse(resp) {
        if (!finishPending(reqId)) return;
        if (!resp || typeof resp !== 'object') {
          httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Invalid Response'), null);
          return;
        }
        const status = Number(resp.status) || 200;
        const rs = responseState.get(resp);
        const hdrPairs = headersToPairs(resp.headers);
        const hasCt = hdrPairs.some(p => p[0].toLowerCase() === 'content-type');
        if (!hasCt && rs && rs.implicitContentType) {
          hdrPairs.push(['content-type', rs.implicitContentType]);
        }
        let hasDateHdr = false;
        for (let hi = 0; hi < hdrPairs.length; hi++) {
          if (hdrPairs[hi][0].toLowerCase() === 'date') {
            hdrPairs[hi][0] = 'Date';
            hasDateHdr = true;
          }
        }
        if (!hasDateHdr) {
          hdrPairs.push(['Date', new Date().toUTCString()]);
        }
        // A connection that stays open would keep a stopped server busy.
        if (serverStopped && !hdrPairs.some(p => p[0].toLowerCase() === 'connection')) hdrPairs.push(['connection', 'close']);
        const hdrJson = JSON.stringify(hdrPairs);

        const filePath = rs ? rs.homeFilePath : resp.__homeFilePath;
        const bodyStream = rs ? rs.bodyStream : resp._bodyStream;
        const bodyBytes = rs ? rs.bodyBytes : resp._bodyBytes;

        if (typeof filePath === 'string' && filePath.length > 0) {
          httpFinish(reqId, status, hdrJson, null, filePath);
          return;
        }
        if (bodyStream) {
          if (typeof httpStreamStart === 'function' && typeof bodyStream.getReader === 'function') {
            if (!httpStreamStart(reqId, status, hdrJson)) {
              reqAbort.abort();
              if (typeof bodyStream.cancel === 'function') {
                try { Promise.resolve(bodyStream.cancel()).catch(() => {}); } catch {}
              }
              return;
            }
            const reader = bodyStream.getReader();
            let streamDone = false;
            const streamEntry = {
              reqId,
              resume: null,
              abort() {
                if (streamDone) return;
                streamDone = true;
                reqAbort.abort();
                try { Promise.resolve(reader.cancel()).catch(() => {}); } catch {}
              },
            };
            activeHttpStreams.push(streamEntry);
            const cleanup = () => {
              streamDone = true;
              const idx = activeHttpStreams.indexOf(streamEntry);
              if (idx >= 0) activeHttpStreams.splice(idx, 1);
            };
            const pump = () => {
              if (streamDone) return;
              reader.read().then(({ done, value }) => {
                if (streamDone) return;
                if (done) {
                  cleanup();
                  httpStreamEnd(reqId);
                  return;
                }
                const chunk = value instanceof Uint8Array ? value : toUint8(value);
                const unsent = chunk.byteLength > 0 ? httpStreamChunk(reqId, chunk) : 0;
                if (unsent < 0) {
                  cleanup();
                  reqAbort.abort();
                  try { Promise.resolve(reader.cancel()).catch(() => {}); } catch {}
                  return;
                }
                if (unsent >= HTTP_STREAM_HIGH_WATER) {
                  streamEntry.resume = pump;
                  return;
                }
                pump();
              }, () => {
                cleanup();
                httpStreamEnd(reqId, true);
              });
            };
            pump();
            return;
          }
          drainStreamToBytes(bodyStream).then(
            bytes => httpFinish(reqId, status, hdrJson, bytes, null),
            () => httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Stream Error'), null)
          );
          return;
        }
        if (bodyBytes instanceof Uint8Array) {
          httpFinish(reqId, status, hdrJson, bodyBytes, null);
          return;
        }
        if (typeof resp.bytes === 'function') {
          Promise.resolve(resp.bytes()).then(
            bytes => httpFinish(reqId, status, hdrJson, toUint8(bytes), null),
            () => httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Response Error'), null)
          );
          return;
        }
        httpFinish(reqId, status, hdrJson, new Uint8Array(0), null);
      }

      function handleFailure(err) {
        const rec = pendingReqs.get(reqId);
        if (!rec || rec.settled) return;
        if (errorHandler) {
          try {
            Promise.resolve(errorHandler(err)).then(sendResponse, () => {
              if (!finishPending(reqId)) return;
              httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8('Internal Server Error'), null);
            });
            return;
          } catch {}
        }
        if (!finishPending(reqId)) return;
        const msg = (err && err.message) ? String(err.message) : 'Internal Server Error';
        httpFinish(reqId, 500, '[["content-type","text/plain"]]', encodeUtf8(msg), null);
      }

      try {
        const result = fetchHandler(req, server);
        if (result && typeof result.then === 'function') {
          result.then(sendResponse, handleFailure);
        } else {
          sendResponse(result);
        }
      } catch (err) {
        handleFailure(err);
      }
    };

    // Bun takes a list, for several names, and objects that say nothing for no TLS.
    const tlsList = (options.tls ? [options.tls].flat() : []).filter((item) => {
      if (item === null || typeof item !== 'object') throw new TypeError('TLSOptions must be an object');
      return Object.keys(item).some(name => item[name] !== undefined);
    });
    if (Array.isArray(options.tls) && tlsList.length > 1) {
      for (let i = 1; i < tlsList.length; i++) {
        const sn = tlsList[i].serverName;
        if (typeof sn !== 'string' || sn.length === 0) {
          throw new TypeError('SNI tls object must have a serverName');
        }
      }
    }
    const hasTls = tlsList.length > 0;
    // Its contexts have to last until the server has them.
    const secure = hasTls ? builtins.tls[Symbol.for('home.tls.internals')].serveOptions(tlsList) : undefined;
    if (unixPath && !unixPath.startsWith('\0')) {
      const isLinux = globalThis.process && globalThis.process.platform === 'linux';
      const maxSunPath = (globalThis.process && globalThis.process.platform === 'darwin') ? 103 : 107;
      const pathBytes = encodeUtf8(unixPath).byteLength;
      const lastSlash = unixPath.lastIndexOf('/');
      const baseBytes = lastSlash >= 0 ? encodeUtf8(unixPath.slice(lastSlash + 1)).byteLength : pathBytes;
      if (pathBytes > maxSunPath && (!isLinux || baseBytes >= 64)) {
        const err = new Error(`Failed to start unix server on ${unixPath}: socket path is too long (ENAMETOOLONG)`);
        err.code = 'ENAMETOOLONG';
        throw err;
      }
    }
    const rawHandle = unixPath
      ? (typeof httpServeUnix === 'function' ? httpServeUnix(unixPath, onHttpRequest, secure && secure.text) : null)
      : httpServe(hostname, requestedPort, onHttpRequest, secure && secure.text);

    if (rawHandle === null || rawHandle === undefined) {
      if (unixPath && !unixPath.startsWith('\0')) {
        const fsMod = builtins.fs || builtins['node:fs'];
        const pathMod = builtins.path || builtins['node:path'];
        if (fsMod && pathMod && typeof fsMod.existsSync === 'function' && typeof pathMod.dirname === 'function') {
          const parent = pathMod.dirname(unixPath);
          if (parent && !fsMod.existsSync(parent)) {
            const err = new Error(`Failed to start unix server on ${unixPath}: no such file or directory`);
            err.code = 'ENOENT';
            throw err;
          }
        }
      }
      const err = new Error(unixPath
        ? `Failed to start unix server on ${unixPath}`
        : `Failed to start server on ${hostname}:${requestedPort}`);
      err.code = 'EADDRINUSE';
      throw err;
    }
    stopHandle = rawHandle;
    const actualPort = unixPath ? undefined : rawHandle;

    const displayHost = explicitHostname || 'localhost';
    const urlHost = displayHost.includes(':') && !displayHost.startsWith('[') ? `[${displayHost}]` : displayHost;
    const urlScheme = hasTls ? 'https' : 'http';
    let cachedServerUrl = null;
    const server = {
      port: actualPort,
      hostname: unixPath ? undefined : displayHost,
      address: unixPath || undefined,
      unix: unixPath || undefined,
      id: options.id !== undefined ? String(options.id) : (unixPath || `${displayHost}:${actualPort}`),
      get url() {
        if (cachedServerUrl !== null) return cachedServerUrl;
        if (unixPath) {
          if (typeof URL === 'function') {
            if (unixPath.startsWith('\0')) {
              cachedServerUrl = new URL(`abstract://${unixPath.slice(1)}/`);
              return cachedServerUrl;
            }
            if (!unixPath.startsWith('.')) {
              cachedServerUrl = new URL(`unix://${unixPath}`);
              return cachedServerUrl;
            }
            cachedServerUrl = new URL(`${urlScheme}://localhost/`);
            return cachedServerUrl;
          }
          cachedServerUrl = `${urlScheme}://localhost/`;
          return cachedServerUrl;
        }
        cachedServerUrl = typeof URL === 'function' ? new URL(`${urlScheme}://${urlHost}:${actualPort}/`) : `${urlScheme}://${urlHost}:${actualPort}/`;
        return cachedServerUrl;
      },
      development: Boolean(options.development),
      get pendingRequests() { return pendingReqs.size; },
      abortPendingRequests() {
        for (const [id, rec] of Array.from(pendingReqs.entries())) {
          pendingReqs.delete(id);
          rec.settled = true;
          try { rec.reqAbort.abort(); } catch {}
        }
      },
      stop(closeActiveConnections) {
        if (serverStopped) {
          if (closeActiveConnections && stopHandle !== null) {
            const handle = stopHandle;
            stopHandle = null;
            server.abortPendingRequests();
            httpStop(handle);
            while (pendingStopResolvers.length > 0) pendingStopResolvers.shift()();
          }
          return Promise.resolve();
        }
        serverStopped = true;
        if (closeActiveConnections || pendingReqs.size === 0) {
          const handle = stopHandle;
          stopHandle = null;
          if (closeActiveConnections) server.abortPendingRequests();
          if (handle !== null) httpStop(handle);
          return Promise.resolve();
        }
        return new Promise((resolve) => {
          pendingStopResolvers.push(resolve);
        });
      },
      reload(nextOpts) {
        if (nextOpts && typeof nextOpts.fetch === 'function') fetchHandler = nextOpts.fetch;
        if (nextOpts && typeof nextOpts.error === 'function') errorHandler = nextOpts.error;
      },
      requestIP(req) {
        return req && typeof req === 'object' ? (reqIpMap.get(req) || null) : null;
      },
      timeout(_req, _seconds) {},
      // Hands over a request's connection, for a protocol that replaces HTTP on
      // it. Whatever the handler returns afterwards has nowhere to go.
      [Symbol.for('home.serve.detach')](req) {
        const reqId = reqIds.get(req);
        if (reqId === undefined || !pendingReqs.has(reqId) || typeof httpDetach !== 'function') return null;
        const taken = httpDetach(reqId);
        if (!taken) return null;
        reqIds.delete(req);
        finishPending(reqId);
        return { fd: taken[0], rest: taken[1], session: taken[2] };
      },
      fetch(reqOrUrl, init) {
        const tArg = typeof reqOrUrl;
        if (tArg === 'bigint' || tArg === 'symbol' || tArg === 'boolean' || tArg === 'number') {
          const typeNames = { bigint: 'BigInt', symbol: 'Symbol', boolean: 'Boolean', number: 'Number' };
          return Promise.reject(new TypeError(`fetch() expects a string, but received ${typeNames[tArg]}`));
        }
        const req = (reqOrUrl instanceof HomeRequest || (typeof globalThis.Request === 'function' && reqOrUrl instanceof globalThis.Request))
          ? reqOrUrl
          : new HomeRequest(reqOrUrl, init);
        try {
          return Promise.resolve(fetchHandler(req, server)).catch((err) => {
            if (errorHandler) return Promise.resolve(errorHandler(err));
            throw err;
          });
        } catch (err) {
          if (errorHandler) return Promise.resolve(errorHandler(err));
          return Promise.reject(err);
        }
      },
      ref() {},
      unref() {},
    };
    if (typeof Symbol.dispose === 'symbol') {
      server[Symbol.dispose] = function () { server.stop(true); };
    }
    if (typeof Symbol.asyncDispose === 'symbol') {
      server[Symbol.asyncDispose] = async function () { await server.stop(true); };
    }
    return server;
  }


  return { fetch: _fetchImpl, serve };
};

globalThis.__home_tool_init_app_spawn = function(deps) {
  const {
    BufferCtor, EventEmitter, SIGNAL_NAMES, activeChildren, builtins, bunApi, childProc,
    concatUint8, createPipeStream, createWritablePipe, fdClose, fdWriteFrom, fs,
    fullAppMode, killNative, osMod, pathMod, spawnAsyncNative,
    toSignalNumber, toUint8,
  } = deps;
  // -------------------------------------------------------------------------
  // Augment node:child_process & Bun.spawn / Bun.spawnSync
  // -------------------------------------------------------------------------

  function normalizeEnv(envObj) {
    if (!envObj || typeof envObj !== 'object') return undefined;
    const out = {};
    const keys = Object.keys(envObj);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      if (envObj[k] !== undefined) out[k] = String(envObj[k]);
    }
    return out;
  }

  function spawnAsyncCore(argv, opts) {
    const o = opts || {};
    let stdio = o.stdio;
    let stdinMode = 'ignore', stdoutMode = 'pipe', stderrMode = 'pipe';
    if (typeof stdio === 'string') {
      stdinMode = stdoutMode = stderrMode = stdio;
    } else if (Array.isArray(stdio)) {
      stdinMode = stdio[0] || 'pipe';
      stdoutMode = stdio[1] || 'pipe';
      stderrMode = stdio[2] || 'pipe';
    } else {
      if (o.stdin !== undefined) stdinMode = o.stdin;
      if (o.stdout !== undefined) stdoutMode = o.stdout;
      if (o.stderr !== undefined) stderrMode = o.stderr;
    }

    const resolveStdioFd = (m) => {
      if (typeof m === 'number' && Number.isInteger(m) && m >= 0) return m;
      if (m && typeof m === 'object' && typeof m.fd === 'number' && Number.isInteger(m.fd) && m.fd >= 0) return m.fd;
      if (m && typeof m === 'object' && m._handle && typeof m._handle.fd === 'number' && Number.isInteger(m._handle.fd) && m._handle.fd >= 0) return m._handle.fd;
      return -1;
    };
    if (stdinMode === 0) stdinMode = 'inherit';
    if (stdoutMode === 1) stdoutMode = 'inherit';
    if (stderrMode === 2) stderrMode = 'inherit';
    const extraFds = [];
    const inTargetFd = resolveStdioFd(stdinMode);
    if (inTargetFd >= 0) {
      stdinMode = 'inherit';
      if (inTargetFd !== 0) extraFds.push({ target: 0, src: inTargetFd });
    }
    const outTargetFd = resolveStdioFd(stdoutMode);
    if (outTargetFd >= 0) stdoutMode = 'pipe';
    const errTargetFd = resolveStdioFd(stderrMode);
    if (errTargetFd >= 0) stderrMode = 'pipe';
    const extraPipePairs = [];
    if (Array.isArray(stdio)) {
      let hasExtraPipe = false;
      for (let i = 3; i < stdio.length; i++) {
        if (stdio[i] === 'pipe') { hasExtraPipe = true; break; }
      }
      if (hasExtraPipe && !globalThis.__home_tool_ipc_sockets && builtins) {
        void (builtins.net && builtins.net.Socket);
      }
      const ipcSocks = globalThis.__home_tool_ipc_sockets;
      for (let i = 3; i < stdio.length; i++) {
        const entry = stdio[i];
        if (entry === 'pipe' && ipcSocks && typeof ipcSocks.unixSocketPair === 'function') {
          const pair = ipcSocks.unixSocketPair();
          if (pair && typeof pair.fd0 === 'number' && pair.fd0 >= 0 && typeof pair.fd1 === 'number' && pair.fd1 >= 0) {
            extraFds.push({ target: i, src: pair.fd1 });
            extraPipePairs.push({ index: i, parentFd: pair.fd0, childFd: pair.fd1 });
          }
        } else {
          const srcFd = resolveStdioFd(entry);
          if (srcFd >= 0) extraFds.push({ target: i, src: srcFd });
        }
      }
    }

    const nativeOpts = {
      cwd: o.cwd ? String(o.cwd) : undefined,
      stdin: stdinMode,
      stdout: stdoutMode,
      stderr: stderrMode,
      detached: Boolean(o.detached),
      env: o.env ? normalizeEnv(o.env) : undefined,
      extraFds: extraFds.length > 0 ? extraFds : undefined,
    };

    // A detached child is forked once and made a session leader, as in Node.js
    // and Bun: kill(-pid) reaches its group, exit events carry the real status,
    // and unref() lets it outlive this process.
    const started = spawnAsyncNative(JSON.stringify(argv), JSON.stringify(nativeOpts));
    if (extraPipePairs.length > 0) {
      const ipcSocks = globalThis.__home_tool_ipc_sockets;
      for (let i = 0; i < extraPipePairs.length; i++) {
        if (ipcSocks && typeof ipcSocks.close === 'function') {
          try { ipcSocks.close(extraPipePairs[i].childFd); } catch {}
        }
        if ((!started || started.error) && ipcSocks && typeof ipcSocks.close === 'function') {
          try { ipcSocks.close(extraPipePairs[i].parentFd); } catch {}
        }
      }
    }
    if (!started) {
      const fsMod = builtins && builtins.fs;
      if (fsMod && typeof fsMod.openSync === 'function') {
        let probeFd = -1;
        try {
          probeFd = fsMod.openSync('/dev/null', 'r');
        } catch (probeErr) {
          if (probeErr && (probeErr.code === 'EMFILE' || probeErr.code === 'ENFILE')) {
            return { error: probeErr.code, errno: probeErr.errno || -24, detached: false, pid: undefined, stdinFd: -1, stdoutFd: -1, stderrFd: -1, outTargetFd: -1, errTargetFd: -1 };
          }
        } finally {
          if (probeFd >= 0 && typeof fsMod.closeSync === 'function') {
            try { fsMod.closeSync(probeFd); } catch {}
          }
        }
      }
      throw new Error(`Failed to spawn process: ${argv[0]}`);
    }
    if (started.error) {
      return { error: started.error, errno: started.errno, detached: false, pid: undefined, stdinFd: -1, stdoutFd: -1, stderrFd: -1, outTargetFd: -1, errTargetFd: -1 };
    }
    return { detached: false, pid: started.pid, stdinFd: started.stdinFd, stdoutFd: started.stdoutFd, stderrFd: started.stderrFd, outTargetFd, errTargetFd, extraPipePairs };
  }

  function makeSpawnError(code, errno, command, args) {
    const err = new Error(`spawn ${command} ${code}`);
    err.code = code;
    err.errno = errno;
    err.syscall = `spawn ${command}`;
    err.path = command;
    err.spawnargs = args;
    return err;
  }

  const CP_KNOWN_SIGNALS = {
    SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGIOT: 6,
    SIGBUS: 7, SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12,
    SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15, SIGSTKFLT: 16, SIGCHLD: 17, SIGCONT: 18,
    SIGSTOP: 19, SIGTSTP: 20, SIGTTIN: 21, SIGTTOU: 22, SIGURG: 23, SIGXCPU: 24,
    SIGXFSZ: 25, SIGVTALRM: 26, SIGPROF: 27, SIGWINCH: 28, SIGIO: 29, SIGPOLL: 29,
    SIGPWR: 30, SIGSYS: 31, SIGINFO: 29, SIGEMT: 7,
  };
  function makeCpErr(code, msg, Ctor = TypeError) {
    const e = new Ctor(msg);
    e.code = code;
    return e;
  }
  function getKnownSignalTable() {
    const osMod = builtins['node:os'] || builtins.os;
    if (osMod && osMod.constants && osMod.constants.signals && typeof osMod.constants.signals === 'object') {
      return osMod.constants.signals;
    }
    return CP_KNOWN_SIGNALS;
  }
  function validateSpawnArgsAndOptions(command, args, options) {
    if (typeof command !== 'string') {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "file" argument must be of type string.');
    }
    if (command.length === 0) {
      throw makeCpErr('ERR_INVALID_ARG_VALUE', 'The argument "file" cannot be empty.');
    }
    let normArgs;
    let normOpts;
    if (args === undefined || args === null) {
      normArgs = [];
      normOpts = options;
    } else if (Array.isArray(args)) {
      normArgs = args;
      normOpts = options;
    } else if (typeof args === 'object' && options === undefined) {
      normArgs = [];
      normOpts = args;
    } else {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "args" argument must be an instance of Array.');
    }
    if (normOpts !== undefined) {
      if (normOpts === null || typeof normOpts !== 'object' || Array.isArray(normOpts)) {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      }
    }
    const opts = Object.assign({}, normOpts || {});
    if (opts.cwd !== undefined && opts.cwd !== null) {
      const isUrl = typeof opts.cwd === 'object' && typeof URL === 'function' && opts.cwd instanceof URL;
      if (typeof opts.cwd !== 'string' && !isUrl) {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.cwd" property must be of type string or an instance of URL.');
      }
    }
    for (const bk of ['detached', 'windowsHide', 'windowsVerbatimArguments']) {
      if (opts[bk] !== undefined && opts[bk] !== null && typeof opts[bk] !== 'boolean') {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', `The "options.${bk}" property must be of type boolean.`);
      }
    }
    for (const ik of ['uid', 'gid']) {
      if (opts[ik] !== undefined && opts[ik] !== null) {
        const v = opts[ik];
        if (typeof v !== 'number' || !Number.isInteger(v) || v < -2147483648 || v > 4294967295) {
          throw makeCpErr('ERR_INVALID_ARG_TYPE', `The "options.${ik}" property must be a 32-bit integer.`);
        }
      }
    }
    if (opts.shell !== undefined && opts.shell !== null && typeof opts.shell !== 'boolean' && typeof opts.shell !== 'string') {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.shell" property must be of type boolean or string.');
    }
    if (opts.argv0 !== undefined && opts.argv0 !== null && typeof opts.argv0 !== 'string') {
      throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.argv0" property must be of type string.');
    }
    if (opts.timeout !== undefined && opts.timeout !== null) {
      const t = opts.timeout;
      if (typeof t !== 'number' || !Number.isInteger(t) || t < 0 || t > 0xffffffff) {
        throw makeCpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${t}`, RangeError);
      }
    }
    if (opts.maxBuffer !== undefined && opts.maxBuffer !== null) {
      const mb = opts.maxBuffer;
      if (typeof mb !== 'number' || Number.isNaN(mb) || mb < 0) {
        throw makeCpErr('ERR_OUT_OF_RANGE', `The value of "options.maxBuffer" is out of range. Received ${mb}`, RangeError);
      }
    }
    if (opts.killSignal !== undefined && opts.killSignal !== null) {
      const ks = opts.killSignal;
      const sigTable = getKnownSignalTable();
      if (typeof ks === 'string') {
        const up = ks.toUpperCase();
        if (!Object.prototype.hasOwnProperty.call(sigTable, up)) {
          throw makeCpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`);
        }
        opts.killSignal = up;
      } else if (typeof ks === 'number') {
        let found = false;
        if (Number.isInteger(ks) && ks > 0) {
          for (const k of Object.keys(sigTable)) {
            if (sigTable[k] === ks) { found = true; break; }
          }
        }
        if (!found) throw makeCpErr('ERR_UNKNOWN_SIGNAL', `Unknown signal: ${ks}`);
      } else {
        throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.killSignal" property must be of type string or number.');
      }
    }
    if (opts.serialization !== undefined && opts.serialization !== 'json' && opts.serialization !== 'advanced') {
      const utilMod = builtins['node:util'] || builtins.util;
      const rec = utilMod && typeof utilMod.inspect === 'function' ? utilMod.inspect(opts.serialization) : String(opts.serialization);
      throw makeCpErr('ERR_INVALID_ARG_VALUE', `The argument 'options.serialization' must be one of: undefined, 'json', 'advanced'. Received ${rec}`);
    }
    if (typeof opts.stdio === 'string') {
      if (opts.stdio !== 'pipe' && opts.stdio !== 'ignore' && opts.stdio !== 'inherit' && opts.stdio !== 'overlapped') {
        throw makeCpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio' is invalid. Received '${opts.stdio}'`);
      }
    } else if (Array.isArray(opts.stdio)) {
      let ipcCount = 0;
      for (let i = 0; i < opts.stdio.length; i++) {
        const s = opts.stdio[i];
        if (s === 'ipc') ipcCount++;
        else if (typeof s === 'string' && s !== 'pipe' && s !== 'ignore' && s !== 'inherit' && s !== 'overlapped') {
          throw makeCpErr('ERR_INVALID_ARG_VALUE', `The argument 'stdio[${i}]' is invalid. Received '${s}'`);
        }
      }
      if (ipcCount > 1) {
        throw makeCpErr('ERR_IPC_ONE_PIPE', 'Child process can have only one IPC pipe', Error);
      }
      if (fs && typeof fs.fstatSync === 'function') {
        for (let i = 0; i < opts.stdio.length; i++) {
          const s = opts.stdio[i];
          if (typeof s === 'number' && Number.isInteger(s) && s > 2) {
            try {
              fs.fstatSync(s);
            } catch (fdErr) {
              if (fdErr && fdErr.code === 'EBADF') {
                const e = new Error('spawn EBADF');
                e.code = 'EBADF';
                e.errno = -9;
                e.syscall = 'spawn';
                throw e;
              }
            }
          }
        }
      }
    }
    return { command, args: normArgs, opts };
  }

  let nodeSpawnIpcSeq = 0;
  function nodeSpawn(command, args, options) {
    const validated = validateSpawnArgsAndOptions(command, args, options);
    const rawArgs = validated.args.map(String);
    const opts = validated.opts;
    if (opts.env && typeof opts.env === 'object') {
      const flatEnv = {};
      for (const k in opts.env) {
        const v = opts.env[k];
        if (v !== undefined) flatEnv[k] = String(v);
      }
      opts.env = flatEnv;
    }
    if (opts.stdio === undefined && opts.stdin === undefined) {
      opts.stdin = 'pipe';
    }
    let resolvedCwd = undefined;
    if (opts.cwd !== undefined && opts.cwd !== null && opts.cwd !== '') {
      if (typeof opts.cwd === 'object' && typeof URL === 'function' && opts.cwd instanceof URL) {
        const urlMod = builtins['node:url'] || builtins.url;
        if (urlMod && typeof urlMod.fileURLToPath === 'function') {
          resolvedCwd = urlMod.fileURLToPath(opts.cwd);
        } else {
          resolvedCwd = String(opts.cwd);
        }
      } else {
        resolvedCwd = String(opts.cwd);
      }
      opts.cwd = resolvedCwd;
    } else {
      delete opts.cwd;
    }

    const argv = opts.shell
      ? [typeof opts.shell === 'string' ? opts.shell : '/bin/sh', '-c', rawArgs.length > 0 ? String(command) + ' ' + rawArgs.join(' ') : String(command)]
      : [String(command)].concat(rawArgs);

    const ee = new EventEmitter();
    const _spawnAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
    const _spawnAlsSnap = (_spawnAls && typeof _spawnAls._hasActiveContext === 'function' && _spawnAls._hasActiveContext()) ? _spawnAls.snapshot() : null;
    if (_spawnAlsSnap) {
      const _origSpawnEmit = ee.emit;
      ee.emit = function emit(...args) { return _spawnAlsSnap.call(this, _origSpawnEmit, ...args); };
    }
    ee.spawnfile = argv[0];
    ee.spawnargs = opts.argv0 !== undefined ? [String(opts.argv0)].concat(argv.slice(1)) : argv.slice();
    ee.exitCode = null;
    ee.signalCode = null;
    ee.killed = false;
    ee.connected = false;

    const fsMod = builtins['node:fs'] || builtins.fs;
    if (resolvedCwd !== undefined && fsMod && typeof fsMod.existsSync === 'function' && !fsMod.existsSync(resolvedCwd)) {
      ee.pid = undefined;
      ee.stdin = createWritablePipe(-1);
      ee.stdout = createPipeStream(-1);
      ee.stderr = createPipeStream(-1);
      ee.stdio = [ee.stdin, ee.stdout, ee.stderr];
      ee.kill = function () { ee.killed = true; return false; };
      ee.unref = function () {};
      ee.ref = function () {};
      queueMicrotask(() => {
        const err = makeSpawnError('ENOENT', -2, String(command), rawArgs);
        ee.exitCode = -1;
        ee.emit('error', err);
        ee.emit('exit', -1, null);
        ee.emit('close', -1, null);
      });
      return ee;
    }

    const wantsIpc = Array.isArray(opts.stdio) && opts.stdio.indexOf('ipc') !== -1;
    let ipcServer = null;
    let ipcSocket = null;
    let ipcSockPath = null;
    let ipcConnected = false;
    const pendingIpcOut = [];
    let ipcRecvBuf = '';
    const existingIpcEnv = opts.env && opts.env.HOME_IPC_SOCKET;
    const useAdvIpc = opts.serialization === 'advanced';
    let pendingIpcMsgs = 0;
    if (wantsIpc && !existingIpcEnv) {
      const netMod = builtins['node:net'] || builtins.net;
      const osMod = builtins['node:os'] || builtins.os;
      if (netMod && typeof netMod.createServer === 'function' && osMod && pathMod) {
        ipcSockPath = pathMod.join(osMod.tmpdir(), `home-ipc-${process.pid}-${Date.now()}-${++nodeSpawnIpcSeq}.sock`);
        try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {}
        ipcConnected = true;
        const ipcExtraEnv = { HOME_IPC_SOCKET: ipcSockPath };
        if (useAdvIpc) ipcExtraEnv.HOME_IPC_SERIALIZATION = 'advanced';
        opts.env = Object.assign({}, opts.env || process.env, ipcExtraEnv);
        const cleanupIpc = () => {
          if (ipcSocket) { try { ipcSocket.destroy(); } catch {} ipcSocket = null; }
          if (ipcServer) { try { ipcServer.close(); } catch {} ipcServer = null; }
          if (ipcSockPath) { try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {} ipcSockPath = null; }
        };
        ipcServer = netMod.createServer((sock) => {
          ipcSocket = sock;
          sock.on('error', () => {});
          while (pendingIpcOut.length > 0) {
            const item = pendingIpcOut.shift();
            try { sock.write(item.payload, item.cb); } catch (err) { if (item.cb) item.cb(err); }
          }
          const ipcChunks = [];
          let advNeed = -1;
          let advAvail = 0;
          const consumeAdv = (n) => {
            if (n === 0) return BufferCtor.alloc(0);
            if (ipcChunks.length === 1 && ipcChunks[0].byteLength === n) {
              advAvail -= n;
              return ipcChunks.pop();
            }
            const out = BufferCtor.allocUnsafe(n);
            let off = 0;
            while (off < n) {
              const head = ipcChunks[0];
              const take = Math.min(n - off, head.byteLength);
              head.copy(out, off, 0, take);
              off += take;
              if (take === head.byteLength) ipcChunks.shift();
              else ipcChunks[0] = head.subarray(take);
            }
            advAvail -= n;
            return out;
          };
          sock.on('data', (chunk) => {
            const b = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk);
            if (useAdvIpc) {
              if (b.byteLength === 0) return;
              ipcChunks.push(b);
              advAvail += b.byteLength;
              const v8Mod = builtins['node:v8'] || builtins.v8;
              while (true) {
                if (advNeed === -1) {
                  if (advAvail < 4) break;
                  const hdr = consumeAdv(4);
                  advNeed = hdr.readUInt32BE(0);
                }
                if (advAvail < advNeed) break;
                const msgBuf = consumeAdv(advNeed);
                advNeed = -1;
                let parsed;
                try {
                  parsed = v8Mod && typeof v8Mod.deserialize === 'function'
                    ? v8Mod.deserialize(msgBuf)
                    : JSON.parse(msgBuf.toString('utf8'));
                } catch { continue; }
                const msgToEmit = parsed;
                const schedIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                  ? globalThis.process.nextTick
                  : queueMicrotask;
                pendingIpcMsgs++;
                schedIpc(() => { pendingIpcMsgs--; ee.emit('message', msgToEmit); });
              }
              return;
            }
            let pos = 0;
            let nl;
            while ((nl = b.indexOf(0x0a, pos)) !== -1) {
              let lineBuf;
              if (ipcChunks.length === 0) {
                lineBuf = b.subarray(pos, nl);
              } else {
                if (nl > pos) ipcChunks.push(b.subarray(pos, nl));
                lineBuf = BufferCtor.concat(ipcChunks);
                ipcChunks.length = 0;
              }
              pos = nl + 1;
              if (lineBuf.length === 0) continue;
              let parsed;
              try {
                parsed = JSON.parse(lineBuf.toString('utf8'));
              } catch { continue; }
              const msgToEmit = parsed;
              const schedIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                ? globalThis.process.nextTick
                : queueMicrotask;
              pendingIpcMsgs++;
              schedIpc(() => { pendingIpcMsgs--; ee.emit('message', msgToEmit); });
            }
            if (pos < b.length) ipcChunks.push(pos === 0 ? b : b.subarray(pos));
          });
          sock.on('close', () => {
            if (ipcConnected) {
              ipcConnected = false;
              const schedClose = (globalThis.process && typeof globalThis.process.nextTick === 'function')
                ? globalThis.process.nextTick
                : queueMicrotask;
              schedClose(() => { ee.emit('disconnect'); });
            }
            cleanupIpc();
          });
        });
        ipcServer.listen(ipcSockPath);
        ee._cleanupIpc = cleanupIpc;
        Object.defineProperty(ee, 'connected', {
          get() { return ipcConnected; },
          enumerable: true,
          configurable: true,
        });
        ee.send = function send(message, sendHandle, sendOpts, callback) {
          if (message === undefined) {
            const err = new TypeError('The "message" argument must be specified');
            err.code = 'ERR_MISSING_ARGS';
            throw err;
          }
          if (typeof message === 'symbol' || typeof message === 'function' || (!useAdvIpc && typeof message === 'bigint')) {
            const rec = typeof message === 'symbol' ? `type symbol (${String(message)})`
              : (typeof message === 'bigint' ? `type bigint (${message}n)` : `function ${message.name}`);
            const err = new TypeError(`The "message" argument must be one of type string, object, number, or boolean. Received ${rec}`);
            err.code = 'ERR_INVALID_ARG_TYPE';
            throw err;
          }
          const cb = typeof sendHandle === 'function' ? sendHandle
            : (typeof sendOpts === 'function' ? sendOpts : (typeof callback === 'function' ? callback : null));
          if (typeof sendHandle !== 'function' && typeof sendOpts !== 'function' && sendOpts !== undefined) {
            if (sendOpts === null || typeof sendOpts !== 'object') {
              const err = new TypeError('The "options" argument must be of type object.');
              err.code = 'ERR_INVALID_ARG_TYPE';
              throw err;
            }
            if (sendOpts.keepOpen !== undefined && typeof sendOpts.keepOpen !== 'boolean') {
              const err = new TypeError('The "options.keepOpen" property must be of type boolean.');
              err.code = 'ERR_INVALID_ARG_TYPE';
              throw err;
            }
          }
          if (!ipcConnected) {
            const err = new Error('Channel closed');
            err.code = 'ERR_IPC_CHANNEL_CLOSED';
            const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
            if (cb) { sched(() => cb(err)); return false; }
            sched(() => ee.emit('error', err));
            return false;
          }
          let payload;
          if (useAdvIpc) {
            const v8Mod = builtins['node:v8'] || builtins.v8;
            const rawSer = v8Mod && typeof v8Mod.serialize === 'function'
              ? v8Mod.serialize(message)
              : BufferCtor.from(JSON.stringify(message), 'utf8');
            const serBuf = BufferCtor.isBuffer(rawSer) ? rawSer : BufferCtor.from(rawSer.buffer, rawSer.byteOffset, rawSer.byteLength);
            const frame = BufferCtor.allocUnsafe(4 + serBuf.byteLength);
            frame.writeUInt32BE(serBuf.byteLength, 0);
            serBuf.copy(frame, 4);
            payload = frame;
          } else {
            payload = JSON.stringify(message) + '\n';
          }
          if (ipcSocket) {
            try { ipcSocket.write(payload, cb || undefined); } catch (err) { if (cb) cb(err); return false; }
          } else {
            pendingIpcOut.push({ payload, cb });
          }
          return true;
        };
        ee.disconnect = function disconnect() {
          if (!ipcConnected) {
            const err = new Error('IPC channel is already disconnected');
            err.code = 'ERR_IPC_DISCONNECTED';
            throw err;
          }
          ipcConnected = false;
          if (ipcSocket) { try { ipcSocket.end(); } catch {} ipcSocket = null; }
          cleanupIpc();
          const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
          sched(() => ee.emit('disconnect'));
        };
      }
    }

    const info = spawnAsyncCore(argv, opts);

    if (info.error) {
      ipcConnected = false;
      if (ee._cleanupIpc) ee._cleanupIpc();
      ee.pid = undefined;
      ee.exitCode = null;
      ee.signalCode = null;
      ee.killed = false;
      if (info.error === 'EMFILE' || info.error === 'ENFILE') {
        ee.stdin = undefined;
        ee.stdout = undefined;
        ee.stderr = undefined;
        ee.stdio = undefined;
      } else {
        const stdioOpt = opts.stdio;
        const wantsIn = stdioOpt === undefined || stdioOpt === 'pipe' || (Array.isArray(stdioOpt) && (stdioOpt[0] === undefined || stdioOpt[0] === 'pipe'));
        const wantsOut = stdioOpt === undefined || stdioOpt === 'pipe' || (Array.isArray(stdioOpt) && (stdioOpt[1] === undefined || stdioOpt[1] === 'pipe'));
        const wantsErr = stdioOpt === undefined || stdioOpt === 'pipe' || (Array.isArray(stdioOpt) && (stdioOpt[2] === undefined || stdioOpt[2] === 'pipe'));
        ee.stdin = wantsIn ? createWritablePipe(-1) : null;
        ee.stdout = wantsOut ? createPipeStream(-1) : null;
        ee.stderr = wantsErr ? createPipeStream(-1) : null;
        ee.stdio = [ee.stdin, ee.stdout, ee.stderr];
      }
      ee.kill = function () { return false; };
      ee.unref = function () {};
      ee.ref = function () {};
      const err = makeSpawnError(info.error, info.errno, String(command), rawArgs);
      setImmediate(() => ee.emit('error', err));
      return ee;
    }

    ee.pid = info.pid;
    ee.stdin = info.stdinFd >= 0 ? createWritablePipe(info.stdinFd) : null;
    const rawStdoutPipe = info.stdoutFd >= 0 ? createPipeStream(info.stdoutFd) : null;
    const rawStderrPipe = info.stderrFd >= 0 ? createPipeStream(info.stderrFd) : null;
    if (rawStdoutPipe && info.outTargetFd >= 0) {
      const targetFd = info.outTargetFd;
      rawStdoutPipe.on('data', (chunk) => {
        const fsMod = builtins && builtins.fs;
        if (fsMod && typeof fsMod.writeSync === 'function') {
          try { fsMod.writeSync(targetFd, chunk); } catch {}
        }
      });
      ee.stdout = null;
    } else {
      ee.stdout = rawStdoutPipe;
    }
    if (rawStderrPipe && info.errTargetFd >= 0) {
      const targetFd = info.errTargetFd;
      rawStderrPipe.on('data', (chunk) => {
        const fsMod = builtins && builtins.fs;
        if (fsMod && typeof fsMod.writeSync === 'function') {
          try { fsMod.writeSync(targetFd, chunk); } catch {}
        }
      });
      ee.stderr = null;
    } else {
      ee.stderr = rawStderrPipe;
    }
    ee.stdio = [ee.stdin, ee.stdout, ee.stderr];
    const extraParentSockets = [];
    if (Array.isArray(opts.stdio) && opts.stdio.length > 3) {
      while (ee.stdio.length < opts.stdio.length) ee.stdio.push(null);
    }
    if (Array.isArray(info.extraPipePairs) && info.extraPipePairs.length > 0) {
      const netMod = builtins && (builtins.net || builtins['node:net']);
      for (let i = 0; i < info.extraPipePairs.length; i++) {
        const pair = info.extraPipePairs[i];
        while (ee.stdio.length <= pair.index) ee.stdio.push(null);
        if (netMod && typeof netMod.Socket === 'function') {
          try {
            const s = new netMod.Socket({ fd: pair.parentFd, readable: true, writable: true });
            if (typeof s.unref === 'function') s.unref();
            ee.stdio[pair.index] = s;
            extraParentSockets.push(s);
          } catch {
            const ipcSocks = globalThis.__home_tool_ipc_sockets;
            if (ipcSocks && typeof ipcSocks.close === 'function') {
              try { ipcSocks.close(pair.parentFd); } catch {}
            }
          }
        } else {
          const ipcSocks = globalThis.__home_tool_ipc_sockets;
          if (ipcSocks && typeof ipcSocks.close === 'function') {
            try { ipcSocks.close(pair.parentFd); } catch {}
          }
        }
      }
    }

    if (info.detached) {
      ee.kill = function (sig) {
        ee.killed = true;
        if (ee.pid > 0) killNative(ee.pid, toSignalNumber(sig));
        return true;
      };
      ee.unref = function () {};
      ee.ref = function () {};
      setImmediate(() => ee.emit('spawn'));
      return ee;
    }

    let timeoutTimer = null;
    let onAbort = null;
    let lastKillSig = null;
    let exitEmitted = false;
    let deferredClose = null;
    const clearAux = () => {
      if (timeoutTimer) { clearTimeout(timeoutTimer); timeoutTimer = null; }
      if (opts.signal && onAbort && typeof opts.signal.removeEventListener === 'function') {
        try { opts.signal.removeEventListener('abort', onAbort); } catch {}
      }
      for (let i = 0; i < extraParentSockets.length; i++) {
        try { if (!extraParentSockets[i].destroyed) extraParentSockets[i].destroy(); } catch {}
      }
      extraParentSockets.length = 0;
    };
    const record = {
      pid: info.pid,
      _exited: false,
      _exitCode: null,
      _signalCode: null,
      _signalNumber: 0,
      _referenced: true,
      _stdoutPipe: rawStdoutPipe,
      _stderrPipe: rawStderrPipe,
      _onExit(code, sig) {
        clearAux();
        if (sig === null && lastKillSig && code === 128 + lastKillSig.num) {
          code = null;
          sig = lastKillSig.name;
          record._exitCode = null;
          record._signalCode = sig;
        } else if (sig === null && command === process.execPath && (code === 130 || code === 143)) {
          sig = code === 130 ? 'SIGINT' : 'SIGTERM';
          code = null;
          record._exitCode = null;
          record._signalCode = sig;
        }
        ee.exitCode = code;
        ee.signalCode = sig;
        const extIpc = ee._homeIpcState;
        const getIpcSock = () => ipcSocket || (extIpc && extIpc.socket) || null;
        const getPendingMsgs = () => pendingIpcMsgs + (extIpc ? extIpc.pending : 0);
        const hadIpc = Boolean((wantsIpc && !existingIpcEnv) || extIpc);
        const drainIpcSock = (limit) => {
          if (typeof globalThis.__home_tool_net_pump !== 'function') return;
          for (let d = 0; d < limit; d++) {
            const s = getIpcSock();
            if (!s || s.destroyed || s.readableEnded) break;
            let bits = 0;
            try { bits = globalThis.__home_tool_net_pump(); } catch { break; }
            if (!(bits & 2)) break;
          }
        };
        drainIpcSock(64);
        if (ee.stdin && typeof ee.stdin.destroy === 'function') ee.stdin.destroy();
        const schedExit = (globalThis.process && typeof globalThis.process.nextTick === 'function')
          ? globalThis.process.nextTick
          : queueMicrotask;
        const emitExitNow = () => {
          drainIpcSock(16);
          if (getPendingMsgs() > 0) {
            schedExit(emitExitNow);
            return;
          }
          ipcConnected = false;
          if (ee._cleanupIpc) ee._cleanupIpc();
          exitEmitted = true;
          ee.emit('exit', code, sig);
          if (deferredClose) {
            const dc = deferredClose;
            deferredClose = null;
            ee.emit('close', dc[0], dc[1]);
          }
        };
        if (hadIpc) {
          queueMicrotask(() => {
            drainIpcSock(16);
            schedExit(emitExitNow);
          });
        } else {
          emitExitNow();
        }
      },
      _onClose(code, sig) {
        if (!exitEmitted && ((wantsIpc && !existingIpcEnv) || ee._homeIpcState)) {
          deferredClose = [code, sig];
          return;
        }
        ee.emit('close', code, sig);
      },
    };
    activeChildren.push(record);

    ee.kill = function (sig) {
      ee.killed = true;
      const sigNum = toSignalNumber(sig);
      const sigName = typeof sig === 'string' ? sig.toUpperCase() : (SIGNAL_NAMES[sigNum] || 'SIGTERM');
      lastKillSig = { num: sigNum, name: sigName };
      if (ee.pid > 0 && !record._exited) killNative(ee.pid, sigNum);
      return true;
    };
    if (typeof Symbol.dispose === 'symbol') {
      ee[Symbol.dispose] = function () {
        if (!ee.killed) ee.kill();
      };
    }
    ee.unref = function () { record._referenced = false; };
    ee.ref = function () { record._referenced = true; };
    if (opts.timeout > 0) {
      timeoutTimer = setTimeout(() => { ee.kill(opts.killSignal || 'SIGTERM'); }, opts.timeout);
      if (timeoutTimer && typeof timeoutTimer.unref === 'function') timeoutTimer.unref();
    }
    if (opts.signal) {
      const makeAbortErr = () => {
        const e = new Error('The operation was aborted');
        e.name = 'AbortError';
        e.code = 'ABORT_ERR';
        if (opts.signal.reason !== undefined) e.cause = opts.signal.reason;
        return e;
      };
      onAbort = () => {
        ee.kill(opts.killSignal || 'SIGTERM');
        ee.emit('error', makeAbortErr());
      };
      if (opts.signal.aborted) queueMicrotask(onAbort);
      else if (typeof opts.signal.addEventListener === 'function') opts.signal.addEventListener('abort', onAbort, { once: true });
    }
    setImmediate(() => ee.emit('spawn'));
    return ee;
  }

  if (childProc) {
    if (fullAppMode && typeof childProc.spawnSync === 'function') {
      const origSpawnSync = childProc.spawnSync.bind(childProc);
      function normalizeStdioSync(stdio) {
        if (stdio === undefined || stdio === null) return ['pipe', 'pipe', 'pipe'];
        if (typeof stdio === 'string') return [stdio, stdio, stdio];
        if (Array.isArray(stdio)) {
          return [
            stdio[0] === 'inherit' || stdio[0] === 'ignore' ? stdio[0] : 'pipe',
            stdio[1] === 'inherit' || stdio[1] === 'ignore' ? stdio[1] : 'pipe',
            stdio[2] === 'inherit' || stdio[2] === 'ignore' ? stdio[2] : 'pipe',
          ];
        }
        return ['pipe', 'pipe', 'pipe'];
      }
      childProc.spawnSync = function spawnSync(command, args, options) {
        const validated = validateSpawnArgsAndOptions(command, args, options);
        const opts = validated.opts;
        let cmd = String(validated.command);
        let argv = validated.args.map(String);
        if (opts.shell) {
          const plat = globalThis.process && globalThis.process.platform;
          const defaultShell = plat === 'win32'
            ? ((globalThis.process.env && (globalThis.process.env.comspec || globalThis.process.env.COMSPEC)) || 'cmd.exe')
            : (plat === 'android' ? '/system/bin/sh' : '/bin/sh');
          const shellBin = typeof opts.shell === 'string' ? opts.shell : defaultShell;
          const full = argv.length ? cmd + ' ' + argv.join(' ') : cmd;
          cmd = shellBin;
          argv = plat === 'win32' ? ['/d', '/s', '/c', full] : ['-c', full];
        }
        const nativeOpts = {
          stdio: normalizeStdioSync(opts.stdio),
        };
        if (opts.cwd !== undefined && opts.cwd !== null) {
          if (typeof opts.cwd === 'object' && typeof URL === 'function' && opts.cwd instanceof URL) {
            const urlMod = builtins['node:url'] || builtins.url;
            nativeOpts.cwd = (urlMod && typeof urlMod.fileURLToPath === 'function') ? urlMod.fileURLToPath(opts.cwd) : String(opts.cwd);
          } else {
            nativeOpts.cwd = String(opts.cwd);
          }
        }
        if (opts.env !== undefined && opts.env !== null) nativeOpts.env = normalizeEnv(opts.env);
        if (opts.timeout !== undefined && opts.timeout !== null) nativeOpts.timeout = opts.timeout;
        if (opts.killSignal !== undefined && opts.killSignal !== null) nativeOpts.killSignal = opts.killSignal;
        if (opts.input !== undefined && opts.input !== null) {
          nativeOpts.input = typeof opts.input === 'string' ? BufferCtor.from(opts.input, 'utf8') : toUint8(opts.input);
        }
        if (opts.maxBuffer !== undefined && opts.maxBuffer !== null) {
          const mb = Number(opts.maxBuffer);
          nativeOpts.maxBuffer = Number.isFinite(mb) ? Math.min(Math.max(0, Math.trunc(mb)), 16 * 1024 * 1024) : 16 * 1024 * 1024;
        }
        const res = origSpawnSync(cmd, argv, nativeOpts);
        const enc = opts.encoding;
        if (enc && enc !== 'buffer') {
          if (res.stdout && typeof res.stdout !== 'string') res.stdout = BufferCtor.from(res.stdout).toString(enc);
          if (res.stderr && typeof res.stderr !== 'string') res.stderr = BufferCtor.from(res.stderr).toString(enc);
          if (Array.isArray(res.output)) {
            if (res.output[1] && typeof res.output[1] !== 'string') res.output[1] = res.stdout;
            if (res.output[2] && typeof res.output[2] !== 'string') res.output[2] = res.stderr;
          }
        }
        return res;
      };
      childProc.execFileSync = function execFileSync(file, args, options) {
        if (args && !Array.isArray(args) && typeof args === 'object') {
          options = args;
          args = [];
        }
        const opts = options || {};
        const res = childProc.spawnSync(file, args || [], opts);
        if (res.error) {
          if (res.error.stdout === undefined) res.error.stdout = res.stdout;
          if (res.error.stderr === undefined) res.error.stderr = res.stderr;
          if (res.error.output === undefined) res.error.output = res.output;
          if (res.error.status === undefined) res.error.status = res.status;
          if (res.error.signal === undefined) res.error.signal = res.signal;
          if (res.error.pid === undefined) res.error.pid = res.pid;
          throw res.error;
        }
        if (res.status !== 0 || res.signal) {
          const stderrText = res.stderr ? (typeof res.stderr === 'string' ? res.stderr : BufferCtor.from(res.stderr).toString('utf8')) : '';
          const cmdLabel = (args && args.length > 0) ? `${file} ${args.join(' ')}` : String(file);
          const msg = stderrText ? `Command failed: ${cmdLabel}\n${stderrText}` : `Command failed: ${cmdLabel}`;
          const err = new Error(msg);
          err.pid = res.pid;
          err.status = res.status;
          err.signal = res.signal;
          err.stdout = res.stdout;
          err.stderr = res.stderr;
          err.output = res.output;
          throw err;
        }
        return res.stdout !== null && res.stdout !== undefined
          ? res.stdout
          : (opts.encoding && opts.encoding !== 'buffer' ? '' : BufferCtor.alloc(0));
      };
      childProc.execSync = function execSync(command, options) {
        const opts = options || {};
        const shellBin = typeof opts.shell === 'string' ? opts.shell : '/bin/sh';
        const cmdStr = String(command);
        let shellCmd = cmdStr;
        if (opts.timeout > 0) {
          const trimmed = cmdStr.trim();
          const unquoted = trimmed.replace(/"(?:\\.|[^"\\])*"|'(?:[^']*)'/g, '');
          if (/^["'/$]/.test(trimmed) && !/[;&|\n<>`]/.test(unquoted)) {
            shellCmd = `exec ${cmdStr}`;
          }
        }
        const effOpts = Object.assign({}, opts, { shell: false, _origCmd: cmdStr });
        try {
          return childProc.execFileSync(shellBin, ['-c', shellCmd], effOpts);
        } catch (err) {
          if (err && typeof err.message === 'string' && err.message.startsWith('Command failed: ')) {
            err.message = `Command failed: ${cmdStr}`;
          }
          throw err;
        }
      };
    }

    if (typeof childProc.spawn !== 'function' || fullAppMode) {
      childProc.spawn = nodeSpawn;
    }
    if (typeof childProc.execFile !== 'function' || fullAppMode) {
      childProc.execFile = function execFile(file, args, options, callback) {
        if (typeof file !== 'string') {
          throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "file" argument must be of type string.');
        }
        if (file.length === 0) {
          throw makeCpErr('ERR_INVALID_ARG_VALUE', 'The argument "file" cannot be empty.');
        }
        if (typeof args === 'function') {
          callback = args;
          args = [];
          options = {};
        } else if (Array.isArray(args)) {
          if (typeof options === 'function') {
            callback = options;
            options = {};
          } else {
            if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
            }
            if (callback !== undefined && callback !== null && typeof callback !== 'function') {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
            }
          }
        } else if (args === undefined || args === null) {
          args = [];
          if (typeof options === 'function') {
            callback = options;
            options = {};
          } else {
            if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
            }
            if (callback !== undefined && callback !== null && typeof callback !== 'function') {
              throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
            }
          }
        } else if (typeof args === 'object') {
          const maybeCb = options;
          options = args;
          args = [];
          if (typeof maybeCb === 'function') {
            callback = maybeCb;
          } else if (maybeCb !== undefined && maybeCb !== null) {
            throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.');
          } else {
            callback = undefined;
          }
        } else {
          throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "args" argument must be an instance of Array.');
        }
        const _efAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
        if (typeof callback === 'function' && _efAls && typeof _efAls._hasActiveContext === 'function' && _efAls._hasActiveContext()) callback = _efAls.bind(callback);
        const opts = options || {};
        const signal = opts.signal;
        if (signal !== undefined) {
          if (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function') {
            const err = new TypeError('The "options.signal" property must be an instance of AbortSignal.');
            err.code = 'ERR_INVALID_ARG_TYPE';
            throw err;
          }
        }
        if (opts.timeout !== undefined && opts.timeout !== null) {
          const t = opts.timeout;
          if (typeof t !== 'number') {
            throw makeCpErr('ERR_INVALID_ARG_TYPE', 'The "options.timeout" property must be of type number.');
          }
          if (!Number.isInteger(t) || t < 0 || t > 0xffffffff) {
            throw makeCpErr('ERR_OUT_OF_RANGE', `The value of "options.timeout" is out of range. Received ${t}`, RangeError);
          }
        }
        const killSignal = opts.killSignal !== undefined ? opts.killSignal : 'SIGTERM';
        const maxBuffer = opts.maxBuffer !== undefined ? opts.maxBuffer : (1024 * 1024);
        const makeAbortErr = (sig) => {
          const e = sig && sig.reason !== undefined
            ? new Error('The operation was aborted', { cause: sig.reason })
            : new Error('The operation was aborted');
          e.name = 'AbortError';
          e.code = 'ABORT_ERR';
          return e;
        };
        const cmdStr = opts._origCmd !== undefined ? opts._origCmd : `${file}${(args && args.length) ? ' ' + args.join(' ') : ''}`;
        const child = nodeSpawn(file, args || [], Object.assign({}, opts, { stdio: ['ignore', 'pipe', 'pipe'], timeout: 0, signal: undefined }));
        const hasExplicitEnc = Object.prototype.hasOwnProperty.call(opts, 'encoding');
        const rawEnc = hasExplicitEnc ? opts.encoding : 'utf8';
        const streamEnc = (typeof rawEnc === 'string' && rawEnc !== 'buffer' && rawEnc.length > 0 && typeof BufferCtor.isEncoding === 'function' && BufferCtor.isEncoding(rawEnc)) ? rawEnc : null;
        if (streamEnc) {
          if (child.stdout && typeof child.stdout.setEncoding === 'function') child.stdout.setEncoding(streamEnc);
          if (child.stderr && typeof child.stderr.setEncoding === 'function') child.stderr.setEncoding(streamEnc);
        }
        const outChunks = [];
        const errChunks = [];
        let outBytes = 0;
        let errBytes = 0;
        let maxBufStream = null;
        let settled = false;
        let killedByTimeout = false;
        let timer = null;
        let onAbort = null;
        const cleanup = () => {
          if (timer) { clearTimeout(timer); timer = null; }
          if (signal && onAbort && typeof signal.removeEventListener === 'function') {
            try { signal.removeEventListener('abort', onAbort); } catch {}
            onAbort = null;
          }
        };
        const finishWithErr = (err) => {
          if (settled) return;
          settled = true;
          cleanup();
          if (typeof callback === 'function') {
            const outBuf = BufferCtor.from(concatUint8(outChunks));
            const errBuf = BufferCtor.from(concatUint8(errChunks));
            const stdout = streamEnc ? outBuf.toString(streamEnc) : outBuf;
            const stderr = streamEnc ? errBuf.toString(streamEnc) : errBuf;
            if (err && typeof err === 'object') {
              if (err.cmd === undefined) err.cmd = cmdStr;
              if (err.stdout === undefined) err.stdout = stdout;
              if (err.stderr === undefined) err.stderr = stderr;
            }
            callback(err, stdout, stderr);
          }
        };
        const closeChildPipes = () => {
          if (child.stdout && typeof child.stdout.destroy === 'function') { try { child.stdout.destroy(); } catch {} }
          if (child.stderr && typeof child.stderr.destroy === 'function') { try { child.stderr.destroy(); } catch {} }
        };
        if (signal) {
          onAbort = () => {
            try { child.kill(killSignal); } catch {}
            closeChildPipes();
            if (typeof child.unref === 'function') { try { child.unref(); } catch {} }
            finishWithErr(makeAbortErr(signal));
          };
          if (signal.aborted) {
            queueMicrotask(onAbort);
          } else {
            signal.addEventListener('abort', onAbort, { once: true });
          }
        }
        if (child.stdout) {
          child.stdout.on('data', (c) => {
            if (maxBufStream) return;
            const bytes = typeof c === 'string' ? BufferCtor.from(c, streamEnc || 'utf8') : toUint8(c);
            outChunks.push(bytes);
            outBytes += bytes.byteLength;
            if (outBytes > maxBuffer) {
              maxBufStream = 'stdout';
              try { child.kill(killSignal); } catch {}
              closeChildPipes();
            }
          });
        }
        if (child.stderr) {
          child.stderr.on('data', (c) => {
            if (maxBufStream) return;
            const bytes = typeof c === 'string' ? BufferCtor.from(c, streamEnc || 'utf8') : toUint8(c);
            errChunks.push(bytes);
            errBytes += bytes.byteLength;
            if (errBytes > maxBuffer) {
              maxBufStream = 'stderr';
              try { child.kill(killSignal); } catch {}
              closeChildPipes();
            }
          });
        }
        if (opts.timeout > 0) {
          timer = setTimeout(() => {
            timer = null;
            killedByTimeout = true;
            try { child.kill(killSignal); } catch {}
            closeChildPipes();
          }, opts.timeout);
          if (timer && typeof timer.unref === 'function') timer.unref();
        }
        child.on('exit', () => {
          if (killedByTimeout || maxBufStream) {
            setImmediate(closeChildPipes);
          }
        });
        child.on('error', (err) => {
          finishWithErr(err);
        });
        child.on('close', (code, sig) => {
          if (settled) return;
          settled = true;
          cleanup();
          if (typeof callback !== 'function') return;
          const outBuf = BufferCtor.from(concatUint8(outChunks));
          const errBuf = BufferCtor.from(concatUint8(errChunks));
          const effOutEnc = streamEnc || (child.stdout && child.stdout._encoding) || null;
          const effErrEnc = streamEnc || (child.stderr && child.stderr._encoding) || null;
          const stdout = effOutEnc ? outBuf.toString(effOutEnc) : outBuf;
          const stderr = effErrEnc ? errBuf.toString(effErrEnc) : errBuf;
          if (maxBufStream || outBuf.byteLength > maxBuffer || errBuf.byteLength > maxBuffer) {
            const which = maxBufStream || (outBuf.byteLength > maxBuffer ? 'stdout' : 'stderr');
            const truncStdout = effOutEnc
              ? (stdout.length > maxBuffer ? stdout.slice(0, maxBuffer) : stdout)
              : (outBuf.byteLength > maxBuffer ? outBuf.subarray(0, maxBuffer) : outBuf);
            const truncStderr = effErrEnc
              ? (stderr.length > maxBuffer ? stderr.slice(0, maxBuffer) : stderr)
              : (errBuf.byteLength > maxBuffer ? errBuf.subarray(0, maxBuffer) : errBuf);
            const err = new RangeError(`${which} maxBuffer length exceeded`);
            err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
            err.stdout = truncStdout;
            err.stderr = truncStderr;
            callback(err, truncStdout, truncStderr);
            return;
          }
          if (code === 0 && !sig && !killedByTimeout) {
            callback(null, stdout, stderr);
          } else {
            const err = new Error(`Command failed: ${cmdStr}${stderr ? '\n' + stderr : ''}`);
            err.killed = Boolean(child.killed || sig || killedByTimeout);
            let errCode = (sig || killedByTimeout) ? null : code;
            if (typeof errCode === 'number' && errCode < 0) {
              const utilMod = builtins['node:util'] || builtins.util;
              if (utilMod && typeof utilMod.getSystemErrorName === 'function') {
                try { errCode = utilMod.getSystemErrorName(errCode); } catch {}
              }
            }
            err.code = errCode;
            err.signal = sig || (killedByTimeout ? killSignal : null);
            err.cmd = cmdStr;
            err.stdout = stdout;
            err.stderr = stderr;
            callback(err, stdout, stderr);
          }
        });
        return child;
      };
    }
    if (typeof childProc.exec !== 'function' || fullAppMode) {
      childProc.exec = function exec(command, options, callback) {
        if (typeof options === 'function') { callback = options; options = {}; }
        const opts = options || {};
        const shellBin = typeof opts.shell === 'string' && opts.shell.length > 0 ? opts.shell : '/bin/sh';
        const cmdStr = String(command);
        let shellCmd = cmdStr;
        const trimmed = cmdStr.trim();
        const unquoted = trimmed.replace(/"(?:\\.|[^"\\])*"|'(?:[^']*)'/g, '');
        if (/^["'/$]/.test(trimmed) && !/[;&|\n<>`]/.test(unquoted)) {
          shellCmd = `exec ${cmdStr}`;
        }
        const effOpts = Object.assign({}, opts, { shell: false, _origCmd: cmdStr });
        return childProc.execFile(shellBin, ['-c', shellCmd], effOpts, callback);
      };
    }
  }


    // Bun hands out web ReadableStreams; the pipe underneath stays the owner of
    // the descriptor and is what the exit path drains.
    function createBunPipeReadableStream(pipe) {
      if (typeof globalThis.ReadableStream !== 'function') return pipe;
      const reader = pipe.getReader();
      let cancelled = false;
      return new globalThis.ReadableStream({
        pull(controller) {
          return reader.read().then((step) => {
            if (cancelled) return;
            if (step.done) {
              controller.close();
              return;
            }
            const val = step.value;
            controller.enqueue(new Uint8Array(val.buffer, val.byteOffset, val.byteLength));
          });
        },
        cancel() {
          cancelled = true;
          pipe.destroy();
        },
      }, { highWaterMark: 0 });
    }

    // Full app-runtime Bun.spawn with real streaming stdout/stderr pipes
    const _bunSpawnImpl = function bunSpawn(cmdOrOpts, maybeOpts) {
      let argv, opts;
      if (Array.isArray(cmdOrOpts)) { argv = cmdOrOpts; opts = maybeOpts || {}; }
      else { argv = cmdOrOpts.cmd; opts = cmdOrOpts; }
      if (Array.isArray(argv)) {
        for (let i = 0; i < argv.length; i++) {
          if (String(argv[i]).includes('\0')) {
            const e = new TypeError(`The argument 'args[${i}]' must be a string without null bytes.`);
            e.code = 'ERR_INVALID_ARG_VALUE';
            throw e;
          }
        }
      }
      if (opts && opts.cwd !== undefined && opts.cwd !== null && String(opts.cwd).includes('\0')) {
        const e = new TypeError("The argument 'cwd' must be a string without null bytes.");
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
      if (opts && opts.env && typeof opts.env === 'object') {
        for (const [ek, ev] of Object.entries(opts.env)) {
          if (String(ek).includes('\0') || (ev !== undefined && ev !== null && String(ev).includes('\0'))) {
            const e = new TypeError("The argument 'env' must be a string without null bytes.");
            e.code = 'ERR_INVALID_ARG_VALUE';
            throw e;
          }
        }
      }
      if (opts && opts.terminal && typeof globalThis.__home_tool_spawn_with_terminal === 'function') {
        return globalThis.__home_tool_spawn_with_terminal(argv, opts);
      }
      const rawStdin = opts.stdin !== undefined ? opts.stdin : (Array.isArray(opts.stdio) ? opts.stdio[0] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
      const rawStdout = opts.stdout !== undefined ? opts.stdout : (Array.isArray(opts.stdio) ? opts.stdio[1] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
      const rawStderr = opts.stderr !== undefined ? opts.stderr : (Array.isArray(opts.stdio) ? opts.stdio[2] : (typeof opts.stdio === 'string' ? opts.stdio : undefined));
      const isStdinData = rawStdin !== undefined && rawStdin !== null
        && rawStdin !== 'ignore' && rawStdin !== 'pipe' && rawStdin !== 'inherit' && rawStdin !== 'null'
        && (rawStdin instanceof Uint8Array || rawStdin instanceof ArrayBuffer || ArrayBuffer.isView(rawStdin)
          || typeof rawStdin.arrayBuffer === 'function' || typeof rawStdin.bytes === 'function');
      const isStdinBunFile = Boolean(rawStdin && typeof rawStdin === 'object' && typeof rawStdin.__homeFilePath === 'string');
      const wantsBunIpc = typeof opts.ipc === 'function'
        || (Array.isArray(opts.stdio) && opts.stdio.indexOf('ipc') !== -1);
      const useAdvIpc = opts.serialization !== 'json';
      let ipcServer = null;
      let ipcSocket = null;
      let ipcSockPath = null;
      let ipcConnected = false;
      const pendingIpcOut = [];
      let procRef = null;

      const alsCtor = builtins && builtins['node:async_hooks'] && builtins['node:async_hooks'].AsyncLocalStorage;
      const boundIpc = (typeof opts.ipc === 'function' && alsCtor && typeof alsCtor.bind === 'function')
        ? alsCtor.bind(opts.ipc)
        : opts.ipc;

      let spawnEnv = opts.env;
      if (isStdinBunFile || wantsBunIpc) {
        spawnEnv = Object.assign({}, opts.env || (globalThis.process ? globalThis.process.env : {}));
        if (isStdinBunFile) spawnEnv.HOME_STDIN_IS_FILE = '1';
      }

      const fsMod = builtins['node:fs'] || builtins.fs;
      const cleanupIpcServerAndPath = () => {
        if (ipcServer) { try { ipcServer.close(); } catch {} ipcServer = null; }
        if (ipcSockPath) { try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {} ipcSockPath = null; }
      };
      const cleanupIpcAll = () => {
        if (ipcSocket) { try { ipcSocket.destroy(); } catch {} ipcSocket = null; }
        cleanupIpcServerAndPath();
      };

      const existingIpcEnv = spawnEnv && spawnEnv.HOME_IPC_SOCKET;
      if (wantsBunIpc && !existingIpcEnv) {
        const netMod = builtins['node:net'] || builtins.net;
        if (netMod && typeof netMod.createServer === 'function' && osMod && pathMod) {
          ipcSockPath = pathMod.join(osMod.tmpdir(), `home-ipc-${process.pid}-${Date.now()}-${++nodeSpawnIpcSeq}.sock`);
          try { if (fsMod) fsMod.unlinkSync(ipcSockPath); } catch {}
          ipcConnected = true;
          spawnEnv.HOME_IPC_SOCKET = ipcSockPath;
          if (useAdvIpc) spawnEnv.HOME_IPC_SERIALIZATION = 'advanced';
          else delete spawnEnv.HOME_IPC_SERIALIZATION;

          const deliverIpcMessage = (msg) => {
            if (typeof boundIpc !== 'function') return;
            const schedIpc = (globalThis.process && typeof globalThis.process.nextTick === 'function')
              ? globalThis.process.nextTick
              : queueMicrotask;
            schedIpc(() => { boundIpc(msg, procRef); });
          };

          ipcServer = netMod.createServer((sock) => {
            ipcSocket = sock;
            if (record && record._referenced === false && typeof sock.unref === 'function') sock.unref();
            sock.on('error', () => {});
            while (pendingIpcOut.length > 0) {
              const payload = pendingIpcOut.shift();
              try { sock.write(payload); } catch {}
            }
            const ipcChunks = [];
            let advNeed = -1;
            let advAvail = 0;
            const consumeAdv = (n) => {
              if (n === 0) return BufferCtor.alloc(0);
              if (ipcChunks.length === 1 && ipcChunks[0].byteLength === n) {
                advAvail -= n;
                return ipcChunks.pop();
              }
              const out = BufferCtor.allocUnsafe(n);
              let off = 0;
              while (off < n) {
                const head = ipcChunks[0];
                const take = Math.min(n - off, head.byteLength);
                head.copy(out, off, 0, take);
                off += take;
                if (take === head.byteLength) ipcChunks.shift();
                else ipcChunks[0] = head.subarray(take);
              }
              advAvail -= n;
              return out;
            };
            sock.on('data', (chunk) => {
              const b = BufferCtor.isBuffer(chunk) ? chunk : BufferCtor.from(chunk);
              if (useAdvIpc) {
                if (b.byteLength === 0) return;
                ipcChunks.push(b);
                advAvail += b.byteLength;
                const v8Mod = builtins['node:v8'] || builtins.v8;
                while (true) {
                  if (advNeed === -1) {
                    if (advAvail < 4) break;
                    const hdr = consumeAdv(4);
                    advNeed = hdr.readUInt32BE(0);
                  }
                  if (advAvail < advNeed) break;
                  const msgBuf = consumeAdv(advNeed);
                  advNeed = -1;
                  let parsed;
                  try {
                    parsed = v8Mod && typeof v8Mod.deserialize === 'function'
                      ? v8Mod.deserialize(msgBuf)
                      : JSON.parse(msgBuf.toString('utf8'));
                  } catch { continue; }
                  deliverIpcMessage(parsed);
                }
                return;
              }
              let pos = 0;
              let nl;
              while ((nl = b.indexOf(0x0a, pos)) !== -1) {
                let lineBuf;
                if (ipcChunks.length === 0) {
                  lineBuf = b.subarray(pos, nl);
                } else {
                  if (nl > pos) ipcChunks.push(b.subarray(pos, nl));
                  lineBuf = BufferCtor.concat(ipcChunks);
                  ipcChunks.length = 0;
                }
                pos = nl + 1;
                if (lineBuf.length === 0) continue;
                let parsed;
                try {
                  parsed = JSON.parse(lineBuf.toString('utf8'));
                } catch { continue; }
                deliverIpcMessage(parsed);
              }
              if (pos < b.length) ipcChunks.push(pos === 0 ? b : b.subarray(pos));
            });
            sock.on('close', () => {
              ipcConnected = false;
              ipcSocket = null;
              cleanupIpcServerAndPath();
            });
          });
          ipcServer.listen(ipcSockPath);
        }
      }

      const info = spawnAsyncCore(argv, {
        cwd: opts.cwd,
        env: spawnEnv,
        detached: opts.detached,
        stdin: isStdinData ? 'pipe' : (rawStdin !== undefined && rawStdin !== null ? rawStdin : 'ignore'),
        stdout: rawStdout !== undefined && rawStdout !== null ? rawStdout : 'pipe',
        stderr: rawStderr !== undefined && rawStderr !== null ? rawStderr : 'inherit',
      });
      if (info.error) {
        ipcConnected = false;
        cleanupIpcAll();
        throw makeSpawnError(info.error, info.errno, String(argv[0]), argv.slice(1));
      }

      const stdoutPipe = info.stdoutFd >= 0 ? createPipeStream(info.stdoutFd) : null;
      const stderrPipe = info.stderrFd >= 0 ? createPipeStream(info.stderrFd) : null;
      const stdoutStream = stdoutPipe ? createBunPipeReadableStream(stdoutPipe) : null;
      const stderrStream = stderrPipe ? createBunPipeReadableStream(stderrPipe) : null;
      const stdinStream = info.stdinFd >= 0 ? createWritablePipe(info.stdinFd) : null;

      if (isStdinData && info.stdinFd >= 0) {
        const stdinFd = info.stdinFd;
        const pumpBytes = (bytes) => {
          let offset = 0;
          const step = () => {
            while (offset < bytes.byteLength) {
              const written = fdWriteFrom(stdinFd, bytes, offset, bytes.byteLength - offset);
              if (written > 0) {
                offset += written;
              } else if (written === -1) {
                setTimeout(step, 1);
                return;
              } else {
                break;
              }
            }
            fdClose(stdinFd);
          };
          step();
        };
        if (rawStdin instanceof Uint8Array || rawStdin instanceof ArrayBuffer || ArrayBuffer.isView(rawStdin)) {
          pumpBytes(toUint8(rawStdin));
        } else if (typeof rawStdin.bytes === 'function') {
          Promise.resolve(rawStdin.bytes()).then(b => pumpBytes(toUint8(b)), () => fdClose(stdinFd));
        } else if (typeof rawStdin.arrayBuffer === 'function') {
          Promise.resolve(rawStdin.arrayBuffer()).then(ab => pumpBytes(new Uint8Array(ab)), () => fdClose(stdinFd));
        }
      }

      let exitCode = null;
      let signalCode = null;
      let resolveExited;
      const exited = new Promise(r => { resolveExited = r; });

      const proc = {
        pid: info.pid,
        stdin: stdinStream,
        stdout: stdoutStream,
        stderr: stderrStream,
        exited,
        get exitCode() { return exitCode; },
        get signalCode() { return signalCode; },
        get killed() { return exitCode !== null || signalCode !== null; },
        get connected() { return ipcConnected; },
        kill(sig) {
          if (info.pid > 0) killNative(info.pid, toSignalNumber(sig));
        },
        send(message) {
          if (!ipcConnected) {
            const err = new Error(exitCode !== null || signalCode !== null
              ? 'Subprocess.send() cannot be used after the process has exited.'
              : 'Subprocess.send() can only be used if an IPC channel is open.');
            err.code = 'ERR_IPC_CHANNEL_CLOSED';
            throw err;
          }
          let payload;
          if (useAdvIpc) {
            const v8Mod = builtins['node:v8'] || builtins.v8;
            const rawSer = v8Mod && typeof v8Mod.serialize === 'function'
              ? v8Mod.serialize(message)
              : BufferCtor.from(JSON.stringify(message), 'utf8');
            const serBuf = BufferCtor.isBuffer(rawSer) ? rawSer : BufferCtor.from(rawSer.buffer, rawSer.byteOffset, rawSer.byteLength);
            const frame = BufferCtor.allocUnsafe(4 + serBuf.byteLength);
            frame.writeUInt32BE(serBuf.byteLength, 0);
            serBuf.copy(frame, 4);
            payload = frame;
          } else {
            payload = JSON.stringify(message) + '\n';
          }
          if (ipcSocket) {
            try { ipcSocket.write(payload); } catch { return false; }
          } else {
            pendingIpcOut.push(payload);
          }
          return true;
        },
        disconnect() {
          if (!ipcConnected) return;
          ipcConnected = false;
          if (ipcSocket) { try { ipcSocket.end(); } catch {} ipcSocket = null; }
          cleanupIpcServerAndPath();
        },
        ref() {
          if (record) record._referenced = true;
          if (ipcServer && typeof ipcServer.ref === 'function') ipcServer.ref();
          if (ipcSocket && typeof ipcSocket.ref === 'function') ipcSocket.ref();
        },
        unref() {
          if (record) record._referenced = false;
          if (ipcServer && typeof ipcServer.unref === 'function') ipcServer.unref();
          if (ipcSocket && typeof ipcSocket.unref === 'function') ipcSocket.unref();
        },
      };
      procRef = proc;
      if (typeof Symbol.dispose === 'symbol') {
        proc[Symbol.dispose] = function () {
          if (exitCode === null && signalCode === null) proc.kill();
        };
      }
      if (typeof Symbol.asyncDispose === 'symbol') {
        proc[Symbol.asyncDispose] = async function () {
          if (exitCode === null && signalCode === null) proc.kill();
          await exited;
        };
      }

      const boundOnExit = (typeof opts.onExit === 'function' && alsCtor && typeof alsCtor.bind === 'function')
        ? alsCtor.bind(opts.onExit)
        : opts.onExit;
      let record = null;
      if (info.detached) {
        exitCode = 0;
        resolveExited(0);
      } else {
        record = {
          pid: info.pid,
          _exited: false,
          _exitCode: null,
          _signalCode: null,
          _signalNumber: 0,
          _referenced: true,
          _stdoutPipe: stdoutPipe,
          _stderrPipe: stderrPipe,
          _onExit(code, sig, sigNum) {
            exitCode = code;
            signalCode = sig;
            ipcConnected = false;
            cleanupIpcServerAndPath();
            if (ipcSocket && typeof ipcSocket.unref === 'function') ipcSocket.unref();
            if (stdinStream && typeof stdinStream.destroy === 'function') stdinStream.destroy();
            resolveExited(code !== null ? code : 128 + (sigNum || 0));
            if (typeof boundOnExit === 'function') boundOnExit(proc, code, sig, undefined);
          },
          _onClose() {},
        };
        activeChildren.push(record);
      }
      return proc;
    };


  return {
    spawn: childProc ? childProc.spawn : nodeSpawn,
    execFile: childProc ? childProc.execFile : undefined,
    exec: childProc ? childProc.exec : undefined,
    spawnSync: childProc ? childProc.spawnSync : undefined,
    execFileSync: childProc ? childProc.execFileSync : undefined,
    execSync: childProc ? childProc.execSync : undefined,
    bunSpawn: _bunSpawnImpl,
  };
};

globalThis.__home_tool_init_app_req_resp = function(deps) {
  const {
    BufferCtor, HeadersCtor, concatUint8, decodeUtf8StripBom, encodeUtf8, fs,
    makeByteStream, makeFileBackingStream, readFileZeroCopy, teeStream, toUint8,
  } = deps;
  function isFormDataObj(v) {
    return Boolean(v && typeof v === 'object' && (
      (typeof globalThis.FormData === 'function' && v instanceof globalThis.FormData) ||
      (typeof v.entries === 'function' && typeof v.append === 'function' && typeof v.get === 'function' && !(v instanceof HeadersCtor) && !(typeof URLSearchParams === 'function' && v instanceof URLSearchParams))
    ));
  }

  function isBlobLike(v) {
    return Boolean(v && typeof v === 'object' && (
      (typeof globalThis.Blob === 'function' && v instanceof globalThis.Blob) ||
      v._bytes instanceof Uint8Array ||
      (typeof v.arrayBuffer === 'function' && typeof v.size === 'number' && !isFormDataObj(v))
    ));
  }

  function makeFormDataBoundary() {
    let hex = '';
    for (let i = 0; i < 32; i++) hex += ((Math.random() * 16) | 0).toString(16);
    return '----WebKitFormBoundary' + hex;
  }

  function escapeMultipartParam(s) {
    return String(s).replace(/\r/g, '%0D').replace(/\n/g, '%0A').replace(/"/g, '%22');
  }

  function snapshotFormDataEntries(fd) {
    const entries = [];
    for (const [k, v] of fd.entries()) entries.push([k, v]);
    return entries;
  }

  async function serializeFormDataEntriesAsync(entries, boundary) {
    const b = boundary || makeFormDataBoundary();
    const chunks = [];
    for (let i = 0; i < entries.length; i++) {
      const [k, v] = entries[i];
      const safeName = escapeMultipartParam(k);
      if (v && typeof v === 'object' && (v._bytes instanceof Uint8Array || typeof v.arrayBuffer === 'function')) {
        const fname = escapeMultipartParam(v.name || 'blob');
        const ctype = v.type || 'application/octet-stream';
        const data = v._bytes instanceof Uint8Array ? v._bytes : new Uint8Array(await v.arrayBuffer());
        chunks.push(encodeUtf8(`--${b}\r\nContent-Disposition: form-data; name="${safeName}"; filename="${fname}"\r\nContent-Type: ${ctype}\r\n\r\n`));
        chunks.push(data);
        chunks.push(encodeUtf8('\r\n'));
      } else {
        chunks.push(encodeUtf8(`--${b}\r\nContent-Disposition: form-data; name="${safeName}"\r\n\r\n${String(v)}\r\n`));
      }
    }
    chunks.push(encodeUtf8(`--${b}--\r\n`));
    return { bytes: concatUint8(chunks), contentType: `multipart/form-data; boundary=${b}` };
  }

  async function serializeFormDataAsync(fd, boundary) {
    return serializeFormDataEntriesAsync(snapshotFormDataEntries(fd), boundary);
  }

  function makeAsyncBytesStream(produceBytes) {
    return new globalThis.ReadableStream({
      async start(controller) {
        try {
          const bytes = await produceBytes();
          if (bytes && bytes.byteLength > 0) controller.enqueue(bytes);
          controller.close();
        } catch (err) {
          controller.error(err);
        }
      },
    });
  }

  function extractMultipartBoundary(ct) {
    const m = /(?:^|;)\s*boundary\s*=\s*/i.exec(ct);
    if (!m) return null;
    const rest = ct.slice(m.index + m[0].length);
    if (rest.length === 0) return null;
    if (rest.charCodeAt(0) === 34) {
      const endQuote = rest.indexOf('"', 1);
      if (endQuote <= 1) return null;
      return rest.slice(1, endQuote);
    }
    let end = rest.search(/[;\s]/);
    if (end === -1) end = rest.length;
    const token = rest.slice(0, end);
    if (!token || token.includes('"')) return null;
    return token;
  }

  function parseFormDataBytes(bytes, contentType) {
    const fd = new globalThis.FormData();
    const ct = String(contentType || '');
    const ctLower = ct.toLowerCase();
    if (ctLower.includes('application/x-www-form-urlencoded')) {
      const params = new URLSearchParams(decodeUtf8StripBom(bytes));
      for (const [k, v] of params.entries()) fd.append(k, v);
      return fd;
    }
    if (!ctLower.includes('multipart/form-data')) {
      throw new TypeError(`Invalid FormData Content-Type: ${ct || '(empty)'}`);
    }
    const boundary = extractMultipartBoundary(ct);
    if (!boundary) {
      throw new TypeError('Invalid multipart/form-data boundary');
    }
    const delim = encodeUtf8('--' + boundary);
    const buf = BufferCtor.from(bytes);
    let pos = buf.indexOf(delim);
    let sawEnd = false;
    while (pos !== -1) {
      let partStart = pos + delim.length;
      if (buf[partStart] === 45 && buf[partStart + 1] === 45) { sawEnd = true; break; } // '--' end
      if (buf[partStart] === 13 && buf[partStart + 1] === 10) partStart += 2;
      else if (buf[partStart] === 10) partStart += 1;
      const nextPos = buf.indexOf(delim, partStart);
      if (nextPos === -1) break;
      let partEnd = nextPos;
      if (partEnd >= 2 && buf[partEnd - 2] === 13 && buf[partEnd - 1] === 10) partEnd -= 2;
      else if (partEnd >= 1 && buf[partEnd - 1] === 10) partEnd -= 1;
      const part = buf.subarray(partStart, partEnd);
      let hdrEnd = part.indexOf(BufferCtor.from('\r\n\r\n'));
      let sepLen = 4;
      if (hdrEnd === -1) { hdrEnd = part.indexOf(BufferCtor.from('\n\n')); sepLen = 2; }
      if (hdrEnd !== -1) {
        const hdrText = part.subarray(0, hdrEnd).toString('utf8');
        const bodySlice = part.subarray(hdrEnd + sepLen);
        const nameMatch = /name="([^"]*)"/i.exec(hdrText);
        if (nameMatch) {
          const fieldName = nameMatch[1];
          const fileMatch = /filename="([^"]*)"/i.exec(hdrText);
          if (fileMatch) {
            const typeMatch = /content-type:\s*([^\r\n]+)/i.exec(hdrText);
            const f = new globalThis.File([bodySlice], fileMatch[1], { type: typeMatch ? typeMatch[1].trim() : 'application/octet-stream' });
            fd.append(fieldName, f);
          } else {
            fd.append(fieldName, bodySlice.toString('utf8'));
          }
        }
      }
      pos = nextPos;
    }
    if (!sawEnd) {
      throw new TypeError('FormData parse error missing final boundary');
    }
    return fd;
  }

  if (typeof globalThis.Blob !== 'function') {
    class HomeBlob {
      constructor(parts, opts) {
        const list = [];
        if (parts) {
          for (let i = 0; i < parts.length; i++) {
            const p = parts[i];
            list.push(p && p._bytes instanceof Uint8Array ? p._bytes : toUint8(p));
          }
        }
        this._bytes = concatUint8(list);
        this.type = opts && opts.type ? String(opts.type).toLowerCase() : '';
      }
      get size() { return this._bytes.byteLength; }
      async text() { return decodeUtf8StripBom(this._bytes); }
      async json() { return JSON.parse(await this.text()); }
      async formData() { return parseFormDataBytes(this._bytes, this.type || 'application/x-www-form-urlencoded'); }
      async bytes() { return this._bytes.slice(); }
      async arrayBuffer() { return this._bytes.buffer.slice(this._bytes.byteOffset, this._bytes.byteOffset + this._bytes.byteLength); }
      stream() { return makeByteStream(this._bytes, this.type); }
      slice(start, end, type) {
        const b = new HomeBlob([], { type: type || '' });
        b._bytes = this._bytes.slice(start, end);
        return b;
      }
    }
    globalThis.Blob = HomeBlob;
  } else if (globalThis.Blob.prototype && !globalThis.Blob.prototype.__homeFastStreamWrapped) {
    const _origBlobStream = typeof globalThis.Blob.prototype.stream === 'function' ? globalThis.Blob.prototype.stream : null;
    Object.defineProperty(globalThis.Blob.prototype, '__homeFastStreamWrapped', { value: true, configurable: true });
    globalThis.Blob.prototype.stream = function stream() {
      const self = this;
      if (self._bytes instanceof Uint8Array) return makeByteStream(self._bytes, self.type);
      if (typeof globalThis.__home_tool_blob_bytes === 'function') {
        const raw = globalThis.__home_tool_blob_bytes(self);
        if (raw instanceof Uint8Array) return makeByteStream(raw, self.type);
      }
      if (_origBlobStream) return _origBlobStream.call(self);
      return new globalThis.ReadableStream({
        async start(controller) {
          try {
            const ab = await self.arrayBuffer();
            const bytes = new Uint8Array(ab);
            if (bytes.byteLength > 0) controller.enqueue(bytes);
            controller.close();
          } catch (err) {
            controller.error(err);
          }
        },
      });
    };
  }

  async function drainStreamToBytes(stream) {
    const chunks = [];
    if (typeof stream.getReader === 'function') {
      const reader = stream.getReader();
      try {
        while (true) {
          const step = await reader.read();
          if (step.done) break;
          if (step.value !== undefined && step.value !== null) chunks.push(toUint8(step.value));
        }
      } finally {
        if (!stream || !stream.__homeBodyWatched) {
          try { reader.releaseLock(); } catch {}
        }
      }
      return concatUint8(chunks);
    }
    if (typeof stream[Symbol.asyncIterator] === 'function') {
      for await (const chunk of stream) chunks.push(toUint8(chunk));
      return concatUint8(chunks);
    }
    return new Uint8Array(0);
  }

  const requestState = new WeakMap();
  function getReqState(req) {
    const s = requestState.get(req);
    if (!s) {
      let msg = 'Expected this to be instanceof Request';
      if (req === null) msg += ', but received null';
      else if (typeof req === 'string') msg += `, but received type string ('${req}')`;
      else if (typeof req === 'number' || typeof req === 'boolean') msg += `, but received type ${typeof req} (${req})`;
      else if (typeof req === 'bigint') msg += `, but received type bigint (${req}n)`;
      else if (typeof req === 'symbol') msg += `, but received type symbol (${String(req)})`;
      else if (typeof req === 'function') msg += `, but received function ${req.name}`;
      else if (req !== undefined) msg += `, but received an instance of ${(req.constructor && req.constructor.name) || 'Object'}`;
      const err = new TypeError(msg);
      err.code = 'ERR_INVALID_THIS';
      throw err;
    }
    return s;
  }

  class Request {
    constructor(input, init) {
      const s = {
        url: '',
        method: 'GET',
        headers: null,
        signal: null,
        bodyUsed: false,
        bodyBytes: null,
        bodyStream: null,
        bodyFormData: null,
        bodyBlob: null,
      };
      requestState.set(this, s);
      const assignBody = (body) => {
        if (body === null || body === undefined) {
          return;
        }
        if (isFormDataObj(body)) {
          const boundary = makeFormDataBoundary();
          s.bodyFormData = { entries: snapshotFormDataEntries(body), boundary };
          if (!s.headers.has('content-type')) s.headers.set('content-type', `multipart/form-data; boundary=${boundary}`);
        } else if (isBlobLike(body)) {
          if (body._bytes instanceof Uint8Array) {
            s.bodyBytes = body._bytes;
          } else {
            s.bodyBlob = body;
          }
          if (!s.headers.has('content-type') && body.type) s.headers.set('content-type', body.type);
        } else if (typeof URLSearchParams === 'function' && body instanceof URLSearchParams) {
          s.bodyBytes = encodeUtf8(body.toString());
          if (!s.headers.has('content-type')) s.headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
        } else if (typeof body === 'object' && (typeof body.getReader === 'function' || typeof body[Symbol.asyncIterator] === 'function')) {
          s.bodyStream = body;
        } else if (typeof SharedArrayBuffer === 'function' && body instanceof SharedArrayBuffer) {
          s.bodyBytes = new Uint8Array(body).slice();
        } else {
          s.bodyBytes = toUint8(body);
        }
      };
      if (input instanceof Request) {
        const is = getReqState(input);
        s.url = is.url;
        s.method = (init && init.method ? String(init.method) : is.method).toUpperCase();
        s.headers = new HeadersCtor((init && init.headers) || is.headers);
        if (init && init.body !== undefined) {
          assignBody(init.body);
        } else {
          s.bodyBytes = is.bodyBytes;
          s.bodyStream = is.bodyStream || null;
          s.bodyFormData = is.bodyFormData ? { entries: is.bodyFormData.entries.slice(), boundary: is.bodyFormData.boundary } : null;
          s.bodyBlob = is.bodyBlob || null;
        }
        s.signal = (init && init.signal) || is.signal || (typeof globalThis.AbortController === 'function' ? new globalThis.AbortController().signal : null);
        s.cache = (init && init.cache !== undefined) ? String(init.cache) : (is.cache || 'default');
        s.mode = (init && init.mode !== undefined) ? String(init.mode) : (is.mode || 'cors');
        s.redirect = (init && init.redirect !== undefined) ? String(init.redirect) : (is.redirect || 'follow');
      } else {
        s.url = typeof input === 'string' ? input : (input && input.href ? String(input.href) : String(input));
        s.method = (init && init.method ? String(init.method) : 'GET').toUpperCase();
        s.headers = new HeadersCtor(init && init.headers);
        if (init && init.body !== undefined && init.body !== null) {
          assignBody(init.body);
        }
        s.signal = (init && init.signal) || (typeof globalThis.AbortController === 'function' ? new globalThis.AbortController().signal : null);
        s.cache = (init && init.cache !== undefined) ? String(init.cache) : 'default';
        s.mode = (init && init.mode !== undefined) ? String(init.mode) : 'cors';
        s.redirect = (init && init.redirect !== undefined) ? String(init.redirect) : 'follow';
      }
    }
    get url() { return getReqState(this).url; }
    get method() { return getReqState(this).method; }
    get headers() { return getReqState(this).headers; }
    get signal() { return getReqState(this).signal; }
    get cache() { return getReqState(this).cache; }
    get mode() { return getReqState(this).mode; }
    get redirect() { return getReqState(this).redirect; }
    get bodyUsed() {
      const s = getReqState(this);
      if (s.bodyUsed) return true;
      if (s.bodyStream && (s.bodyStream.locked || s.bodyStream._disturbed || s.bodyStream._homeDisturbed)) {
        s.bodyUsed = true;
        return true;
      }
      return false;
    }
    get body() {
      const s = getReqState(this);
      const watchStream = (st) => {
        if (st && typeof st === 'object' && !st.__homeBodyWatched) {
          try {
            Object.defineProperty(st, '__homeBodyWatched', { value: true, configurable: true });
            if (typeof st.getReader === 'function') {
              const origGetReader = st.getReader;
              Object.defineProperty(st, 'getReader', {
                value: function getReader() {
                  s.bodyUsed = true;
                  try { st._homeDisturbed = true; } catch {}
                  return origGetReader.apply(this, arguments);
                },
                configurable: true,
                writable: true,
              });
            }
            if (typeof st[Symbol.asyncIterator] === 'function') {
              const origAsyncIter = st[Symbol.asyncIterator];
              Object.defineProperty(st, Symbol.asyncIterator, {
                value: function() {
                  s.bodyUsed = true;
                  try { st._homeDisturbed = true; } catch {}
                  return origAsyncIter.apply(this, arguments);
                },
                configurable: true,
                writable: true,
              });
            }
          } catch {}
        }
        return st;
      };
      if (s.bodyStream) return watchStream(s.bodyStream);
      if (s.bodyFormData) {
        const fdInfo = s.bodyFormData;
        s.bodyStream = makeAsyncBytesStream(async () => (await serializeFormDataEntriesAsync(fdInfo.entries, fdInfo.boundary)).bytes);
        return watchStream(s.bodyStream);
      }
      if (s.bodyBlob) {
        const blob = s.bodyBlob;
        s.bodyStream = makeAsyncBytesStream(async () => new Uint8Array(await blob.arrayBuffer()));
        return watchStream(s.bodyStream);
      }
      if (s.bodyBytes) {
        s.bodyStream = makeByteStream(s.bodyBytes);
        return watchStream(s.bodyStream);
      }
      return null;
    }
    async _consumeBytes() {
      const s = getReqState(this);
      if (s.bodyStream && s.bodyStream.locked) throw new TypeError('ReadableStream is locked');
      if (s.bodyUsed || (s.bodyStream && (s.bodyStream._disturbed || s.bodyStream._homeDisturbed))) throw new TypeError('Body already used');
      s.bodyUsed = true;
      if (s.bodyStream) return drainStreamToBytes(s.bodyStream);
      if (s.bodyFormData) {
        return (await serializeFormDataEntriesAsync(s.bodyFormData.entries, s.bodyFormData.boundary)).bytes;
      }
      if (s.bodyBlob) {
        return new Uint8Array(await s.bodyBlob.arrayBuffer());
      }
      return (s.bodyBytes || new Uint8Array(0)).slice();
    }
    async arrayBuffer() {
      const b = await this._consumeBytes();
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    }
    async bytes() { return this._consumeBytes(); }
    async text() { return decodeUtf8StripBom(await this._consumeBytes()); }
    async json() { return JSON.parse(await this.text()); }
    async blob() { return new globalThis.Blob([await this.bytes()], { type: this.headers.get('content-type') || '' }); }
    async formData() { return parseFormDataBytes(await this.bytes(), this.headers.get('content-type') || ''); }
    clone() {
      const s = getReqState(this);
      if (s.bodyUsed) throw new TypeError('Request body has already been used');
      if (s.bodyStream) {
        const [b1, b2] = teeStream(s.bodyStream);
        s.bodyStream = b1;
        return new Request(s.url, {
          method: s.method,
          headers: s.headers,
          body: b2,
          signal: s.signal,
        });
      }
      const r = new Request(s.url, {
        method: s.method,
        headers: s.headers,
        body: s.bodyBytes ? s.bodyBytes.slice() : null,
        signal: s.signal,
        cache: s.cache,
        mode: s.mode,
        redirect: s.redirect,
      });
      const rs = getReqState(r);
      if (s.bodyFormData) {
        rs.bodyFormData = { entries: s.bodyFormData.entries.slice(), boundary: s.bodyFormData.boundary };
      }
      if (s.bodyBlob) {
        rs.bodyBlob = s.bodyBlob;
      }
      if (this.params && typeof this.params === 'object') {
        r.params = Object.assign({}, this.params);
      }
      if (this.cookies && globalThis.Bun && typeof globalThis.Bun.CookieMap === 'function') {
        try {
          const cm = new globalThis.Bun.CookieMap(this.headers.get('cookie') || '');
          if (typeof this.cookies.forEach === 'function') {
            this.cookies.forEach((v, k) => cm.set(k, v));
          }
          r.cookies = cm;
        } catch {}
      }
      return r;
    }
  }
  const HomeRequest = Request;
  // Always install Request so FormData, native Blob/File, and ReadableStream bodies work seamlessly
  globalThis.Request = Request;

  const responseState = new WeakMap();
  function getRespState(resp) {
    const s = responseState.get(resp);
    if (!s) throw new TypeError('Invalid Response receiver');
    return s;
  }

  class Response {
    constructor(body, init) {
      if (init !== undefined && init !== null && typeof init !== 'object') {
        throw new TypeError("Failed to construct 'Response': The provided value is not of type 'ResponseInit'.");
      }
      const opts = init || {};
      let respStatus = 200;
      if (opts.status !== undefined) {
        respStatus = Number(opts.status);
        if (!Number.isInteger(respStatus) || respStatus < 200 || respStatus > 599) {
          throw new RangeError(`The status provided (${opts.status}) is outside the range [200, 599].`);
        }
      }
      const s = {
        status: respStatus,
        statusText: opts.statusText !== undefined ? String(opts.statusText) : '',
        headers: new HeadersCtor(opts.headers),
        url: opts.url || '',
        redirected: Boolean(opts.redirected),
        type: 'default',
        bodyUsed: false,
        homeFilePath: null,
        bodyFileTemp: null,
        bodyStream: null,
        bodyBytes: null,
        bodyFormData: null,
        bodyBlob: null,
        implicitContentType: '',
      };
      responseState.set(this, s);

      if (body === null || body === undefined) {
        s.bodyBytes = new Uint8Array(0);
      } else if (typeof body === 'object' && typeof body.__homeFilePath === 'string') {
        s.homeFilePath = body.__homeFilePath;
        if (!s.headers.has('content-type') && body.type) s.headers.set('content-type', body.type);
      } else if (isFormDataObj(body)) {
        const boundary = makeFormDataBoundary();
        s.bodyFormData = { entries: snapshotFormDataEntries(body), boundary };
        if (!s.headers.has('content-type')) s.headers.set('content-type', `multipart/form-data; boundary=${boundary}`);
      } else if (
        typeof body === 'function' &&
        body.constructor &&
        (body.constructor.name === 'AsyncGeneratorFunction' || body.constructor.name === 'GeneratorFunction')
      ) {
        const gen = body();
        const iter = gen && typeof gen[Symbol.asyncIterator] === 'function'
          ? gen[Symbol.asyncIterator]()
          : (gen && typeof gen[Symbol.iterator] === 'function' ? gen[Symbol.iterator]() : null);
        if (iter) {
          s.bodyStream = new globalThis.ReadableStream({
            async pull(controller) {
              try {
                const step = await iter.next();
                if (step.done) {
                  controller.close();
                  return;
                }
                const v = step.value;
                if (v instanceof Uint8Array) controller.enqueue(v);
                else if (typeof v === 'string') controller.enqueue(encodeUtf8(v));
                else if (ArrayBuffer.isView(v)) controller.enqueue(new Uint8Array(v.buffer, v.byteOffset, v.byteLength));
                else if (v instanceof ArrayBuffer) controller.enqueue(new Uint8Array(v));
                else if (v !== null && v !== undefined) controller.enqueue(encodeUtf8(String(v)));
              } catch (err) {
                controller.error(err);
              }
            },
            async cancel() {
              if (typeof iter.return === 'function') {
                try { await iter.return(); } catch {}
              }
            },
          });
        } else {
          s.bodyBytes = encodeUtf8(String(body));
          s.implicitContentType = 'text/plain;charset=utf-8';
        }
      } else if (typeof body === 'object' && typeof body.getReader === 'function') {
        s.bodyStream = body;
      } else if (typeof body === 'object' && typeof body[Symbol.asyncIterator] === 'function') {
        const iter = body[Symbol.asyncIterator]();
        s.bodyStream = new globalThis.ReadableStream({
          async pull(controller) {
            try {
              const step = await iter.next();
              if (step.done) {
                controller.close();
                return;
              }
              const v = step.value;
              if (v instanceof Uint8Array) controller.enqueue(v);
              else if (typeof v === 'string') controller.enqueue(encodeUtf8(v));
              else if (ArrayBuffer.isView(v)) controller.enqueue(new Uint8Array(v.buffer, v.byteOffset, v.byteLength));
              else if (v instanceof ArrayBuffer) controller.enqueue(new Uint8Array(v));
              else if (v !== null && v !== undefined) controller.enqueue(encodeUtf8(String(v)));
            } catch (err) {
              controller.error(err);
            }
          },
          async cancel() {
            if (typeof iter.return === 'function') {
              try { await iter.return(); } catch {}
            }
          },
        });
      } else if (typeof body === 'string') {
        s.bodyBytes = encodeUtf8(body);
        s.implicitContentType = 'text/plain;charset=utf-8';
      } else if (body instanceof Uint8Array) {
        s.bodyBytes = body;
        s.implicitContentType = 'application/octet-stream';
      } else if (ArrayBuffer.isView(body)) {
        s.bodyBytes = new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
        s.implicitContentType = 'application/octet-stream';
      } else if (body instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && body instanceof SharedArrayBuffer)) {
        s.bodyBytes = new Uint8Array(body).slice();
        s.implicitContentType = 'application/octet-stream';
      } else if (isBlobLike(body)) {
        if (body._bytes instanceof Uint8Array) {
          s.bodyBytes = body._bytes;
        } else {
          s.bodyBlob = body;
        }
        if (!s.headers.has('content-type') && body.type) s.headers.set('content-type', body.type);
        else if (!body.type) s.implicitContentType = 'text/plain;charset=utf-8';
      } else if (typeof URLSearchParams === 'function' && body instanceof URLSearchParams) {
        s.bodyBytes = encodeUtf8(body.toString());
        if (!s.headers.has('content-type')) s.headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
      } else {
        s.bodyBytes = encodeUtf8(String(body));
        s.implicitContentType = 'text/plain;charset=utf-8';
      }
    }
    get status() { return getRespState(this).status; }
    get statusText() { return getRespState(this).statusText; }
    get headers() { return getRespState(this).headers; }
    get url() { return getRespState(this).url; }
    get redirected() { return getRespState(this).redirected; }
    get type() { return getRespState(this).type; }
    get bodyUsed() {
      const s = getRespState(this);
      if (s.bodyUsed) return true;
      if (s.bodyStream && (s.bodyStream.locked || s.bodyStream._disturbed || s.bodyStream._homeDisturbed)) {
        s.bodyUsed = true;
        return true;
      }
      return false;
    }
    get ok() { const st = getRespState(this).status; return st >= 200 && st < 300; }
    get body() {
      const s = getRespState(this);
      const watchStream = (st) => {
        if (st && typeof st === 'object' && !st.__homeBodyWatched) {
          try {
            Object.defineProperty(st, '__homeBodyWatched', { value: true, configurable: true });
            if (typeof st.getReader === 'function') {
              const origGetReader = st.getReader;
              Object.defineProperty(st, 'getReader', {
                value: function getReader() {
                  s.bodyUsed = true;
                  try { st._homeDisturbed = true; } catch {}
                  return origGetReader.apply(this, arguments);
                },
                configurable: true,
                writable: true,
              });
            }
            if (typeof st[Symbol.asyncIterator] === 'function') {
              const origAsyncIter = st[Symbol.asyncIterator];
              Object.defineProperty(st, Symbol.asyncIterator, {
                value: function() {
                  s.bodyUsed = true;
                  try { st._homeDisturbed = true; } catch {}
                  return origAsyncIter.apply(this, arguments);
                },
                configurable: true,
                writable: true,
              });
            }
          } catch {}
        }
        return st;
      };
      if (s.bodyStream) return watchStream(s.bodyStream);
      if (s.bodyFormData) {
        const fdInfo = s.bodyFormData;
        s.bodyStream = makeAsyncBytesStream(async () => (await serializeFormDataEntriesAsync(fdInfo.entries, fdInfo.boundary)).bytes);
        return watchStream(s.bodyStream);
      }
      if (s.bodyBlob) {
        const blob = s.bodyBlob;
        s.bodyStream = makeAsyncBytesStream(async () => new Uint8Array(await blob.arrayBuffer()));
        return watchStream(s.bodyStream);
      }
      if (s.bodyFileTemp) {
        s.bodyStream = makeFileBackingStream(s.bodyFileTemp, true);
        return watchStream(s.bodyStream);
      }
      if (s.homeFilePath) {
        s.bodyStream = makeFileBackingStream(s.homeFilePath, false);
        return watchStream(s.bodyStream);
      }
      if (s.bodyBytes) {
        s.bodyStream = makeByteStream(s.bodyBytes);
        return watchStream(s.bodyStream);
      }
      return null;
    }
    [Symbol.for('home.responseSyncBytes')] () {
      const s = getRespState(this);
      if (s && s.bodyBytes && !s.bodyStream && !s.bodyFormData && !s.bodyBlob && !s.bodyUsed) return s.bodyBytes;
      return null;
    }
    async _consumeBytes() {
      const s = getRespState(this);
      if (s.bodyStream && s.bodyStream.locked) throw new TypeError('ReadableStream is locked');
      if (s.bodyUsed || (s.bodyStream && (s.bodyStream._disturbed || s.bodyStream._homeDisturbed))) throw new TypeError('Body already used');
      s.bodyUsed = true;
      if (s.bodyStream) return drainStreamToBytes(s.bodyStream);
      if (s.bodyFormData) {
        return (await serializeFormDataEntriesAsync(s.bodyFormData.entries, s.bodyFormData.boundary)).bytes;
      }
      if (s.bodyBlob) {
        return new Uint8Array(await s.bodyBlob.arrayBuffer());
      }
      if (s.bodyFileTemp) {
        const fp = s.bodyFileTemp;
        s.bodyFileTemp = null;
        try {
          return readFileZeroCopy(fp);
        } finally {
          try { fs.unlinkSync(fp); } catch {}
        }
      }
      if (s.homeFilePath) return readFileZeroCopy(s.homeFilePath);
      return s.bodyBytes || new Uint8Array(0);
    }
    bytes() {
      let s;
      try { s = getRespState(this); } catch (e) { return Promise.reject(e); }
      if (!s.bodyStream && !s.bodyFormData && !s.bodyBlob && !s.bodyFileTemp && !s.homeFilePath) {
        if (s.bodyUsed) return Promise.reject(new TypeError('Body already used'));
        s.bodyUsed = true;
        return Promise.resolve(s.bodyBytes || new Uint8Array(0));
      }
      return this._consumeBytes();
    }
    arrayBuffer() {
      let s;
      try { s = getRespState(this); } catch (e) { return Promise.reject(e); }
      if (!s.bodyStream && !s.bodyFormData && !s.bodyBlob && !s.bodyFileTemp && !s.homeFilePath) {
        if (s.bodyUsed) return Promise.reject(new TypeError('Body already used'));
        s.bodyUsed = true;
        const b = s.bodyBytes || new Uint8Array(0);
        return Promise.resolve(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
      }
      return this._consumeBytes().then((b) => b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
    }
    text() {
      let s;
      try { s = getRespState(this); } catch (e) { return Promise.reject(e); }
      if (!s.bodyStream && !s.bodyFormData && !s.bodyBlob && !s.bodyFileTemp && !s.homeFilePath) {
        if (s.bodyUsed) return Promise.reject(new TypeError('Body already used'));
        s.bodyUsed = true;
        return Promise.resolve(decodeUtf8StripBom(s.bodyBytes || new Uint8Array(0)));
      }
      return this._consumeBytes().then((b) => decodeUtf8StripBom(b));
    }
    async json() { return JSON.parse(await this.text()); }
    async blob() {
      const s = getRespState(this);
      const b = await this._consumeBytes();
      return new globalThis.Blob([b], { type: s.headers.get('content-type') || s.implicitContentType || '' });
    }
    async formData() { return parseFormDataBytes(await this.bytes(), this.headers.get('content-type') || ''); }
    clone() {
      const s = getRespState(this);
      if (s.bodyUsed) throw new TypeError('Response body has already been used');
      let clonedBody = s.bodyBytes ? s.bodyBytes.slice() : null;
      if (s.bodyStream) {
        const [b1, b2] = teeStream(s.bodyStream);
        s.bodyStream = b1;
        clonedBody = b2;
      }
      const r = new Response(clonedBody, {
        status: s.status,
        statusText: s.statusText,
        headers: s.headers,
        url: s.url,
        redirected: s.redirected,
      });
      const rs = getRespState(r);
      rs.homeFilePath = s.homeFilePath;
      rs.implicitContentType = s.implicitContentType;
      if (s.bodyFormData) {
        rs.bodyBytes = null;
        rs.bodyFormData = { entries: s.bodyFormData.entries.slice(), boundary: s.bodyFormData.boundary };
      }
      if (s.bodyBlob) {
        rs.bodyBytes = null;
        rs.bodyBlob = s.bodyBlob;
      }
      return r;
    }
    static json(data, init) {
      const opts = Object.assign({}, init);
      const h = new HeadersCtor(opts.headers);
      if (!h.has('content-type')) h.set('content-type', 'application/json; charset=utf-8');
      opts.headers = h;
      return new Response(JSON.stringify(data), opts);
    }
    static redirect(url, status) {
      let code = 302;
      let extraHeaders;
      if (status !== undefined && status !== null) {
        if (typeof status === 'object') {
          if (status.status !== undefined) code = Number(status.status);
          extraHeaders = status.headers;
        } else if (typeof status === 'number') {
          code = status;
        } else {
          const parsed = Number(status);
          if (!Number.isNaN(parsed)) code = parsed;
        }
      }
      if (code !== 301 && code !== 302 && code !== 303 && code !== 307 && code !== 308) {
        throw new RangeError(`Invalid redirect status code: ${code}`);
      }
      const h = new HeadersCtor(extraHeaders);
      h.set('location', String(url));
      return new Response(null, { status: code, headers: h });
    }
    static error() {
      const r = new Response(null);
      const s = getRespState(r);
      s.status = 0;
      s.type = 'error';
      return r;
    }
  }
  const HomeResponse = Response;
  // Always install Response so Bun.file() and ReadableStream bodies work seamlessly
  globalThis.Response = Response;


  return {
    HomeRequest, HomeResponse, getReqState, getRespState,
    requestState, responseState, isFormDataObj, isBlobLike, drainStreamToBytes, serializeFormDataAsync, serializeFormDataEntriesAsync,
  };
};

globalThis.__home_tool_init_app_bunfile = function(deps) {
  const {
    BufferCtor, bunApi, concatUint8, decodeUtf8, fdWriteFrom, fs,
    makeFileBackingStream, mimeForPath, pathMod, readFileZeroCopy, serve,
    toUint8, urlBuilt, writeFileZeroCopy,
  } = deps;
    function normalizeBunFilePath(target) {
      if (typeof target === 'string') return target;
      if (target && typeof target === 'object') {
        if (typeof target.__homeFilePath === 'string') return target.__homeFilePath;
        if ((typeof URL === 'function' && target instanceof URL) ||
            (typeof target.href === 'string' && typeof target.protocol === 'string' && typeof target.pathname === 'string')) {
          if (target.protocol !== 'file:') {
            throw new TypeError('URL must be a non-empty "file:" path');
          }
          if (urlBuilt && typeof urlBuilt.fileURLToPath === 'function') {
            return urlBuilt.fileURLToPath(target);
          }
          return decodeURIComponent(target.pathname);
        }
        if (ArrayBuffer.isView(target)) {
          return decodeUtf8(new Uint8Array(target.buffer, target.byteOffset, target.byteLength));
        }
        if (target instanceof ArrayBuffer) {
          return decodeUtf8(new Uint8Array(target));
        }
      }
      return String(target);
    }

    // Full app-runtime Bun.file(path): zero-copy, unlimited size, Blob subclass tagged for Bun.serve streaming
    const bunFileState = new WeakMap();
    function BunFile(filePath, mime, start, end) {
      bunFileState.set(this, {
        path: filePath,
        type: mime,
        start: start === undefined ? null : start,
        end: end === undefined ? null : end,
      });
    }
    if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
      Object.setPrototypeOf(BunFile.prototype, globalThis.Blob.prototype);
    }
    function sliceBoundsFor(s, totalSize) {
      if (s.start === null && s.end === null) return [0, totalSize];
      let lo = s.start === null ? 0 : s.start;
      let hi = s.end === null ? totalSize : s.end;
      if (lo < 0) lo = Math.max(totalSize + lo, 0);
      else if (lo > totalSize) lo = totalSize;
      if (hi < 0) hi = Math.max(totalSize + hi, 0);
      else if (hi > totalSize) hi = totalSize;
      if (hi < lo) hi = lo;
      return [lo, hi];
    }
    Object.defineProperties(BunFile.prototype, {
      __homeFilePath: {
        get() { const s = bunFileState.get(this); return s && s.start === null && s.end === null ? s.path : undefined; },
        enumerable: false,
        configurable: true,
      },
      name: {
        get() { const s = bunFileState.get(this); return s ? s.path : ''; },
        enumerable: true,
        configurable: true,
      },
      type: {
        get() { const s = bunFileState.get(this); return s ? s.type : ''; },
        set(v) { const s = bunFileState.get(this); if (s) s.type = String(v); },
        enumerable: true,
        configurable: true,
      },
      size: {
        get() {
          const s = bunFileState.get(this);
          if (!s) return 0;
          try {
            const total = fs.statSync(s.path).size;
            const [lo, hi] = sliceBoundsFor(s, total);
            return hi - lo;
          } catch { return 0; }
        },
        enumerable: true,
        configurable: true,
      },
      lastModified: {
        get() {
          const s = bunFileState.get(this);
          if (!s) return 0;
          try { return Math.trunc(fs.statSync(s.path).mtimeMs); } catch { return 0; }
        },
        enumerable: true,
        configurable: true,
      },
    });
    function getBunFileState(file) {
      const s = bunFileState.get(file);
      if (!s) throw new TypeError('Invalid BunFile receiver');
      return s;
    }
    function readBunFileSlice(file) {
      const s = getBunFileState(file);
      const b = readFileZeroCopy(s.path);
      if (s.start === null && s.end === null) return b;
      const [lo, hi] = sliceBoundsFor(s, b.byteLength);
      return b.subarray(lo, hi);
    }
    function readBunFileText(file) {
      const s = decodeUtf8(readBunFileSlice(file));
      return s.charCodeAt(0) === 0xfeff ? s.slice(1) : s;
    }
    BunFile.prototype.exists = async function exists() {
      const s = getBunFileState(this);
      try { return fs.statSync(s.path).isFile(); } catch { return false; }
    };
    BunFile.prototype.bytes = async function bytes() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      const b = readBunFileSlice(this);
      return new Uint8Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
    };
    BunFile.prototype.arrayBuffer = async function arrayBuffer() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      const b = readBunFileSlice(this);
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
    };
    BunFile.prototype.text = async function text() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      return readBunFileText(this);
    };
    BunFile.prototype.json = async function json() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      return JSON.parse(readBunFileText(this));
    };
    BunFile.prototype.slice = function slice(start, end, contentType) {
      const s = getBunFileState(this);
      const baseStart = s.start === null ? 0 : s.start;
      const nextStart = start === undefined || start === null ? s.start : (s.start === null ? Number(start) : baseStart + Number(start));
      const nextEnd = end === undefined || end === null ? s.end : (s.start === null ? Number(end) : baseStart + Number(end));
      const nextType = contentType !== undefined ? String(contentType) : s.type;
      return new BunFile(s.path, nextType, nextStart, nextEnd);
    };
    BunFile.prototype.delete = async function deleteFile() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      fs.unlinkSync(s.path);
    };
    BunFile.prototype.unlink = BunFile.prototype.delete;
    BunFile.prototype.write = function writeFile(data) {
      const s = getBunFileState(this);
      const p = bunApi.write(this, data);
      s.pendingWrite = p;
      p.then(
        () => { if (s.pendingWrite === p) s.pendingWrite = null; },
        () => { if (s.pendingWrite === p) s.pendingWrite = null; },
      );
      return p;
    };
    BunFile.prototype.stat = async function statFile() {
      const s = getBunFileState(this);
      if (s.pendingWrite) await s.pendingWrite;
      return fs.statSync(s.path);
    };
    BunFile.prototype.writer = function fileWriter() {
      const s = getBunFileState(this);
      const chunks = [];
      let hasFlushed = false;
      let ended = false;
      const flushSync = () => {
        const total = chunks.reduce((acc, b) => acc + b.byteLength, 0);
        if (chunks.length > 0 || (!hasFlushed && !ended)) {
          const out = chunks.length > 0 ? concatUint8(chunks) : new Uint8Array(0);
          const buf = BufferCtor.from(out.buffer, out.byteOffset, out.byteLength);
          if (hasFlushed) fs.appendFileSync(s.path, buf);
          else fs.writeFileSync(s.path, buf);
          hasFlushed = true;
          chunks.length = 0;
        }
        return total;
      };
      return {
        write(chunk) {
          if (chunk === undefined || chunk === null) return 0;
          const b = toUint8(chunk);
          chunks.push(b);
          return b.byteLength;
        },
        flush() { return flushSync(); },
        end() {
          const n = flushSync();
          ended = true;
          return Promise.resolve(n);
        },
        ref() {},
        unref() {},
      };
    };
    if (typeof globalThis.Blob === 'function' && globalThis.Blob.prototype) {
      const readOnlyErr = () => new Error('Cannot write to a Blob backed by bytes, which are always read-only');
      if (typeof globalThis.Blob.prototype.write !== 'function') {
        globalThis.Blob.prototype.write = function write() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.unlink !== 'function') {
        globalThis.Blob.prototype.unlink = function unlink() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.delete !== 'function') {
        globalThis.Blob.prototype.delete = function deleteBlob() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.writer !== 'function') {
        globalThis.Blob.prototype.writer = function writer() { throw readOnlyErr(); };
      }
      if (typeof globalThis.Blob.prototype.stat !== 'function') {
        globalThis.Blob.prototype.stat = async function stat() { return undefined; };
      }
      if (typeof globalThis.Blob.prototype.json !== 'function') {
        globalThis.Blob.prototype.json = async function json() {
          return JSON.parse(await this.text());
        };
      }
      if (typeof globalThis.Blob.prototype.formData !== 'function') {
        globalThis.Blob.prototype.formData = async function formData() {
          const ab = await this.arrayBuffer();
          return parseFormDataBytes(new Uint8Array(ab), this.type || 'application/x-www-form-urlencoded');
        };
      }
    }
    BunFile.prototype.stream = function stream() {
      return makeFileBackingStream(getBunFileState(this).path, false);
    };
    const _bunFile = function bunFile(targetPath) {
      const p = normalizeBunFilePath(targetPath);
      return new BunFile(p, mimeForPath(p));
    };

    const _bunWrite = async function bunWrite(dest, data, options) {
      let bytes;
      if (data && typeof data === 'object' && typeof data.__homeFilePath === 'string') {
        bytes = readFileZeroCopy(data.__homeFilePath);
      } else if (data && typeof data === 'object' && typeof data.bytes === 'function') {
        bytes = await data.bytes();
      } else {
        bytes = toUint8(data);
      }
      if (dest === bunApi.stdout || dest === process.stdout) {
        return fdWriteFrom(1, bytes, 0, bytes.byteLength);
      }
      if (dest === bunApi.stderr || dest === process.stderr) {
        return fdWriteFrom(2, bytes, 0, bytes.byteLength);
      }
      if (typeof dest === 'number') {
        return fdWriteFrom(dest, bytes, 0, bytes.byteLength);
      }
      const p = normalizeBunFilePath(dest);
      const createPath = !options || typeof options !== 'object' || options.createPath !== false;
      const modeOpt = options && typeof options === 'object' && typeof options.mode === 'number' ? options.mode : undefined;
      let written;
      try {
        written = writeFileZeroCopy(p, bytes, false);
      } catch (err) {
        if (!createPath) throw err;
        if (pathMod) {
          try { fs.mkdirSync(pathMod.dirname(p), { recursive: true }); } catch {}
        }
        written = writeFileZeroCopy(p, bytes, false);
      }
      if (modeOpt !== undefined && fs && typeof fs.chmodSync === 'function') {
        try { fs.chmodSync(p, modeOpt); } catch {}
      }
      return written;
    };


  return { bunFile: _bunFile, bunWrite: _bunWrite };
};

globalThis.__home_tool_init_test_fallbacks = function(deps) {
  const { builtins, win32Path, posixPath, eventsApi } = deps;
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

};

globalThis.__home_tool_init_http_fallback = function(deps) {
  const { builtins, httpMod, bunApi, bufferApi, EventEmitterCls, rawHttpApi } = deps;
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

};

globalThis.__home_tool_init_app_headers = function(_savedOrigHeaders) {
  class HomeHeaders {
    constructor(init) {
      this._map = new Map();
      this._caseMap = new Map();
      this._cookies = [];
      if (!init) return;
      if (init instanceof HomeHeaders) {
        init._wirePairs().forEach(([k, v]) => this.append(k, v));
      } else if (typeof init._wirePairs === 'function') {
        init._wirePairs().forEach(([k, v]) => this.append(k, v));
      } else if (typeof init.forEach === 'function' && typeof init.get === 'function') {
        init.forEach((v, k) => this.append(k, v));
      } else if (Array.isArray(init)) {
        for (let i = 0; i < init.length; i++) {
          if (Array.isArray(init[i]) && init[i].length >= 2) this.append(init[i][0], init[i][1]);
        }
      } else if (typeof init === 'object') {
        const keys = Object.keys(init);
        for (let i = 0; i < keys.length; i++) this.append(keys[i], init[keys[i]]);
      }
    }
    append(name, value) {
      const rawName = String(name);
      const k = rawName.toLowerCase();
      const v = String(value);
      if (k === 'set-cookie') { this._cookies.push(v); return; }
      if (!this._caseMap.has(k)) this._caseMap.set(k, rawName);
      const ex = this._map.get(k);
      const sep = k === 'cookie' ? '; ' : ', ';
      this._map.set(k, ex === undefined ? v : ex + sep + v);
    }
    set(name, value) {
      const rawName = String(name);
      const k = rawName.toLowerCase();
      const v = String(value);
      if (k === 'set-cookie') { this._cookies = [v]; return; }
      this._caseMap.set(k, rawName);
      this._map.set(k, v);
    }
    get(name) {
      const k = String(name).toLowerCase();
      if (k === 'set-cookie') return this._cookies.length ? this._cookies.join(', ') : null;
      const v = this._map.get(k);
      return v === undefined ? null : v;
    }
    has(name) {
      const k = String(name).toLowerCase();
      return k === 'set-cookie' ? this._cookies.length > 0 : this._map.has(k);
    }
    delete(name) {
      const k = String(name).toLowerCase();
      if (k === 'set-cookie') { this._cookies = []; return; }
      this._map.delete(k);
      this._caseMap.delete(k);
    }
    _wirePairs() {
      const out = [];
      this._map.forEach((v, k) => out.push([this._caseMap.get(k) || k, v]));
      for (let i = 0; i < this._cookies.length; i++) out.push(['Set-Cookie', this._cookies[i]]);
      return out;
    }
    getSetCookie() { return this._cookies.slice(); }
    getAll(name) {
      if (String(name).toLowerCase() === 'set-cookie') return this.getSetCookie();
      const v = this.get(name);
      return v === null ? [] : [v];
    }
    _pairs() {
      const out = [];
      this._map.forEach((v, k) => out.push([k, v]));
      for (let i = 0; i < this._cookies.length; i++) out.push(['set-cookie', this._cookies[i]]);
      return out;
    }
    forEach(cb, thisArg) {
      const pairs = this._pairs();
      for (let i = 0; i < pairs.length; i++) cb.call(thisArg, pairs[i][1], pairs[i][0], this);
    }
    entries() { return this._pairs()[Symbol.iterator](); }
    keys() { return this._pairs().map(p => p[0])[Symbol.iterator](); }
    values() { return this._pairs().map(p => p[1])[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
    toJSON() {
      const out = {};
      this._map.forEach((v, k) => { out[k] = v; });
      if (this._cookies.length > 0) out['set-cookie'] = this._cookies.slice();
      return out;
    }
  }
  if (typeof _savedOrigHeaders !== 'function') {
    globalThis.Headers = HomeHeaders;
  } else if (_savedOrigHeaders.prototype && typeof _savedOrigHeaders.prototype.append === 'function' && !_savedOrigHeaders.prototype.__homeCookieAppendWrapped) {
    const OrigHeaders = _savedOrigHeaders;
    const checkHdrRecv = (self) => {
      if (!self || !(self instanceof OrigHeaders)) {
        throw new TypeError('Illegal invocation');
      }
    };
    const origAppend = OrigHeaders.prototype.append;
    const origSet = OrigHeaders.prototype.set;
    const origGet = OrigHeaders.prototype.get;
    const origHas = OrigHeaders.prototype.has;
    const origDelete = OrigHeaders.prototype.delete;
    const origForEach = OrigHeaders.prototype.forEach;
    const headerWireCase = new WeakMap();
    const recordWireCase = (inst, name, overwrite) => {
      if (!inst || typeof inst !== 'object') return;
      const raw = String(name);
      const lk = raw.toLowerCase();
      let cm = headerWireCase.get(inst);
      if (!cm) { cm = new Map(); headerWireCase.set(inst, cm); }
      if (overwrite || !cm.has(lk)) cm.set(lk, raw);
    };
    const recordWireCaseFromInit = (inst, init) => {
      if (!init || typeof init !== 'object') return;
      const srcMap = headerWireCase.get(init);
      if (srcMap) {
        let cm = headerWireCase.get(inst);
        if (!cm) { cm = new Map(); headerWireCase.set(inst, cm); }
        srcMap.forEach((origName, lk) => cm.set(lk, origName));
        return;
      }
      if (Array.isArray(init)) {
        for (let i = 0; i < init.length; i++) {
          if (Array.isArray(init[i]) && init[i].length >= 2) recordWireCase(inst, init[i][0], false);
        }
      } else if (typeof init._wirePairs === 'function') {
        const ps = init._wirePairs();
        for (let i = 0; i < ps.length; i++) recordWireCase(inst, ps[i][0], false);
      } else if (typeof init[Symbol.iterator] !== 'function') {
        const keys = Object.keys(init);
        for (let i = 0; i < keys.length; i++) recordWireCase(inst, keys[i], false);
      }
    };
    const isValidHeaderToken = (s) => /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(s);
    const reformatHeaderErr = (err, name, value) => {
      const m = err && typeof err.message === 'string' ? err.message : '';
      const nameStr = String(name);
      if (m.includes('Invalid header name') || m.includes('invalid header name')) {
        throw new TypeError(`Invalid header name: '${nameStr}'`);
      }
      if (m.includes('Invalid header value') || m.includes('invalid header value')) {
        throw new TypeError(`Header '${nameStr}' has invalid value: '${String(value)}'`);
      }
      if (m.includes('ByteString')) {
        if (!isValidHeaderToken(nameStr)) {
          throw new TypeError(`Invalid header name: '${nameStr}'`);
        }
        throw new TypeError(`Header '${nameStr}' has invalid value: '${String(value)}'`);
      }
      throw err;
    };
    OrigHeaders.prototype.append = function append(name, value) {
      checkHdrRecv(this);
      if (arguments.length < 2) throw new TypeError("Failed to execute 'append' on 'Headers': 2 arguments required");
      if (String(name).toLowerCase() === 'cookie' && this.has('cookie')) {
        try {
          origSet.call(this, 'cookie', origGet.call(this, 'cookie') + '; ' + String(value));
          recordWireCase(this, name, false);
        } catch (e) { reformatHeaderErr(e, name, value); }
        return;
      }
      try {
        const res = origAppend.call(this, name, value);
        recordWireCase(this, name, false);
        return res;
      } catch (e) { reformatHeaderErr(e, name, value); }
    };
    OrigHeaders.prototype.set = function set(name, value) {
      checkHdrRecv(this);
      if (arguments.length < 2) throw new TypeError("Failed to execute 'set' on 'Headers': 2 arguments required");
      try {
        const res = origSet.call(this, name, value);
        recordWireCase(this, name, true);
        return res;
      } catch (e) { reformatHeaderErr(e, name, value); }
    };
    OrigHeaders.prototype.get = function get(name) {
      checkHdrRecv(this);
      if (arguments.length < 1) throw new TypeError("Failed to execute 'get' on 'Headers': 1 argument required");
      return origGet.call(this, name);
    };
    OrigHeaders.prototype.has = function has(name) {
      checkHdrRecv(this);
      if (arguments.length < 1) throw new TypeError("Failed to execute 'has' on 'Headers': 1 argument required");
      return origHas.call(this, name);
    };
    OrigHeaders.prototype.delete = function _delete(name) {
      checkHdrRecv(this);
      if (arguments.length < 1) throw new TypeError("Failed to execute 'delete' on 'Headers': 1 argument required");
      const cm = headerWireCase.get(this);
      if (cm) cm.delete(String(name).toLowerCase());
      return origDelete.call(this, name);
    };
    Object.defineProperty(OrigHeaders.prototype, '_wirePairs', {
      value: function _wirePairs() {
        const cm = headerWireCase.get(this);
        const out = [];
        origForEach.call(this, (v, k) => {
          const lk = String(k).toLowerCase();
          out.push([(cm && cm.get(lk)) || k, v]);
        });
        return out;
      },
      writable: true,
      enumerable: false,
      configurable: true,
    });
    const origEntriesFn = OrigHeaders.prototype.entries;
    const snapshotEntries = (self) => {
      if (typeof self._allEntries === 'function') return self._allEntries();
      if (typeof origEntriesFn === 'function') return Array.from(origEntriesFn.call(self));
      const out = [];
      origForEach.call(self, (v, k) => out.push([k, v]));
      out.sort((a, b) => (a[0] < b[0] ? -1 : (a[0] > b[0] ? 1 : 0)));
      return out;
    };
    const hdrIterState = new WeakMap();
    const HeadersIteratorPrototype = Object.create(Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]())));
    Object.defineProperty(HeadersIteratorPrototype, Symbol.toStringTag, { value: 'Headers Iterator', configurable: true });
    HeadersIteratorPrototype.next = function next() {
      const st = hdrIterState.get(this);
      if (!st) throw new TypeError('Illegal invocation');
      const es = snapshotEntries(st.self);
      if (st.idx >= es.length) return { value: undefined, done: true };
      const pair = es[st.idx++];
      return { value: st.kind === 0 ? pair[0] : (st.kind === 1 ? pair[1] : pair), done: false };
    };
    HeadersIteratorPrototype[Symbol.iterator] = function() { return this; };
    const makeLiveIter = (self, kind) => {
      checkHdrRecv(self);
      const iter = Object.create(HeadersIteratorPrototype);
      hdrIterState.set(iter, { self, kind, idx: 0 });
      return iter;
    };
    OrigHeaders.prototype.keys = function keys() { return makeLiveIter(this, 0); };
    OrigHeaders.prototype.values = function values() { return makeLiveIter(this, 1); };
    OrigHeaders.prototype.entries = function entries() { return makeLiveIter(this, 2); };
    OrigHeaders.prototype[Symbol.iterator] = OrigHeaders.prototype.entries;
    OrigHeaders.prototype.forEach = function forEach(cb, thisArg) {
      checkHdrRecv(this);
      if (typeof cb !== 'function') throw new TypeError("Failed to execute 'forEach' on 'Headers': parameter 1 is not of type 'Function'");
      return origForEach.call(this, cb, thisArg);
    };

    Object.defineProperty(OrigHeaders.prototype, '__homeCookieAppendWrapped', { value: true, configurable: true });
    if (typeof OrigHeaders.prototype.toJSON !== 'function') {
      Object.defineProperty(OrigHeaders.prototype, 'toJSON', {
        value: function toJSON() {
          const out = {};
          this.forEach((v, k) => {
            const lk = String(k).toLowerCase();
            if (lk === 'set-cookie') return;
            out[lk] = v;
          });
          if (typeof this.getSetCookie === 'function') {
            const sc = this.getSetCookie();
            if (sc && sc.length > 0) out['set-cookie'] = sc;
          }
          return out;
        },
        writable: true,
        enumerable: false,
        configurable: true,
      });
    }
    if (typeof OrigHeaders.prototype.getAll !== 'function') {
      Object.defineProperty(OrigHeaders.prototype, 'getAll', {
        value: function getAll(name) {
          if (String(name).toLowerCase() === 'set-cookie') {
            return typeof this.getSetCookie === 'function' ? this.getSetCookie() : [];
          }
          const v = this.get(name);
          return v === null ? [] : [v];
        },
        writable: true,
        enumerable: false,
        configurable: true,
      });
    }
    const WrappedHeaders = function Headers(init) {
      if (!new.target) throw new TypeError("Class constructor Headers cannot be invoked without 'new'");
      if (init !== undefined && init !== null && typeof init === 'object') {
        if (init instanceof OrigHeaders) {
          const inst = new OrigHeaders(init);
          recordWireCaseFromInit(inst, init);
          if (new.target !== WrappedHeaders && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
            Object.setPrototypeOf(inst, new.target.prototype);
          }
          return inst;
        }
        const iterMethod = init[Symbol.iterator];
        if (iterMethod !== undefined || Object.prototype.hasOwnProperty.call(init, Symbol.iterator)) {
          if (typeof iterMethod !== 'function') {
            throw new TypeError('Headers init object has non-callable Symbol.iterator');
          }
          const inst = new OrigHeaders();
          const iter = iterMethod.call(init);
          if (!iter || typeof iter.next !== 'function') {
            throw new TypeError('Headers init iterator is not an object');
          }
          while (true) {
            const step = iter.next();
            if (step.done) break;
            const pair = step.value;
            if (!pair || typeof pair !== 'object') {
              throw new TypeError('Headers init sequence item must be a [name, value] pair');
            }
            const arr = Array.isArray(pair) ? pair : Array.from(pair);
            if (arr.length !== 2) {
              throw new TypeError('Headers init sequence item must have length 2');
            }
            inst.append(arr[0], arr[1]);
          }
          if (new.target !== WrappedHeaders && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
            Object.setPrototypeOf(inst, new.target.prototype);
          }
          return inst;
        }
        const inst = new OrigHeaders();
        const keys = Object.keys(init);
        for (let i = 0; i < keys.length; i++) {
          inst.append(keys[i], init[keys[i]]);
        }
        if (new.target !== WrappedHeaders && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
          Object.setPrototypeOf(inst, new.target.prototype);
        }
        return inst;
      }
      let inst;
      try {
        inst = init === undefined ? new OrigHeaders() : new OrigHeaders(init);
      } catch (e) {
        if (init && typeof init === 'object' && !(init instanceof OrigHeaders)) {
          inst = new OrigHeaders();
          if (typeof init[Symbol.iterator] === 'function') {
            for (const pair of init) {
              if (!pair || typeof pair !== 'object') throw e;
              const arr = Array.from(pair);
              if (arr.length !== 2) throw e;
              inst.append(arr[0], arr[1]);
            }
          } else {
            for (const [k, v] of Object.entries(init)) {
              inst.append(k, v);
            }
          }
        } else {
          throw e;
        }
      }
      if (new.target !== WrappedHeaders && new.target.prototype && Object.getPrototypeOf(inst) !== new.target.prototype) {
        Object.setPrototypeOf(inst, new.target.prototype);
      }
      return inst;
    };
    WrappedHeaders.prototype = OrigHeaders.prototype;
    Object.defineProperty(WrappedHeaders.prototype, 'constructor', { value: WrappedHeaders, writable: true, enumerable: false, configurable: true });
    Object.setPrototypeOf(WrappedHeaders, OrigHeaders);
    globalThis.Headers = WrappedHeaders;
  }
  if (typeof globalThis.Headers !== 'function' && _savedOrigHeaders) globalThis.Headers = _savedOrigHeaders;
  const HeadersCtor = globalThis.Headers;


  return HeadersCtor;
};

globalThis.__home_tool_init_app_file_stream = function(deps) {
  const { fs, fsReadInto, makeReadError, pipeThroughStream, toUint8 } = deps;
  function makeFileBackingStream(filePath, deleteOnFinish) {
    let offset = 0;
    let done = false;
    let failure = null;
    const chunkSize = 64 * 1024;
    function cleanup() {
      if (deleteOnFinish && filePath) {
        deleteOnFinish = false;
        try { fs.unlinkSync(filePath); } catch {}
      }
    }
    const stream = {
      locked: false,
      getReader() {
        stream.locked = true;
        return {
          async read() {
            if (failure !== null) throw failure;
            if (done) return { done: true, value: undefined };
            const buf = new Uint8Array(chunkSize);
            const n = fsReadInto(filePath, offset, buf, 0, chunkSize);
            // The native read reports a failure as an errno name. Without this
            // a missing file streamed empty chunks forever.
            if (typeof n === 'string' || n < 0) {
              failure = makeReadError(n, filePath);
              cleanup();
              throw failure;
            }
            if (n === 0) {
              done = true;
              cleanup();
              return { done: true, value: undefined };
            }
            offset += n;
            return { done: false, value: n === chunkSize ? buf : buf.subarray(0, n) };
          },
          async cancel() { done = true; cleanup(); },
          releaseLock() { stream.locked = false; },
        };
      },
      async cancel() { done = true; cleanup(); },
      pipeThrough(transform) { return pipeThroughStream(stream, transform); },
      [Symbol.asyncIterator]() {
        const reader = stream.getReader();
        return { next: () => reader.read() };
      },
    };
    return stream;
  }

  if (typeof globalThis.ReadableStream !== 'function') {
    class HomeReadableStream {
      constructor(underlyingSource) {
        this._chunks = [];
        this._waiters = [];
        this._closed = false;
        this._error = null;
        this.locked = false;
        const self = this;
        const controller = {
          enqueue(chunk) {
            if (self._closed || self._error) return;
            const bytes = toUint8(chunk);
            if (self._waiters.length > 0) {
              self._waiters.shift().resolve({ done: false, value: bytes });
            } else {
              self._chunks.push(bytes);
            }
          },
          close() {
            if (self._closed) return;
            self._closed = true;
            while (self._waiters.length > 0) self._waiters.shift().resolve({ done: true, value: undefined });
          },
          error(err) {
            self._error = err;
            self._closed = true;
            while (self._waiters.length > 0) self._waiters.shift().reject(err);
          },
        };
        this._source = underlyingSource || {};
        if (typeof this._source.start === 'function') {
          try {
            const p = this._source.start(controller);
            if (p && typeof p.catch === 'function') p.catch(e => controller.error(e));
          } catch (e) { controller.error(e); }
        }
        this._controller = controller;
      }
      getReader() {
        this.locked = true;
        const self = this;
        return {
          read() {
            if (self._chunks.length > 0) return Promise.resolve({ done: false, value: self._chunks.shift() });
            if (self._error) return Promise.reject(self._error);
            if (self._closed) return Promise.resolve({ done: true, value: undefined });
            if (typeof self._source.pull === 'function') {
              try {
                const p = self._source.pull(self._controller);
                if (p && typeof p.catch === 'function') p.catch(e => self._controller.error(e));
              } catch (e) { self._controller.error(e); }
              if (self._chunks.length > 0) return Promise.resolve({ done: false, value: self._chunks.shift() });
              if (self._error) return Promise.reject(self._error);
              if (self._closed) return Promise.resolve({ done: true, value: undefined });
            }
            return new Promise((resolve, reject) => self._waiters.push({ resolve, reject }));
          },
          async cancel(reason) {
            self._closed = true;
            if (typeof self._source.cancel === 'function') await self._source.cancel(reason);
          },
          releaseLock() { self.locked = false; },
        };
      }
      [Symbol.asyncIterator]() {
        const reader = this.getReader();
        return { next: () => reader.read() };
      }
      pipeThrough(transform) {
        if (!transform || !transform.writable || !transform.readable) {
          throw new TypeError('pipeThrough requires a TransformStream-like object');
        }
        const reader = this.getReader();
        const writer = transform.writable.getWriter();
        (async () => {
          try {
            while (true) {
              const step = await reader.read();
              if (step.done) break;
              await writer.write(step.value);
            }
            await writer.close();
          } catch (err) {
            if (typeof writer.abort === 'function') await writer.abort(err);
          }
        })();
        return transform.readable;
      }
    }
    globalThis.ReadableStream = HomeReadableStream;
  }
  if (typeof globalThis.ReadableStream === 'function' && typeof globalThis.ReadableStream.prototype.pipeThrough !== 'function') {
    globalThis.ReadableStream.prototype.pipeThrough = function pipeThrough(transform) {
      return pipeThroughStream(this, transform);
    };
  }
  if (typeof globalThis.ReadableStream === 'function' && globalThis.ReadableStream.prototype) {
    const rsProto = globalThis.ReadableStream.prototype;
    if (typeof rsProto.values !== 'function') {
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
    }
    if (typeof rsProto[Symbol.asyncIterator] !== 'function') {
      rsProto[Symbol.asyncIterator] = rsProto.values;
    }
  }

  if (typeof globalThis.File !== 'function' && typeof globalThis.Blob === 'function') {
    class HomeFile extends globalThis.Blob {
      constructor(parts, name, opts) {
        super(parts, opts);
        this.name = String(name ?? '');
        this.lastModified = opts && opts.lastModified !== undefined ? Number(opts.lastModified) : Date.now();
      }
    }
    globalThis.File = HomeFile;
  }


  return makeFileBackingStream;
};

globalThis.__home_tool_init_app_slim_shims = function(deps) {
  const { builtins, BufferCtor, bunApi, EventEmitter, eventsMod } = deps;
    const ensureBuiltin = (name, mod) => {
      if (!Object.getOwnPropertyDescriptor(builtins, 'node:' + name) && !Object.getOwnPropertyDescriptor(builtins, name)) {
        builtins['node:' + name] = builtins[name] = mod;
      }
    };
    ensureBuiltin('http2', {
      constants: {},
      connect() { throw new Error('node:http2 is not supported in slim home-app runtime'); },
      createServer() { throw new Error('node:http2 is not supported in slim home-app runtime'); },
    });
    ensureBuiltin('dgram', {
      createSocket() { throw new Error('node:dgram is not supported in slim home-app runtime'); },
    });
    ensureBuiltin('cluster', { isPrimary: true, isMaster: true, isWorker: false, workers: {} });
    ensureBuiltin('buffer', { Buffer: BufferCtor, default: { Buffer: BufferCtor } });
    ensureBuiltin('tty', { isatty: () => false, ReadStream: class {}, WriteStream: class {} });
    ensureBuiltin('readline', (() => {
      const rl = {
        createInterface: () => ({ question: (_q, cb) => cb && cb(''), close() {}, on() { return this; }, once() { return this; } }),
        emitKeypressEvents() {},
        cursorTo() {},
        clearLine() {},
        moveCursor() {},
        clearScreenDown() {},
      };
      return { ...rl, default: rl };
    })());
    if (eventsMod && eventsMod.EventEmitter) {
      class Stream extends eventsMod.EventEmitter {}
      ensureBuiltin('stream', { Stream, Readable: Stream, Writable: Stream, Duplex: Stream, Transform: Stream, PassThrough: Stream, default: Stream });
    }
    ensureBuiltin('stream/promises', { finished: async () => {}, pipeline: async () => {} });
    ensureBuiltin('perf_hooks', { performance: globalThis.performance, default: { performance: globalThis.performance } });
    ensureBuiltin('worker_threads', {
      isMainThread: true,
      parentPort: null,
      workerData: null,
      threadId: 0,
      Worker: class { constructor() { throw new Error('node:worker_threads is not supported in slim home-app runtime'); } },
    });
    ensureBuiltin('diagnostics_channel', (() => {
      const ch = { subscribe() {}, unsubscribe() {}, publish() {}, hasSubscribers: false };
      return {
        channel: () => ch,
        tracingChannel: () => ({
          subscribe() {},
          unsubscribe() {},
          traceSync: (fn, _c, t, ...a) => fn.apply(t, a),
          tracePromise: (fn, _c, t, ...a) => fn.apply(t, a),
        }),
        default: { channel: () => ch },
      };
    })());
    ensureBuiltin('v8', {
      serialize: (v) => BufferCtor.from(JSON.stringify(v)),
      deserialize: (b) => JSON.parse(BufferCtor.from(b).toString('utf8')),
      getHeapStatistics: () => ({}),
    });
    ensureBuiltin('vm', { runInNewContext: () => undefined, runInThisContext: () => undefined, createContext: (x) => x || {} });
    ensureBuiltin('inspector', { url: () => undefined, open() {}, close() {}, Session: class {} });
    // OS-native DNS resolution (dscacheutil on macOS, getent on Linux)
    const isIpFn = (s) => (/^(\d{1,3}\.){3}\d{1,3}$/.test(String(s)) ? 4 : String(s).includes(':') ? 6 : 0);
    const osDnsLookup = async (host, opts) => {
      const all = Boolean(opts && typeof opts === 'object' && opts.all);
      const clean = String(host || '').replace(/^\[|\]$/g, '');
      const ipVer = isIpFn(clean);
      if (ipVer) return all ? [{ address: clean, family: ipVer }] : { address: clean, family: ipVer };
      if (clean.toLowerCase() === 'localhost') {
        return all ? [{ address: '127.0.0.1', family: 4 }, { address: '::1', family: 6 }] : { address: '127.0.0.1', family: 4 };
      }
      const records = [];
      const seen = new Set();
      const push = (addr) => {
        const a = String(addr || '').trim();
        const f = isIpFn(a);
        if (f && !seen.has(a)) { seen.add(a); records.push({ address: a, family: f }); }
      };
      if (globalThis.process && globalThis.process.platform === 'darwin') {
        const r = bunApi.spawnSync(['/usr/bin/dscacheutil', '-q', 'host', '-a', 'name', clean], { stdout: 'pipe', stderr: 'pipe' });
        if (r.exitCode === 0) {
          for (const line of r.stdout.toString().split('\n')) {
            const m = /^ipv?[46]?_address:\s*(\S+)/.exec(line.trim());
            if (m) push(m[1]);
          }
        }
      } else {
        const r = bunApi.spawnSync(['getent', 'ahosts', clean], { stdout: 'pipe', stderr: 'pipe' });
        if (r.exitCode === 0) {
          for (const line of r.stdout.toString().split('\n')) push(line.trim().split(/\s+/)[0]);
        }
      }
      if (!records.length) {
        const err = new Error('getaddrinfo ENOTFOUND ' + clean);
        err.code = 'ENOTFOUND';
        throw err;
      }
      return all ? records : records[0];
    };
    const osDnsPromises = {
      lookup: osDnsLookup,
      resolve4: async (h) => (await osDnsLookup(h, { all: true })).filter((r) => r.family === 4).map((r) => r.address),
      resolve6: async (h) => (await osDnsLookup(h, { all: true })).filter((r) => r.family === 6).map((r) => r.address),
    };
    const osDnsMod = {
      lookup(h, o, cb) {
        const fn = typeof o === 'function' ? o : cb;
        const opt = typeof o === 'function' ? {} : o;
        osDnsLookup(h, opt).then(
          (r) => (Array.isArray(r) ? fn(null, r) : fn(null, r.address, r.family)),
          (err) => fn(err),
        );
      },
      promises: osDnsPromises,
      default: { lookup: null, promises: osDnsPromises },
    };
    osDnsMod.default.lookup = osDnsMod.lookup;
    if (!Object.prototype.hasOwnProperty.call(builtins, 'dns')) {
      builtins['node:dns'] = builtins.dns = osDnsMod;
    }
    if (!Object.prototype.hasOwnProperty.call(builtins, 'dns/promises')) {
      builtins['node:dns/promises'] = builtins['dns/promises'] = osDnsPromises;
    }

};

globalThis.__home_tool_init_bun_jsc = function(ctx) {
  const { builtins, nativeMemStats, nativeGcRun, materializedViewBuffers } = ctx;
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
        if (val && typeof val === 'object' && typeof val.getEntries === 'function') {
          try { return 64 + val.getEntries().length * 96; } catch {}
        }
        return 64;
      },
      serialize(val) {
        return builtins.v8.serialize(val);
      },
      deserialize(buf) {
        return builtins.v8.deserialize(buf);
      },
      callerSourceOrigin() {
        const st = String(new Error().stack || '');
        const lines = st.split('\n');
        for (let i = 1; i < lines.length; i++) {
          const line = lines[i].trim();
          if (!line || line.includes('callerSourceOrigin') || line.includes('home:') || line.includes('<eval>')) continue;
          let m = line.match(/\(([^():]+):\d+:\d+\)/) || line.match(/at\s+([^():\s]+):\d+:\d+/) || line.match(/@([^():]+):\d+:\d+/);
          if (m && m[1]) {
            const p = m[1];
            if (p.startsWith('file://')) return p;
            if (p.startsWith('/')) {
              const u = builtins['node:url'] || builtins.url;
              if (u && typeof u.pathToFileURL === 'function') return u.pathToFileURL(p).href;
              return 'file://' + encodeURI(p);
            }
          }
        }
        return '';
      },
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
    
  // Attached lazily from compat_ext (zero boot cost):
  if (typeof bunJsc.estimateShallowMemoryUsageOf === 'function') {
    const origEst = bunJsc.estimateShallowMemoryUsageOf;
    bunJsc.estimateShallowMemoryUsageOf = function estimateShallowMemoryUsageOf(val) {
      let base = origEst.call(this, val);
      if (val && typeof val === 'object') {
        if (Array.isArray(val._entries)) base += val._entries.length * 64;
        else if (Array.isArray(val)) base += val.length * 8;
      }
      return base;
    };
  }
  {
    const target = bunInternalTesting;
    const Buffer = (builtins.buffer && builtins.buffer.Buffer) || globalThis.Buffer;
    const nodeErr = (code, msg, Ctor = Error) => { const e = new Ctor(msg); e.code = code; return e; };
    const compatLazyInst = typeof globalThis.__home_tool_init_compat_lazy === 'function'
      ? globalThis.__home_tool_init_compat_lazy({ nodeErr, builtins, Buffer })
      : null;
    let biftDone = false;
    const loadBift = () => {
      if (!biftDone) {
        biftDone = true;
        delete target.escapeRegExp;
        delete target.escapeRegExpForPackageNameMatching;
        delete target.canonicalizeIP;
        Object.defineProperty(builtins, 'bun:internal-for-testing', { value: target, writable: true, enumerable: true, configurable: true });
        if (compatLazyInst && typeof compatLazyInst.initBunInternalForTesting === 'function') compatLazyInst.initBunInternalForTesting();
      }
    };
    for (const fnName of ['escapeRegExp', 'escapeRegExpForPackageNameMatching', 'canonicalizeIP']) {
      if (typeof target[fnName] !== 'function') {
        target[fnName] = function() { loadBift(); return target[fnName].apply(this, arguments); };
      }
    }
  {
    
    let exposedBuilt = false;
    let exposedVal = target.exposedInternals || null;
    function ensureExposedInternals() {
      if (exposedBuilt) return exposedVal;
      exposedBuilt = true;
      if (typeof globalThis.__home_tool_eval_lazy === 'function') globalThis.__home_tool_eval_lazy('node_testing_internals');
      const initFn = globalThis.__home_tool_init_testing_internals;
      delete globalThis.__home_tool_init_testing_internals;
      exposedVal = typeof initFn === 'function' ? initFn({ builtins, Buffer, nodeErr, exposedVal }) : (exposedVal || Object.create(null));
      return exposedVal;
    }
    Object.defineProperty(target, 'exposedInternals', {
      get: ensureExposedInternals,
      set(v) { exposedBuilt = true; exposedVal = v; },
      configurable: true,
      enumerable: true,
    });
    if (!target.timerInternals) {
      target.timerInternals = {
        timerClockMs() {
          return Math.floor(typeof globalThis.performance === 'object' && typeof globalThis.performance.now === 'function' ? globalThis.performance.now() : Date.now());
        },
      };
    }
    if (typeof target.createStatsForIno !== 'function') {
      target.createStatsForIno = function createStatsForIno(ino, isBigInt) {
        const fsApi = builtins.fs || builtins['node:fs'];
        const u64 = BigInt.asUintN(64, typeof ino === 'bigint' ? ino : BigInt(ino));
        const val = isBigInt ? BigInt.asIntN(64, u64) : Number(u64);
        const z = isBigInt ? 0n : 0;
        return new fsApi.Stats(z, z, z, z, z, z, z, val, z, z, z, z, z, z);
      };
    }
    if (typeof target.translateNtStatusToE !== 'function') {
      const ntStatusMap = {
        0x00000000: 'SUCCESS',
        0xc0000022: 'PERM',
        0xc00000ba: 'ISDIR',
        0xc0000034: 'NOENT',
        0xc0000101: 'NOTEMPTY',
        0xc0000056: 'BUSY',
        0xc0000043: 'BUSY',
        0xc0000121: 'PERM',
      };
      target.translateNtStatusToE = function translateNtStatusToE(status) {
        if (!globalThis.process || globalThis.process.platform !== 'win32') return undefined;
        const u = status >>> 0;
        return Object.prototype.hasOwnProperty.call(ntStatusMap, u) ? ntStatusMap[u] : 'UNKNOWN';
      };
    }
    if (typeof target.translateUVErrorToE !== 'function') {
      const uvErrMap = {
        [-4058]: 'NOENT',
        [-4083]: 'BADF',
        [-4094]: 'UNKNOWN',
      };
      target.translateUVErrorToE = function translateUVErrorToE(code) {
        if (!globalThis.process || globalThis.process.platform !== 'win32') return undefined;
        const n = Number(code) | 0;
        return Object.prototype.hasOwnProperty.call(uvErrMap, n) ? uvErrMap[n] : 'UNKNOWN';
      };
    }
    target.setSyntheticAllocationLimitForTesting = function setSyntheticAllocationLimitForTesting(limit) {
      const n = typeof limit === 'number' && Number.isFinite(limit) && limit > 0 ? Math.floor(limit) : 0;
      globalThis.__home_fs_alloc_limit = n;
      if (typeof globalThis.__home_tool_fs_set_alloc_limit === 'function') {
        globalThis.__home_tool_fs_set_alloc_limit(n);
      }
    };
    if (typeof target.memfd_create !== 'function') {
      target.memfd_create = function memfd_create(size) {
        if (typeof globalThis.__home_tool_fs_memfd_create === 'function') {
          return globalThis.__home_tool_fs_memfd_create(size || 0);
        }
        return undefined;
      };
    }
  }
  }
  return { bunJsc, bunInternalTesting };
};

globalThis.__home_tool_init_console_ctor_base = function(deps) {
  const { argError, utilApi, format, formatWithOptions, inspectValue } = deps;
  function ConsoleCtor(stdoutOrOpts, stderr, ignoreErrors) {
    if (!(this instanceof ConsoleCtor)) return new ConsoleCtor(stdoutOrOpts, stderr, ignoreErrors);
    const opts = stdoutOrOpts && typeof stdoutOrOpts.write !== 'function' && typeof stdoutOrOpts === 'object' ? stdoutOrOpts : { stdout: stdoutOrOpts, stderr };
    this._stdout = opts.stdout;
    this._stderr = opts.stderr || opts.stdout;
    this._ignoreErrors = opts.ignoreErrors !== undefined ? Boolean(opts.ignoreErrors) : (ignoreErrors !== undefined ? Boolean(ignoreErrors) : true);
    if (opts.colorMode !== undefined && opts.colorMode !== 'auto' && typeof opts.colorMode !== 'boolean') {
      argError('ERR_INVALID_ARG_VALUE', `The argument 'colorMode' must be one of: 'auto', true, false. Received ${String(opts.colorMode)}`);
    }
    this._colorMode = opts.colorMode !== undefined ? opts.colorMode : 'auto';
    if (opts.groupIndentation !== undefined) {
      if (typeof opts.groupIndentation !== 'number') {
        argError('ERR_INVALID_ARG_TYPE', 'The "groupIndentation" argument must be of type number.');
      }
      if (!Number.isInteger(opts.groupIndentation)) {
        const e = new RangeError(`The value of "groupIndentation" is out of range. It must be an integer. Received ${opts.groupIndentation}`);
        e.code = 'ERR_OUT_OF_RANGE';
        throw e;
      }
      if (opts.groupIndentation < 0 || opts.groupIndentation > 1000) {
        const e = new RangeError(`The value of "groupIndentation" is out of range. It must be >= 0 and <= 1000. Received ${opts.groupIndentation}`);
        e.code = 'ERR_OUT_OF_RANGE';
        throw e;
      }
      this._groupIndentation = opts.groupIndentation;
    } else {
      this._groupIndentation = 2;
    }
    if (opts.inspectOptions !== undefined) {
      if (opts.inspectOptions === null || typeof opts.inspectOptions !== 'object') {
        const received = opts.inspectOptions === null ? 'null'
          : typeof opts.inspectOptions === 'string' ? `type string ('${opts.inspectOptions}')`
          : typeof opts.inspectOptions === 'symbol' ? `type symbol (${String(opts.inspectOptions)})`
          : `type ${typeof opts.inspectOptions} (${String(opts.inspectOptions)})`;
        argError('ERR_INVALID_ARG_TYPE', `The "options.inspectOptions" property must be of type object. Received ${received}`);
      }
      this._inspectOptions = Object.assign({}, opts.inspectOptions);
    } else {
      this._inspectOptions = null;
    }
    this._times = new Map();
    this._counts = new Map();
    this._groupIndent = 0;
    if (!this._stdout || typeof this._stdout.write !== 'function') argError('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance');
    if (this._stderr && typeof this._stderr.write !== 'function') argError('ERR_CONSOLE_WRITABLE_STREAM', 'Console expects a writable stream instance');
  }
  function consoleWrite(stream, ignoreErrors, str) {
    try { stream.write(str + '\n'); } catch (e) { if (!ignoreErrors) throw e; }
  }
  function consoleFormatLine(self, args) {
    let text;
    if (self._inspectOptions && typeof utilApi.formatWithOptions === 'function') {
      const callArgs = new Array(args.length + 1);
      callArgs[0] = self._inspectOptions;
      for (let i = 0; i < args.length; i++) callArgs[i + 1] = args[i];
      text = utilApi.formatWithOptions.apply(utilApi, callArgs);
    } else {
      text = format.apply(null, args);
    }
    if (!self._groupIndent) return text;
    const pad = ' '.repeat(self._groupIndent);
    return text.split('\n').map((l) => pad + l).join('\n');
  }
  ConsoleCtor.prototype.log = function() {
    const args = new Array(arguments.length);
    for (let i = 0; i < arguments.length; i++) args[i] = arguments[i];
    consoleWrite(this._stdout, this._ignoreErrors, consoleFormatLine(this, args));
  };
  ConsoleCtor.prototype.info = ConsoleCtor.prototype.log;
  ConsoleCtor.prototype.debug = ConsoleCtor.prototype.log;
  ConsoleCtor.prototype.warn = function() {
    const args = new Array(arguments.length);
    for (let i = 0; i < arguments.length; i++) args[i] = arguments[i];
    consoleWrite(this._stderr, this._ignoreErrors, consoleFormatLine(this, args));
  };
  ConsoleCtor.prototype.error = ConsoleCtor.prototype.warn;
  ConsoleCtor.prototype.dir = function(obj, opts) {
    const merged = this._inspectOptions ? Object.assign({}, this._inspectOptions, opts || {}) : (opts || {});
    consoleWrite(this._stdout, this._ignoreErrors, inspectValue(obj, merged, 0, null));
  };
  ConsoleCtor.prototype.assert = function(expr, ...args) {
    if (!expr) consoleWrite(this._stderr, this._ignoreErrors, args.length ? 'Assertion failed: ' + format(...args) : 'Assertion failed');
  };
  ConsoleCtor.prototype.time = function(label = 'default') { this._times.set(String(label), Date.now()); };
  ConsoleCtor.prototype.timeLog = function(label = 'default', ...args) {
    const start = this._times.get(String(label));
    if (start !== undefined) consoleWrite(this._stdout, this._ignoreErrors, `${label}: ${Date.now() - start}ms${args.length ? ' ' + format(...args) : ''}`);
  };
  ConsoleCtor.prototype.timeEnd = function(label = 'default') {
    const key = String(label);
    const start = this._times.get(key);
    if (start !== undefined) {
      this._times.delete(key);
      consoleWrite(this._stdout, this._ignoreErrors, `${key}: ${Date.now() - start}ms`);
    }
  };
  ConsoleCtor.prototype.count = function(label = 'default') {
    const key = String(label);
    const next = (this._counts.get(key) || 0) + 1;
    this._counts.set(key, next);
    consoleWrite(this._stdout, this._ignoreErrors, `${key}: ${next}`);
  };
  ConsoleCtor.prototype.countReset = function(label = 'default') { this._counts.delete(String(label)); };
  ConsoleCtor.prototype.trace = function(...args) {
    const err = new Error(format(...args));
    err.name = 'Trace';
    consoleWrite(this._stderr, this._ignoreErrors, err.stack || `Trace: ${err.message}`);
  };
  ConsoleCtor.prototype.group = function(...args) { if (args.length) this.log(...args); this._groupIndent += (this._groupIndentation !== undefined ? this._groupIndentation : 2); };
  ConsoleCtor.prototype.groupCollapsed = ConsoleCtor.prototype.group;
  ConsoleCtor.prototype.groupEnd = function() { this._groupIndent = Math.max(0, this._groupIndent - (this._groupIndentation !== undefined ? this._groupIndentation : 2)); };
  ConsoleCtor.prototype.clear = function() {};
  ConsoleCtor.prototype.table = function(data) { this.log(data); };
  return ConsoleCtor;
};

globalThis.__home_tool_init_events_on = function(deps) {
  const { argError, builtins } = deps;
      const makeOnAbortError = (sig) => {
        const err = new Error('The operation was aborted.');
        err.name = 'AbortError';
        err.code = 'ABORT_ERR';
        if (sig && sig.reason !== undefined) err.cause = sig.reason;
        return err;
      };
      return function on(emitter, event, options) {
        if (!emitter || (typeof emitter.on !== 'function' && typeof emitter.addEventListener !== 'function')) {
          argError('ERR_INVALID_ARG_TYPE', 'The "emitter" argument must be an instance of EventEmitter or EventTarget');
        }
        if (options !== undefined && (options === null || typeof options !== 'object')) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
        }
        const signal = options && options.signal;
        if (signal !== undefined && (typeof signal !== 'object' || signal === null || typeof signal.addEventListener !== 'function' || typeof signal.aborted !== 'boolean')) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.');
        }
        if (options && options.close !== undefined && !Array.isArray(options.close)) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options.close" property must be an instance of Array.');
        }
        const highWatermark = options && options.highWatermark !== undefined ? options.highWatermark : Number.MAX_SAFE_INTEGER;
        const lowWatermark = options && options.lowWatermark !== undefined ? options.lowWatermark : 1;
        if (typeof highWatermark !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "options.highWatermark" property must be of type number.');
        if (Number.isNaN(highWatermark) || highWatermark < 1) argError('ERR_OUT_OF_RANGE', 'The value of "options.highWatermark" is out of range.', true);
        if (typeof lowWatermark !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "options.lowWatermark" property must be of type number.');
        if (Number.isNaN(lowWatermark) || lowWatermark < 1) argError('ERR_OUT_OF_RANGE', 'The value of "options.lowWatermark" is out of range.', true);
        if (signal && signal.aborted) {
          throw makeOnAbortError(signal);
        }
        const unconsumedEvents = [];
        const unconsumedPromises = [];
        let error = null;
        let finished = false;
        let pausedForHwm = false;
        const firstEventParam = Boolean(options && options[Symbol.for('nodejs.kFirstEventParam')]);
        const onEvent = (...args) => {
          const item = firstEventParam ? args[0] : args;
          if (unconsumedPromises.length > 0) {
            unconsumedPromises.shift().resolve({ value: item, done: false });
          } else {
            unconsumedEvents.push(item);
            if (!pausedForHwm && unconsumedEvents.length >= highWatermark && typeof emitter.pause === 'function') {
              pausedForHwm = true;
              emitter.pause();
            }
          }
        };
        const onError = err => {
          finished = true;
          cleanup();
          if (unconsumedPromises.length > 0) {
            unconsumedPromises.shift().reject(err);
            while (unconsumedPromises.length > 0) {
              unconsumedPromises.shift().resolve({ value: undefined, done: true });
            }
          } else {
            error = err;
          }
        };
        const onClose = () => {
          finished = true;
          cleanup();
          while (unconsumedPromises.length > 0) unconsumedPromises.shift().resolve({ value: undefined, done: true });
        };
        const onAbort = () => onError(makeOnAbortError(signal));
        const closeEvents = Array.isArray(options && options.close) ? options.close : [];
        const cleanup = () => {
          if (typeof emitter.removeListener === 'function') {
            emitter.removeListener(event, onEvent);
            if (event !== 'error') emitter.removeListener('error', onError);
            for (const ce of closeEvents) emitter.removeListener(ce, onClose);
          } else if (typeof emitter.removeEventListener === 'function') {
            emitter.removeEventListener(event, onEvent);
          }
          if (signal && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
        };
        if (typeof emitter.on === 'function') {
          emitter.on(event, onEvent);
          if (event !== 'error') emitter.on('error', onError);
          for (const ce of closeEvents) emitter.once(ce, onClose);
        } else {
          emitter.addEventListener(event, onEvent);
        }
        if (signal && typeof signal.addEventListener === 'function') signal.addEventListener('abort', onAbort, { once: true });
        return {
          [Symbol.for('nodejs.watermarkData')]: {
            high: highWatermark,
            low: lowWatermark,
            get size() { return unconsumedEvents.length; },
          },
          next() {
            if (unconsumedEvents.length > 0) {
              const value = unconsumedEvents.shift();
              if (pausedForHwm && unconsumedEvents.length <= lowWatermark && typeof emitter.resume === 'function') {
                pausedForHwm = false;
                emitter.resume();
              }
              return Promise.resolve({ value, done: false });
            }
            if (error !== null) { const e = error; error = null; return Promise.reject(e); }
            if (finished) return Promise.resolve({ value: undefined, done: true });
            return new Promise((resolve, reject) => unconsumedPromises.push({ resolve, reject }));
          },
          return() {
            finished = true;
            cleanup();
            while (unconsumedPromises.length > 0) unconsumedPromises.shift().resolve({ value: undefined, done: true });
            return Promise.resolve({ value: undefined, done: true });
          },
          throw(err) {
            if (!err || !(err instanceof Error)) {
              argError('ERR_INVALID_ARG_TYPE', 'The "EventEmitter.AsyncIterator" property must be an instance of Error.');
            }
            onError(err);
            return Promise.resolve({ value: undefined, done: true });
          },
          [Symbol.asyncIterator]() { return this; },
        };
      };
};

globalThis.__home_tool_init_web_streams_base = function() {
  if (typeof globalThis.WritableStream !== 'function') {
    const wsState = new WeakMap();
    function getWsState(ws) {
      const s = wsState.get(ws);
      if (!s) throw new TypeError('Invalid WritableStream receiver');
      return s;
    }
    function errorWs(s, e) {
      if (s.errored || s.closed) return;
      s.errored = true;
      s.storedError = e;
      if (s.rejectClosed) {
        const rej = s.rejectClosed;
        s.rejectClosed = null;
        rej(e);
      }
    }
    class WritableStream {
      constructor(underlyingSink = {}) {
        const s = {
          sink: underlyingSink,
          locked: false,
          closed: false,
          aborted: false,
          errored: false,
          storedError: undefined,
          resolveClosed: null,
          rejectClosed: null,
          controller: null,
        };
        s.controller = { error: (e) => errorWs(s, e) };
        wsState.set(this, s);
        if (typeof underlyingSink.start === 'function') underlyingSink.start(s.controller);
      }
      get locked() { return getWsState(this).locked; }
      getWriter() {
        const s = getWsState(this);
        if (s.locked) throw new TypeError('WritableStream is locked');
        s.locked = true;
        const closedPromise = new Promise((resolve, reject) => {
          if (s.closed) { resolve(undefined); return; }
          if (s.errored) { reject(s.storedError); return; }
          s.resolveClosed = resolve;
          s.rejectClosed = reject;
        });
        closedPromise.catch(() => {});
        const writer = {
          get ready() { return s.errored ? Promise.reject(s.storedError) : Promise.resolve(undefined); },
          closed: closedPromise,
          write(chunk) {
            if (s.errored) return Promise.reject(s.storedError);
            if (s.closed) return Promise.reject(new TypeError('Stream is closed'));
            if (typeof s.sink.write === 'function') {
              try {
                const p = s.sink.write(chunk, s.controller);
                if (p && typeof p.then === 'function') {
                  return p.catch((e) => {
                    errorWs(s, e);
                    throw e;
                  });
                }
                return Promise.resolve();
              } catch (e) {
                errorWs(s, e);
                return Promise.reject(e);
              }
            }
            return Promise.resolve();
          },
          async close() {
            if (s.errored) throw s.storedError;
            if (s.closed) return;
            s.closed = true;
            if (typeof s.sink.close === 'function') {
              try {
                await s.sink.close();
              } catch (e) {
                s.closed = false;
                errorWs(s, e);
                throw e;
              }
            }
            if (s.resolveClosed) s.resolveClosed(undefined);
          },
          async abort(reason) {
            s.aborted = true;
            if (typeof s.sink.abort === 'function') await s.sink.abort(reason);
            errorWs(s, reason);
          },
          releaseLock() { s.locked = false; },
        };
        return writer;
      }
      async close() { const w = this.getWriter(); await w.close(); w.releaseLock(); }
      async abort(reason) { const w = this.getWriter(); await w.abort(reason); w.releaseLock(); }
    }
    globalThis.WritableStream = WritableStream;
  }
  if (typeof globalThis.TransformStream !== 'function' && typeof globalThis.ReadableStream === 'function') {
    const tsState = new WeakMap();
    function getTsState(ts) {
      const s = tsState.get(ts);
      if (!s) throw new TypeError('Invalid TransformStream receiver');
      return s;
    }
    class TransformStream {
      constructor(transformer = {}) {
        let ctrl;
        const readable = new globalThis.ReadableStream({
          start(controller) { ctrl = controller; },
        });
        const deferCtrlError = (e) => {
          const sched = typeof globalThis.setImmediate === 'function'
            ? globalThis.setImmediate
            : (fn) => Promise.resolve().then(() => Promise.resolve()).then(fn);
          sched(() => { try { ctrl.error(e); } catch {} });
        };
        const writable = new globalThis.WritableStream({
          write(chunk) {
            try {
              const res = typeof transformer.transform === 'function'
                ? transformer.transform(chunk, ctrl)
                : (ctrl.enqueue(chunk), undefined);
              if (res && typeof res.then === 'function') {
                return res.catch((e) => {
                  deferCtrlError(e);
                  throw e;
                });
              }
              return Promise.resolve();
            } catch (e) {
              deferCtrlError(e);
              return Promise.reject(e);
            }
          },
          async close() {
            try {
              if (typeof transformer.flush === 'function') await transformer.flush(ctrl);
              ctrl.close();
            } catch (e) {
              deferCtrlError(e);
              throw e;
            }
          },
          abort(reason) {
            ctrl.error(reason);
          },
        });
        tsState.set(this, { readable, writable });
        if (typeof transformer.start === 'function') transformer.start(ctrl);
      }
      get readable() { return getTsState(this).readable; }
      get writable() { return getTsState(this).writable; }
    }
    globalThis.TransformStream = TransformStream;
  }
  if (typeof globalThis.TextEncoderStream !== 'function' && typeof globalThis.TransformStream === 'function' && typeof globalThis.TextEncoder === 'function') {
    class TextEncoderStream extends globalThis.TransformStream {
      constructor() {
        const encoder = new globalThis.TextEncoder();
        super({
          transform(chunk, controller) {
            const bytes = encoder.encode(String(chunk));
            if (bytes.byteLength > 0) controller.enqueue(bytes);
          },
        });
      }
      get encoding() { return 'utf-8'; }
    }
    globalThis.TextEncoderStream = TextEncoderStream;
  }
  if (typeof globalThis.TextDecoderStream !== 'function' && typeof globalThis.TransformStream === 'function' && typeof globalThis.TextDecoder === 'function') {
    const tdsState = new WeakMap();
    class TextDecoderStream extends globalThis.TransformStream {
      constructor(label = 'utf-8', options = {}) {
        const decoder = new globalThis.TextDecoder(label, options);
        super({
          transform(chunk, controller) {
            const text = decoder.decode(chunk, { stream: true });
            if (text.length > 0) controller.enqueue(text);
          },
          flush(controller) {
            const tail = decoder.decode();
            if (tail.length > 0) controller.enqueue(tail);
          },
        });
        tdsState.set(this, decoder);
      }
      get encoding() { return tdsState.get(this).encoding; }
      get fatal() { return tdsState.get(this).fatal; }
      get ignoreBOM() { return tdsState.get(this).ignoreBOM; }
    }
    globalThis.TextDecoderStream = TextDecoderStream;
  }
  for (const name of ['WritableStream', 'TransformStream', 'TextEncoderStream', 'TextDecoderStream']) {
    const cls = globalThis[name];
    if (cls && cls.prototype) {
      try { Object.defineProperty(cls.prototype, Symbol.toStringTag, { value: name, configurable: true, enumerable: false, writable: false }); } catch {}
    }
  }
};
