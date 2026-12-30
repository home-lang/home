// Lazy-loaded cold sections of tool_node_compat_ext.js (timers/promises, stream/iter, Web Worker, MIMEType/MIMEParams, perf_hooks).
globalThis.__home_tool_init_compat_lazy = function(deps) {
  'use strict';
  const { nodeErr, builtins, Buffer } = deps;
  const out = {};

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
          const delay = Math.max(0, Math.round(elapsed - this._resolutionNs));
          if (delay > 3_600_000_000_000) this._exceeds++;
          else this._samples.push(delay);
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
        return true;
      }
      reset() {
        this._samples.length = 0;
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
        const sorted = this._samples.slice().sort((a, b) => a - b);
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

  return out;
};
