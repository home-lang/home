// Lazy-loaded node:stream extended operators, consumers, toWeb/fromWeb, Duplex.from, compose, finished/pipeline.
globalThis.__home_tool_init_stream_ext = function initStreamExt(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr, origFinishedPromise: origFinishedPromiseDep, origPipelinePromise: origPipelinePromiseDep } = deps;
    // 20b. Readable.prototype functional helpers (map, filter, flatMap, drop, take, forEach, toArray, some, find, every, reduce)
    function validateHelperOpts(options) {
      if (options === undefined) return {};
      if (typeof options !== 'object' || options === null) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options.concurrency !== undefined) {
        const num = Number(options.concurrency);
        const c = Math.floor(num);
        if (!Number.isFinite(num) || Number.isNaN(c) || c < 1) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.concurrency" is out of range. It must be an integer. Received ${options.concurrency}`, RangeError);
        }
      }
      if (options.signal !== undefined) {
        const s = options.signal;
        if (typeof s !== 'object' || s === null || typeof s.aborted !== 'boolean' || typeof s.addEventListener !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
        }
      }
      if (options.highWaterMark !== undefined) {
        const h = Number(options.highWaterMark);
        if (typeof options.highWaterMark !== 'number' || Number.isNaN(h) || h < 0 || !Number.isInteger(h)) {
          if (typeof options.highWaterMark !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.highWaterMark" property must be of type number.', TypeError);
          }
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.highWaterMark" is out of range. Received ${options.highWaterMark}`, RangeError);
        }
      }
      return options;
    }
    function formatHelperReceived(val) {
      if (val === null) return 'null';
      if (val === undefined) return 'undefined';
      const t = typeof val;
      if (t === 'string') return `type string (${JSON.stringify(val)})`;
      if (t === 'number' || t === 'boolean' || t === 'bigint' || t === 'symbol') return `type ${t} (${String(val)})`;
      if (t === 'object') {
        const ctor = val.constructor && val.constructor.name;
        return ctor ? `an instance of ${ctor}` : 'an instance of Object';
      }
      return `type ${t}`;
    }
    function validateHelperFn(fn, name = 'fn') {
      if (typeof fn !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type function. Received ${formatHelperReceived(fn)}`, TypeError);
      }
    }
    function coerceHelperLimit(limit) {
      const n = Number(limit);
      if (Number.isNaN(n)) return 0;
      if (n < 0) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "limit" is out of range. It must be >= 0. Received ${limit}`, RangeError);
      }
      return n;
    }
    function makeHelperAbortErr(signal) {
      const e = signal && signal.reason !== undefined
        ? new Error('The operation was aborted', { cause: signal.reason })
        : new Error('The operation was aborted');
      e.name = 'AbortError';
      e.code = 'ABORT_ERR';
      return e;
    }
    function checkHelperSignal(signal) {
      if (signal && signal.aborted) {
        throw makeHelperAbortErr(signal);
      }
    }

    Readable.prototype.map = function map(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const hwm = opts.highWaterMark !== undefined ? Math.floor(Number(opts.highWaterMark)) : Math.max(1, concurrency - 1);
      const src = this;
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      async function* gen() {
        checkHelperSignal(ac.signal);
        if (concurrency <= 1) {
          for await (const chunk of src) {
            checkHelperSignal(ac.signal);
            const mapped = await fn(chunk, { signal: ac.signal });
            if (mapped === null) throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not yield null values');
            yield mapped;
          }
          return;
        }
        const iter = src[Symbol.asyncIterator]();
        const queue = [];
        let inFlight = 0;
        let done = false;
        let filling = false;
        let iterErr = null;
        let wake = null;
        const notify = () => { if (wake) { const w = wake; wake = null; w(); } };
        const maxBuffered = concurrency + hwm;
        const fill = () => {
          if (filling || done || iterErr) return;
          filling = true;
          (async () => {
            try {
              while (!done && !iterErr && !ac.signal.aborted && inFlight < concurrency && queue.length < maxBuffered) {
                const next = await iter.next();
                if (next.done) { done = true; break; }
                const val = next.value;
                inFlight++;
                const slot = { settled: false, value: undefined, rejected: false, error: null };
                queue.push(slot);
                Promise.resolve().then(() => fn(val, { signal: ac.signal })).then(
                  (res) => {
                    inFlight--;
                    slot.settled = true;
                    slot.value = res;
                    notify();
                    fill();
                  },
                  (err) => {
                    inFlight--;
                    slot.settled = true;
                    slot.rejected = true;
                    slot.error = err;
                    notify();
                  },
                );
              }
            } catch (e) {
              iterErr = e;
            } finally {
              filling = false;
              notify();
            }
          })();
        };
        if (ac.signal && typeof ac.signal.addEventListener === 'function') {
          ac.signal.addEventListener('abort', notify, { once: true });
        }
        fill();
        while (true) {
          checkHelperSignal(ac.signal);
          if (queue.length > 0 && queue[0].settled) {
            const slot = queue.shift();
            fill();
            if (slot.rejected) throw slot.error;
            if (slot.value === null) throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not yield null values');
            yield slot.value;
            continue;
          }
          if (iterErr) throw iterErr;
          if (done && queue.length === 0) break;
          await new Promise((r) => { wake = r; });
        }
      }
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.filter = function filter(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const src = this;
      const ac = new AbortController();
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', () => ac.abort(opts.signal.reason), { once: true });
      }
      async function* gen() {
        checkHelperSignal(ac.signal);
        if (concurrency <= 1) {
          for await (const chunk of src) {
            checkHelperSignal(ac.signal);
            if (await fn(chunk, { signal: ac.signal })) yield chunk;
          }
          return;
        }
        const iter = src[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await iter.next();
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push({ val, p });
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const { val, p } = queue.shift();
          const keep = await p;
          checkHelperSignal(ac.signal);
          if (keep) yield val;
          await fill();
        }
      }
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.flatMap = function flatMap(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const src = this;
      const ac = new AbortController();
      const onParentAbort = () => ac.abort(opts.signal.reason);
      if (opts.signal) {
        if (opts.signal.aborted) ac.abort(opts.signal.reason);
        else opts.signal.addEventListener('abort', onParentAbort, { once: true });
      }
      async function* gen() {
        try {
          checkHelperSignal(ac.signal);
          const yieldSub = async function* (sub) {
            if (sub == null || (typeof sub[Symbol.asyncIterator] !== 'function' && typeof sub[Symbol.iterator] !== 'function')) {
              throw new TypeError('The flatMap mapper must return an iterable or async iterable');
            }
            for await (const item of sub) {
              checkHelperSignal(ac.signal);
              if (item === null) throw nodeErr('ERR_STREAM_NULL_VALUES', 'May not yield null values');
              yield item;
            }
          };
          if (concurrency <= 1) {
            for await (const chunk of src) {
              checkHelperSignal(ac.signal);
              const sub = await fn(chunk, { signal: ac.signal });
              yield* yieldSub(sub);
            }
            return;
          }
          const iter = src[Symbol.asyncIterator]();
          const queue = [];
          let done = false;
          const fill = async () => {
            while (!done && queue.length < concurrency) {
              checkHelperSignal(ac.signal);
              const next = await iter.next();
              if (next.done) { done = true; break; }
              const val = next.value;
              const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
              p.catch(() => {});
              queue.push(p);
            }
          };
          await fill();
          while (queue.length > 0) {
            checkHelperSignal(ac.signal);
            const sub = await queue.shift();
            yield* yieldSub(sub);
            await fill();
          }
        } finally {
          if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
            opts.signal.removeEventListener('abort', onParentAbort);
          }
        }
      }
      return Readable.from(gen(), { objectMode: true, signal: opts.signal });
    };

    Readable.prototype.drop = ({ drop(limit, options = undefined) {
      const n = coerceHelperLimit(limit);
      const opts = validateHelperOpts(options);
      const src = this;
      async function* gen() {
        checkHelperSignal(opts.signal);
        let skipped = 0;
        for await (const chunk of src) {
          checkHelperSignal(opts.signal);
          if (skipped < n) { skipped++; continue; }
          yield chunk;
        }
      }
      const out = Readable.from(gen(), { objectMode: true, signal: opts.signal });
      if (opts.signal) {
        const onAbort = () => {
          const err = makeHelperAbortErr(opts.signal);
          if (typeof src.destroy === 'function' && !src.destroyed) {
            if (typeof src.listenerCount === 'function' && src.listenerCount('error') === 0) src.on('error', () => {});
            src.destroy(err);
          }
          if (!out.destroyed) {
            if (typeof out.listenerCount === 'function' && out.listenerCount('error') === 0) out.on('error', () => {});
            out.destroy(err);
          }
        };
        if (opts.signal.aborted) onAbort();
        else {
          opts.signal.addEventListener('abort', onAbort, { once: true });
          out.once('close', () => opts.signal.removeEventListener('abort', onAbort));
        }
      }
      return out;
    } }).drop;

    Readable.prototype.take = ({ take(limit, options = undefined) {
      const n = coerceHelperLimit(limit);
      const opts = validateHelperOpts(options);
      const src = this;
      async function* gen() {
        checkHelperSignal(opts.signal);
        if (n === 0) return;
        let count = 0;
        for await (const chunk of src) {
          checkHelperSignal(opts.signal);
          yield chunk;
          count++;
          if (count >= n) break;
        }
      }
      const out = Readable.from(gen(), { objectMode: true, signal: opts.signal });
      if (opts.signal) {
        const onAbort = () => {
          const err = makeHelperAbortErr(opts.signal);
          if (typeof src.destroy === 'function' && !src.destroyed) {
            if (typeof src.listenerCount === 'function' && src.listenerCount('error') === 0) src.on('error', () => {});
            src.destroy(err);
          }
          if (!out.destroyed) {
            if (typeof out.listenerCount === 'function' && out.listenerCount('error') === 0) out.on('error', () => {});
            out.destroy(err);
          }
        };
        if (opts.signal.aborted) onAbort();
        else {
          opts.signal.addEventListener('abort', onAbort, { once: true });
          out.once('close', () => opts.signal.removeEventListener('abort', onAbort));
        }
      }
      return out;
    } }).take;

    Readable.prototype.forEach = async function forEach(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          for await (const chunk of this) {
            checkHelperSignal(ac.signal);
            await Promise.race([Promise.resolve().then(() => fn(chunk, { signal: ac.signal })), abortPromise]);
          }
        } else {
          const inFlight = new Set();
          for await (const chunk of this) {
            checkHelperSignal(ac.signal);
            const p = Promise.resolve().then(() => fn(chunk, { signal: ac.signal }));
            inFlight.add(p);
            p.finally(() => inFlight.delete(p));
            p.catch(() => {});
            if (inFlight.size >= concurrency) {
              await Promise.race([...inFlight, abortPromise]);
            }
          }
          if (inFlight.size > 0) {
            await Promise.race([Promise.all([...inFlight]), abortPromise]);
          }
        }
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.toArray = async function toArray(options) {
      const opts = validateHelperOpts(options);
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        const out = [];
        const iter = this[Symbol.asyncIterator]();
        while (true) {
          const next = await Promise.race([iter.next(), abortPromise]);
          if (next.done) break;
          out.push(next.value);
        }
        return out;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.some = async function some(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          const iter = this[Symbol.asyncIterator]();
          while (true) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            checkHelperSignal(ac.signal);
            if (next.done) break;
            if (await Promise.race([Promise.resolve().then(() => fn(next.value, { signal: ac.signal })), abortPromise])) {
              ac.abort();
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
              return true;
            }
          }
          checkHelperSignal(ac.signal);
          return false;
        }
        const iter = this[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push(p);
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const matched = await Promise.race([queue.shift(), abortPromise]);
          if (matched) {
            ac.abort();
            if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
            return true;
          }
          await fill();
        }
        return false;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.find = async function find(fn, options) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          const iter = this[Symbol.asyncIterator]();
          while (true) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            checkHelperSignal(ac.signal);
            if (next.done) break;
            const chunk = next.value;
            if (await Promise.race([Promise.resolve().then(() => fn(chunk, { signal: ac.signal })), abortPromise])) {
              ac.abort();
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
              return chunk;
            }
          }
          checkHelperSignal(ac.signal);
          return undefined;
        }
        const iter = this[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push({ val, p });
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const { val, p } = queue.shift();
          const matched = await Promise.race([p, abortPromise]);
          if (matched) {
            ac.abort();
            if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
            return val;
          }
          await fill();
        }
        return undefined;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.every = async function every(fn, options = undefined) {
      validateHelperFn(fn);
      const opts = validateHelperOpts(options);
      const concurrency = opts.concurrency !== undefined ? Math.floor(Number(opts.concurrency)) : 1;
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      try {
        if (concurrency <= 1) {
          const iter = this[Symbol.asyncIterator]();
          while (true) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            checkHelperSignal(ac.signal);
            if (next.done) break;
            if (!(await Promise.race([Promise.resolve().then(() => fn(next.value, { signal: ac.signal })), abortPromise]))) {
              ac.abort();
              if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
              return false;
            }
          }
          checkHelperSignal(ac.signal);
          return true;
        }
        const iter = this[Symbol.asyncIterator]();
        const queue = [];
        let done = false;
        const fill = async () => {
          while (!done && queue.length < concurrency) {
            checkHelperSignal(ac.signal);
            const next = await Promise.race([iter.next(), abortPromise]);
            if (next.done) { done = true; break; }
            const val = next.value;
            const p = Promise.resolve().then(() => fn(val, { signal: ac.signal }));
            p.catch(() => {});
            queue.push(p);
          }
        };
        await fill();
        while (queue.length > 0) {
          checkHelperSignal(ac.signal);
          const ok = await Promise.race([queue.shift(), abortPromise]);
          if (!ok) {
            ac.abort();
            if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
            return false;
          }
          await fill();
        }
        return true;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
    };

    Readable.prototype.reduce = async function reduce(fn, initial, options) {
      validateHelperFn(fn, 'reducer');
      const hasInitial = arguments.length >= 2;
      const opts = validateHelperOpts(options);
      const ac = new AbortController();
      let onAbortReject = null;
      const abortPromise = new Promise((_, reject) => { onAbortReject = reject; });
      abortPromise.catch(() => {});
      const triggerAbort = () => {
        const err = makeHelperAbortErr(opts.signal);
        ac.abort(opts.signal ? opts.signal.reason : undefined);
        if (typeof this.destroy === 'function') this.destroy();
        if (onAbortReject) onAbortReject(err);
      };
      if (opts.signal) {
        if (opts.signal.aborted) {
          triggerAbort();
          throw makeHelperAbortErr(opts.signal);
        }
        opts.signal.addEventListener('abort', triggerAbort, { once: true });
      }
      let acc = initial;
      let initialized = hasInitial;
      const iter = this[Symbol.asyncIterator]();
      try {
        while (true) {
          checkHelperSignal(ac.signal);
          const next = await Promise.race([iter.next(), abortPromise]);
          checkHelperSignal(ac.signal);
          if (next.done) break;
          const chunk = next.value;
          if (!initialized) {
            acc = chunk;
            initialized = true;
          } else {
            acc = await Promise.race([Promise.resolve().then(() => fn(acc, chunk, { signal: ac.signal })), abortPromise]);
          }
        }
        checkHelperSignal(ac.signal);
      } catch (err) {
        if (typeof this.destroy === 'function' && !this.destroyed) this.destroy();
        if (ac.signal.aborted && (!err || err.name !== 'AbortError')) {
          throw makeHelperAbortErr(opts.signal);
        }
        throw err;
      } finally {
        if (opts.signal && typeof opts.signal.removeEventListener === 'function') {
          opts.signal.removeEventListener('abort', triggerAbort);
        }
      }
      if (!initialized) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'Reduce of empty stream with no initial value', TypeError);
      }
      return acc;
    };
    const _helperNames = ['map', 'filter', 'flatMap', 'drop', 'take', 'forEach', 'toArray', 'some', 'find', 'every', 'reduce'];
    for (let _hi = 0; _hi < _helperNames.length; _hi++) {
      const helperName = _helperNames[_hi];
      if (typeof Readable.prototype[helperName] === 'function') {
        Object.defineProperty(Readable.prototype, helperName, {
          value: Readable.prototype[helperName],
          writable: true,
          enumerable: false,
          configurable: true,
        });
      }
    }

    // 20c. node:stream/consumers
    async function collectConsumerBytes(src, strictText) {
      const parts = [];
      let total = 0;
      const pushChunk = (chunk) => {
        if (chunk === null || chunk === undefined) return;
        let u8;
        if (typeof chunk === 'string') {
          u8 = new TextEncoder().encode(chunk);
        } else if (ArrayBuffer.isView(chunk)) {
          u8 = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        } else if (chunk instanceof ArrayBuffer) {
          u8 = new Uint8Array(chunk);
        } else if (strictText) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "chunk" argument must be of type string or an instance of Buffer or Uint8Array.', TypeError);
        } else {
          u8 = new TextEncoder().encode(String(chunk));
        }
        parts.push(u8);
        total += u8.byteLength;
      };
      if (src && typeof src.getReader === 'function') {
        if (src.locked) {
          throw nodeErr('ERR_INVALID_STATE', 'Invalid state: ReadableStream is locked', TypeError);
        }
        const reader = src.getReader();
        try {
          while (true) {
            const { value, done } = await reader.read();
            if (done) break;
            pushChunk(value);
          }
        } finally {
          try {
            reader.releaseLock();
            if (reader.closed && typeof reader.closed.catch === 'function') {
              reader.closed.catch(() => {});
            }
          } catch {}
        }
      } else if (src && (typeof src[Symbol.asyncIterator] === 'function' || typeof src[Symbol.iterator] === 'function')) {
        for await (const chunk of src) pushChunk(chunk);
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Readable, ReadableStream, or AsyncIterable.', TypeError);
      }
      const out = new Uint8Array(total);
      let offset = 0;
      for (const p of parts) {
        out.set(p, offset);
        offset += p.byteLength;
      }
      return out;
    }

    const streamConsumers = {
      async arrayBuffer(s) {
        const u8 = await collectConsumerBytes(s, false);
        return u8.buffer;
      },
      async bytes(s) {
        return await collectConsumerBytes(s, false);
      },
      async buffer(s) {
        const u8 = await collectConsumerBytes(s, false);
        return Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength);
      },
      async blob(s) {
        const u8 = await collectConsumerBytes(s, false);
        return new Blob([u8]);
      },
      async text(s) {
        const u8 = await collectConsumerBytes(s, true);
        return new TextDecoder('utf-8').decode(u8);
      },
      async json(s) {
        const str = await streamConsumers.text(s);
        return JSON.parse(str);
      },
    };
    builtins['stream/consumers'] = streamConsumers;
    builtins['node:stream/consumers'] = streamConsumers;
    stream.consumers = streamConsumers;

    // 20d. stream.duplexPair
    stream.duplexPair = function duplexPair(options) {
      const opts = options && typeof options === 'object' ? options : {};
      let peer0, peer1;
      function makeSide(getPeer) {
        const d = new Duplex(Object.assign({}, opts, {
          read() {},
          write(chunk, encoding, cb) {
            const peer = getPeer();
            if (!peer || peer.destroyed) { cb(); return; }
            peer.push(chunk, encoding);
            cb();
          },
          final(cb) {
            const peer = getPeer();
            if (peer && !peer.destroyed) peer.push(null);
            cb();
          },
          destroy(err, cb) {
            const peer = getPeer();
            if (peer && !peer.destroyed) {
              if (!peer.readableEnded) peer.push(null);
            }
            cb(err);
          },
        }));
        return d;
      }
      peer0 = makeSide(() => peer1);
      peer1 = makeSide(() => peer0);
      return [peer0, peer1];
    };

    // 20e. Web Streams interop (toWeb / fromWeb)
    Readable.toWeb = function toWeb(nodeReadable, options) {
      if (!nodeReadable || typeof nodeReadable.on !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "streamReadable" argument must be an instance of Readable.', TypeError);
      }
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (options && options.type !== undefined && options.type !== 'bytes') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.type' must be 'bytes'. Received '${options.type}'`, TypeError);
      }
      const isBytes = Boolean(options && options.type === 'bytes');
      const strategy = options && options.strategy ? options.strategy : undefined;
      if (nodeReadable.errored) {
        const initErr = nodeReadable.errored;
        return new globalThis.ReadableStream({
          type: isBytes ? 'bytes' : undefined,
          start(controller) { controller.error(initErr); },
        }, strategy);
      }
      if (nodeReadable.destroyed || nodeReadable.readableEnded) {
        return new globalThis.ReadableStream({
          type: isBytes ? 'bytes' : undefined,
          start(controller) { controller.close(); },
        }, strategy);
      }
      return new globalThis.ReadableStream({
        type: isBytes ? 'bytes' : undefined,
        start(controller) {
          let closed = false;
          if (typeof nodeReadable.pause === 'function') nodeReadable.pause();
          nodeReadable.on('data', (chunk) => {
            if (closed) return;
            const out = (!nodeReadable.readableObjectMode && Buffer.isBuffer(chunk))
              ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength)
              : (isBytes && !(chunk instanceof Uint8Array)
                ? (typeof chunk === 'string' ? new TextEncoder().encode(chunk) : new Uint8Array(chunk))
                : chunk);
            try {
              controller.enqueue(out);
              const isEnded = Boolean(nodeReadable.readableEnded || (nodeReadable._readableState && nodeReadable._readableState.ended));
              if (!isEnded && controller.desiredSize !== null && controller.desiredSize <= 0 && typeof nodeReadable.pause === 'function') {
                nodeReadable.pause();
              }
            } catch {}
          });
          nodeReadable.once('end', () => {
            if (closed) return;
            closed = true;
            try { controller.close(); } catch {}
          });
          nodeReadable.once('error', (err) => {
            if (closed) return;
            closed = true;
            try { controller.error(err); } catch {}
          });
          nodeReadable.once('close', () => {
            if (closed) return;
            closed = true;
            try { controller.close(); } catch {}
          });
        },
        pull() {
          if (typeof nodeReadable.resume === 'function') nodeReadable.resume();
        },
        cancel(reason) {
          if (typeof nodeReadable.destroy === 'function') nodeReadable.destroy(reason);
        },
      }, strategy);
    };

    Readable.fromWeb = function fromWeb(readableStream, options) {
      if (!readableStream || typeof readableStream.getReader !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "readableStream" argument must be an instance of ReadableStream.', TypeError);
      }
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (readableStream.locked) {
        throw nodeErr('ERR_INVALID_STATE', 'ReadableStream is locked');
      }
      const reader = readableStream.getReader();
      let reading = false;
      const r = new Readable(Object.assign({}, options || {}, {
        read() {
          if (reading) return;
          reading = true;
          reader.read().then(({ value, done }) => {
            reading = false;
            if (r.destroyed) return;
            if (done) r.push(null);
            else r.push(value);
          }, (err) => {
            reading = false;
            r.destroy(err);
          });
        },
        destroy(err, cb) {
          reader.cancel(err).then(() => cb(err), () => cb(err));
        },
      }));
      return r;
    };

    Writable.toWeb = function toWeb(nodeWritable) {
      if (!nodeWritable || typeof nodeWritable.write !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "streamWritable" argument must be an instance of Writable.', TypeError);
      }
      if (nodeWritable.destroyed) {
        throw nodeErr('ERR_INVALID_STATE', 'The writable stream has already been destroyed.');
      }
      return new globalThis.WritableStream({
        write(chunk) {
          return new Promise((resolve, reject) => {
            let out = chunk;
            if (!nodeWritable.writableObjectMode && (
              out instanceof ArrayBuffer ||
              (typeof SharedArrayBuffer === 'function' && out instanceof SharedArrayBuffer)
            )) {
              out = Buffer.from(out);
            }
            let settled = false;
            let drained = false;
            const cleanup = () => {
              if (typeof nodeWritable.removeListener === 'function') {
                nodeWritable.removeListener('drain', onDrain);
                nodeWritable.removeListener('error', onErr);
              }
            };
            const finish = (err) => {
              if (settled) return;
              settled = true;
              cleanup();
              if (err) reject(err);
              else resolve();
            };
            const onDrain = () => { drained = true; finish(); };
            const onErr = (err) => finish(err);
            if (typeof nodeWritable.once === 'function') {
              nodeWritable.once('drain', onDrain);
              nodeWritable.once('error', onErr);
            }
            let ok;
            try {
              ok = nodeWritable.write(out, (err) => { if (err) finish(err); });
            } catch (err) {
              finish(err);
              return;
            }
            if (ok || drained) finish();
          });
        },
        close() {
          return new Promise((resolve, reject) => {
            if (nodeWritable.writableFinished) { resolve(); return; }
            const onErr = (e) => reject(e);
            nodeWritable.once('error', onErr);
            nodeWritable.end(() => {
              nodeWritable.removeListener('error', onErr);
              resolve();
            });
          });
        },
        abort(reason) {
          if (typeof nodeWritable.destroy === 'function') nodeWritable.destroy(reason);
        },
      });
    };

    Writable.fromWeb = function fromWeb(writableStream, options) {
      if (!writableStream || typeof writableStream.getWriter !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "writableStream" argument must be an instance of WritableStream.', TypeError);
      }
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (writableStream.locked) {
        throw nodeErr('ERR_INVALID_STATE', 'WritableStream is locked');
      }
      const writer = writableStream.getWriter();
      return new Writable(Object.assign({}, options || {}, {
        write(chunk, encoding, cb) {
          writer.write(chunk).then(() => cb(), (err) => cb(err));
        },
        final(cb) {
          writer.close().then(() => cb(), (err) => cb(err));
        },
        destroy(err, cb) {
          writer.abort(err).then(() => cb(err), () => cb(err));
        },
      }));
    };

    if (typeof Duplex.fromWeb !== 'function') {
      Duplex.fromWeb = function fromWeb(pair, options) {
        if (!pair || typeof pair !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair" argument must be of type object.', TypeError);
        }
        const { readable, writable } = pair;
        if (readable !== undefined && (!readable || typeof readable.getReader !== 'function')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair.readable" property must be an instance of ReadableStream.', TypeError);
        }
        if (writable !== undefined && (!writable || typeof writable.getWriter !== 'function')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair.writable" property must be an instance of WritableStream.', TypeError);
        }
        const r = readable ? Readable.fromWeb(readable, options) : null;
        const w = writable ? Writable.fromWeb(writable, options) : null;
        return Duplex.from({ readable: r || undefined, writable: w || undefined });
      };
    }

    Duplex.toWeb = function toWeb(nodeDuplex, options) {
      let readableType;
      if (options !== undefined && options !== null) {
        if (typeof options !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (options.type !== undefined) {
          if (typeof process !== 'undefined' && typeof process.emitWarning === 'function') {
            process.emitWarning(
              "Passing 'options.type' to Duplex.toWeb() is deprecated. Use 'options.readableType' instead.",
              'DeprecationWarning',
              'DEP0201'
            );
          }
          readableType = options.type;
        }
        if (options.readableType !== undefined) {
          readableType = options.readableType;
        }
      }
      return {
        readable: Readable.toWeb(nodeDuplex, readableType ? { type: readableType } : undefined),
        writable: Writable.toWeb(nodeDuplex),
      };
    };

    Duplex.fromWeb = function fromWeb(pair, options) {
      if (!pair || typeof pair !== 'object' || !pair.readable || !pair.writable) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "pair" argument must be an object with readable and writable Web Streams.', TypeError);
      }
      const reader = pair.readable.getReader();
      const writer = pair.writable.getWriter();
      let reading = false;
      const d = new Duplex(Object.assign({}, options || {}, {
        read() {
          if (reading) return;
          reading = true;
          reader.read().then(({ value, done }) => {
            reading = false;
            if (d.destroyed) return;
            if (done) d.push(null);
            else d.push(value);
          }, (err) => {
            reading = false;
            d.destroy(err);
          });
        },
        write(chunk, encoding, cb) {
          writer.write(chunk).then(() => cb(), (err) => cb(err));
        },
        final(cb) {
          writer.close().then(() => cb(), (err) => cb(err));
        },
        destroy(err, cb) {
          Promise.allSettled([reader.cancel(err), writer.abort(err)]).then(() => cb(err));
        },
      }));
      return d;
    };

    // 20f. Duplex.from & stream.compose & Readable.prototype.compose
    Duplex.from = function duplexFrom(body) {
      if (body instanceof Duplex) return body;
      if (body && typeof body === 'object' && ('readable' in body || 'writable' in body) && !(body instanceof Readable) && !(body instanceof Writable)) {
        const hasR = Boolean(body.readable);
        const hasW = Boolean(body.writable);
        if (hasR && hasW) {
          if (typeof body.readable.getReader === 'function' && typeof body.writable.getWriter === 'function') {
            return Duplex.fromWeb(body);
          }
          const r = body.readable;
          const w = body.writable;
          const d = new Duplex({
            objectMode: Boolean(r.readableObjectMode || w.writableObjectMode),
            readableObjectMode: Boolean(r.readableObjectMode),
            writableObjectMode: Boolean(w.writableObjectMode),
            read() { if (typeof r.resume === 'function') r.resume(); },
            write(chunk, enc, cb) { if (w.destroyed) { cb(); return; } w.write(chunk, enc, cb); },
            final(cb) { if (w.destroyed) { cb(); return; } w.end(cb); },
            destroy(err, cb) {
              if (typeof r.destroy === 'function') r.destroy(err);
              if (typeof w.destroy === 'function') w.destroy(err);
              cb(err);
            },
          });
          if (r.readable === false) d.readable = false;
          if (w.writable === false) d.writable = false;
          if (d.readable !== false) {
            r.on('data', (c) => { if (!d.push(c) && typeof r.pause === 'function') r.pause(); });
            r.once('end', () => d.push(null));
          }
          r.once('error', (e) => d.destroy(e));
          w.once('error', (e) => d.destroy(e));
          return d;
        }
        if (hasR) return Duplex.from(body.readable);
        if (hasW) return Duplex.from(body.writable);
      }
      if (typeof globalThis.Blob === 'function' && body instanceof globalThis.Blob) {
        const d = new Duplex({ objectMode: false, read() {}, write(_c, _e, cb) { cb(); } });
        d.writable = false;
        body.arrayBuffer().then((ab) => {
          if (ab.byteLength > 0) d.push(Buffer.from(ab));
          d.push(null);
        }, (e) => d.destroy(e));
        return d;
      }
      if (body && typeof body.getReader === 'function') {
        return Duplex.from(Readable.fromWeb(body));
      }
      if (body && typeof body.getWriter === 'function') {
        return Duplex.from(Writable.fromWeb(body));
      }
      if (typeof body === 'string' || Buffer.isBuffer(body) || body instanceof Uint8Array) {
        const d = new Duplex({ objectMode: false, read() {}, write(_c, _e, cb) { cb(); } });
        d.writable = false;
        d.push(body);
        d.push(null);
        return d;
      }
      if (body instanceof Readable) {
        const d = new Duplex({
          objectMode: body.readableObjectMode,
          read() { if (typeof body.resume === 'function') body.resume(); },
          write(_c, _e, cb) { cb(); },
          destroy(err, cb) { body.destroy(err); cb(err); },
        });
        d.writable = false;
        body.on('data', (c) => { if (!d.push(c)) body.pause(); });
        body.once('end', () => d.push(null));
        body.once('error', (e) => d.destroy(e));
        return d;
      }
      if (body instanceof Writable) {
        const d = new Duplex({
          objectMode: body.writableObjectMode,
          read() {},
          write(c, e, cb) { body.write(c, e, cb); },
          final(cb) { body.end(cb); },
          destroy(err, cb) { body.destroy(err); cb(err); },
        });
        d.readable = false;
        body.once('error', (e) => d.destroy(e));
        return d;
      }
      if (body && typeof body.then === 'function') {
        const d = new Duplex({ objectMode: true, read() {}, write(_c, _e, cb) { cb(); } });
        d.writable = false;
        body.then((val) => { if (val !== null && val !== undefined) d.push(val); d.push(null); }, (e) => d.destroy(e));
        return d;
      }
      if (typeof body === 'function') {
        const fnCtorName = body.constructor && body.constructor.name;
        const isGen = fnCtorName === 'GeneratorFunction' || fnCtorName === 'AsyncGeneratorFunction';
        const isAsyncFn = fnCtorName === 'AsyncFunction';
        if (!isGen && body.length === 0) {
          const ret = body();
          if (ret === undefined || ret === null) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected readable stream, iterable, or promise to be returned from function', TypeError);
          }
          return Duplex.from(ret);
        }
        const input = new PassThrough({ objectMode: true });
        input._deferDestroyOnReturn = true;
        const output = new PassThrough({ objectMode: true });
        let started = false;
        const start = () => {
          if (started) return;
          started = true;
          Promise.resolve().then(async () => {
            const res = await body(input);
            if (d._rejectNonUndefinedReturn && res !== undefined) {
              throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected undefined to be returned from async function', TypeError);
            }
            if (res != null && (typeof res[Symbol.asyncIterator] === 'function' || typeof res[Symbol.iterator] === 'function')) {
              for await (const item of res) output.write(item);
            } else if (res !== undefined && res !== null) {
              output.write(res);
            }
            output.end();
          }).catch((e) => {
            if (!d.destroyed) d.destroy(e);
            else if (!output.destroyed) output.destroy(e);
          });
        };
        const d = Duplex.from({ readable: output, writable: input });
        if (isAsyncFn && !isGen) {
          d._isAsyncSinkFn = true;
        }
        const origWrite = d.write.bind(d);
        d.write = function(...args) { start(); return origWrite(...args); };
        const origEnd = d.end.bind(d);
        d.end = function(...args) { start(); return origEnd(...args); };
        const origRead = d.read.bind(d);
        d.read = function(...args) { start(); return origRead(...args); };
        return d;
      }
      if (body && (typeof body[Symbol.asyncIterator] === 'function' || typeof body[Symbol.iterator] === 'function')) {
        return Duplex.from(Readable.from(body));
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "body" argument is not convertible to a Duplex stream.', TypeError);
    };

    stream.compose = function compose(...streams) {
      if (streams.length === 0) throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      if (streams.length === 1 && Array.isArray(streams[0])) streams = streams[0];
      if (streams.length === 0) throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      if (streams.length === 1) return Duplex.from(streams[0]);
      const stages = streams.map(s => {
        const st = Duplex.from(s);
        if (st && st._isAsyncSinkFn) st._rejectNonUndefinedReturn = true;
        return st;
      });
      for (let i = 0; i < stages.length; i++) {
        if (i < stages.length - 1 && stages[i].readable === false) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'streams[${i}]' is not readable`, TypeError);
        }
        if (i > 0 && stages[i].writable === false) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'streams[${i}]' is not writable`, TypeError);
        }
      }
      for (let i = 0; i < stages.length - 1; i++) {
        stages[i].pipe(stages[i + 1]);
      }
      const head = stages[0];
      const tail = stages[stages.length - 1];
      const isWritableHead = head.writable !== false;
      const isReadableTail = tail.readable !== false && !tail._isAsyncSinkFn;
      const composed = new Duplex({
        writable: isWritableHead,
        readableObjectMode: Boolean(tail.readableObjectMode),
        writableObjectMode: Boolean(head.writableObjectMode),
        read() { if (isReadableTail && typeof tail.resume === 'function') tail.resume(); },
        write(chunk, enc, cb) {
          if (isWritableHead && !head.destroyed) {
            head.write(chunk, enc, (err) => {
              if (err && err.code === 'ERR_STREAM_DESTROYED') {
                setImmediate(() => { if (!composed.destroyed) cb(err); else cb(); });
                return;
              }
              cb(err);
            });
          } else cb();
        },
        final(cb) {
          if (!isWritableHead) { cb(); return; }
          if (!isReadableTail && tail !== head) {
            let done = false;
            const finishDone = (err) => {
              if (done) return;
              done = true;
              tail.removeListener('finish', onTailDone);
              tail.removeListener('end', onTailDone);
              tail.removeListener('error', finishDone);
              cb(err);
            };
            const onTailDone = () => finishDone();
            tail.once('finish', onTailDone);
            if (tail._isAsyncSinkFn) tail.once('end', onTailDone);
            tail.once('error', finishDone);
            head.end();
          } else {
            head.end((err) => {
              if (err && err.code === 'ERR_STREAM_DESTROYED') {
                setImmediate(() => { if (!composed.destroyed) cb(err); else cb(); });
                return;
              }
              cb(err);
            });
          }
        },
        destroy(err, cb) {
          for (let i = 0; i < stages.length - 1; i++) {
            if (typeof stages[i].unpipe === 'function') stages[i].unpipe(stages[i + 1]);
          }
          for (let i = 0; i < stages.length; i++) {
            if (typeof stages[i].destroy === 'function' && !stages[i].destroyed) stages[i].destroy(err);
          }
          cb(err);
        },
      });
      if (!isWritableHead) composed.writable = false;
      if (!isReadableTail) composed.readable = false;
      if (isReadableTail) {
        tail.on('data', (c) => { if (!composed.push(c) && typeof tail.pause === 'function') tail.pause(); });
        tail.once('end', () => composed.push(null));
      } else {
        if (typeof tail.resume === 'function') tail.resume();
        tail.once('end', () => {
          if (!composed.readableEnded && !composed.destroyed) {
            composed.push(null);
            composed.resume();
          }
          if (!composed.writableEnded && !composed.destroyed) {
            composed.end();
          }
        });
        if (!isWritableHead) {
          tail.once('finish', () => {
            if (!composed.writableFinished) composed.emit('finish');
          });
        }
      }
      const onStageErr = (e) => {
        for (let i = 0; i < stages.length - 1; i++) {
          if (typeof stages[i].unpipe === 'function') stages[i].unpipe(stages[i + 1]);
        }
        if (!composed.destroyed) composed.destroy(e);
      };
      for (let i = 0; i < stages.length; i++) {
        stages[i].once('error', onStageErr);
      }
      return composed;
    };

    Readable.prototype.compose = function composeMethod(target, options) {
      if (options !== undefined && (options === null || typeof options !== 'object')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const s = stream.compose(this, target);
      if (options && options.signal) stream.addAbortSignal(options.signal, s);
      return s;
    };

    // 20g. Enhanced stream.finished & stream.promises.finished & stream.pipeline supporting AbortSignal, non-owned EventEmitters, Web Streams, and async iterable stages
    const origFinishedPromise = origFinishedPromiseDep !== undefined ? origFinishedPromiseDep : stream.promises.finished;
    const origPipelinePromise = origPipelinePromiseDep !== undefined ? origPipelinePromiseDep : stream.promises.pipeline;

    function makeStreamAbortError(signal) {
      const err = new Error('The operation was aborted');
      err.name = 'AbortError';
      err.code = 'ABORT_ERR';
      if (signal && signal.reason !== undefined) err.cause = signal.reason;
      return err;
    }

    function isWebStreamLike(s) {
      if (!s || typeof s !== 'object') return false;
      if (typeof s.on === 'function' && (typeof s.pipe === 'function' || typeof s.write === 'function')) return false;
      return Boolean(
        typeof s.getReader === 'function' ||
        typeof s.getWriter === 'function' ||
        (s.readable && typeof s.readable.getReader === 'function' && s.writable && typeof s.writable.getWriter === 'function')
      );
    }

    function isValidFinishedStream(s) {
      if (!s || (typeof s !== 'object' && typeof s !== 'function')) return false;
      if (isWebStreamLike(s)) return true;
      if (s instanceof stream.Stream) return true;
      return typeof s.on === 'function' && (
        typeof s.pipe === 'function' ||
        typeof s.write === 'function' ||
        typeof s.read === 'function' ||
        typeof s.destroy === 'function' ||
        typeof s.end === 'function' ||
        typeof s.resume === 'function' ||
        Boolean(s._readableState || s._writableState)
      );
    }

    function enhancedFinishedPromise(s, options) {
      if (!isValidFinishedStream(s)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream, ReadableStream, or WritableStream.', TypeError);
      }
      const opts = (options === undefined || options === null) ? {} : options;
      if (typeof opts !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (opts.cleanup !== undefined && typeof opts.cleanup !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.cleanup" property must be of type boolean.', TypeError);
      }
      const signal = opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      return enhancedFinishedPromiseInner(s, opts, signal);
    }

    async function enhancedFinishedPromiseInner(s, opts, signal) {
      if (signal && signal.aborted) {
        throw makeStreamAbortError(signal);
      }
      if (isWebStreamLike(s)) {
        const waits = [];
        if (s.readable && typeof s.readable.getReader === 'function' && opts.readable !== false) {
          waits.push(enhancedFinishedPromise(s.readable, { signal, readable: true, writable: false }));
        }
        if (s.writable && typeof s.writable.getWriter === 'function' && opts.writable !== false) {
          waits.push(enhancedFinishedPromise(s.writable, { signal, readable: false, writable: true }));
        }
        if (waits.length > 0) { await Promise.all(waits); return; }
        if (typeof s.getReader === 'function') {
          if (opts.readable === false) return;
          const reader = s.getReader();
          try {
            await new Promise((resolve, reject) => {
              const onAbort = () => reject(makeStreamAbortError(signal));
              if (signal) signal.addEventListener('abort', onAbort, { once: true });
              reader.closed.then(
                () => { if (signal) signal.removeEventListener('abort', onAbort); resolve(); },
                (err) => { if (signal) signal.removeEventListener('abort', onAbort); reject(err); }
              );
            });
          } finally {
            try { reader.releaseLock(); } catch {}
          }
          return;
        }
        if (typeof s.getWriter === 'function') {
          if (opts.writable === false) return;
          const writer = s.getWriter();
          try {
            await new Promise((resolve, reject) => {
              const onAbort = () => reject(makeStreamAbortError(signal));
              if (signal) signal.addEventListener('abort', onAbort, { once: true });
              writer.closed.then(
                () => { if (signal) signal.removeEventListener('abort', onAbort); resolve(); },
                (err) => { if (signal) signal.removeEventListener('abort', onAbort); reject(err); }
              );
            });
          } finally {
            try { writer.releaseLock(); } catch {}
          }
          return;
        }
      }
      const NetSocketCtor = builtins.net && builtins.net.Socket;
      const isNetSock = Boolean(NetSocketCtor && s instanceof NetSocketCtor);
      const isOwned = s instanceof stream.Stream && !isNetSock && s._h2Closed === undefined && !s._isHttpWireStream && (typeof s._read === 'function' || typeof s._write === 'function' || 'readableEnded' in s || 'writableFinished' in s);
      const neitherSide = opts.readable === false && opts.writable === false;
      if (isOwned && !signal && opts.error === undefined && !neitherSide) {
        try {
          return await origFinishedPromise(s, {
            readable: opts.readable,
            writable: opts.writable,
            cleanup: opts.cleanup,
          });
        } catch (err) {
          if (!err || (err.code !== 'ERR_HOME_UNSUPPORTED' && err.message !== 'Expected an owned Home stream' && err.message !== 'Expected a Readable or Writable')) throw err;
        }
      }
      if (!s || typeof s.on !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream.', TypeError);
      }
      return new Promise((resolve, reject) => {
        let settled = false;
        let ended = Boolean(s.readableEnded || (s._readableState && s._readableState.endEmitted));
        let finished = Boolean(s.writableFinished || (s._writableState && s._writableState.finished));
        const hasModernR = ('readable' in s || 'readableEnded' in s || Boolean(s._readableState));
        const hasModernW = ('writable' in s || 'writableFinished' in s || Boolean(s._writableState));
        const isLegacyStream = !hasModernR && !hasModernW;
        const wantR = opts.readable !== false && (hasModernR || isLegacyStream);
        const wantW = opts.writable !== false && hasModernW;
        const cleanup = () => {
          s.removeListener('end', onEnd);
          s.removeListener('finish', onFinish);
          s.removeListener('close', onClose);
          s.removeListener('error', onError);
          if (signal && typeof signal.removeEventListener === 'function') signal.removeEventListener('abort', onAbort);
        };
        const settle = (err) => {
          if (settled) return;
          settled = true;
          cleanup();
          if (err) reject(err);
          else resolve();
        };
        const checkDone = () => {
          if (opts.error !== false && s.errored) { settle(s.errored); return; }
          if (!wantR && !wantW && !(opts.readable === false && opts.writable === false)) return;
          if ((!wantR || ended) && (!wantW || finished)) settle();
        };
        const onEnd = () => { ended = true; checkDone(); };
        const onFinish = () => { finished = true; checkDone(); };
        const onError = (err) => { if (opts.error !== false) settle(err || nodeErr('ERR_STREAM_DESTROYED', 'Stream failed')); };
        const onClose = () => {
          const stateErrored = Boolean(
            (wantW && s._writableState && s._writableState.errored)
            || (wantR && s._readableState && s._readableState.errored)
          );
          if (stateErrored) {
            settle(opts.error === false ? undefined : nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close'));
            return;
          }
          if ((!wantR || ended) && (!wantW || finished)) settle();
          else settle(nodeErr('ERR_STREAM_PREMATURE_CLOSE', 'Premature close'));
        };
        const onAbort = () => settle(makeStreamAbortError(signal));
        if (signal && typeof signal.addEventListener === 'function') signal.addEventListener('abort', onAbort, { once: true });
        s.on('end', onEnd);
        s.on('finish', onFinish);
        s.on('error', onError);
        s.on('close', onClose);
        process.nextTick(() => {
          if (s.closed || s.destroyed) onClose();
          else checkDone();
        });
      });
    }

    function enhancedFinished(s, options, cb) {
      if (!isValidFinishedStream(s)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Stream, ReadableStream, or WritableStream.', TypeError);
      }
      if (arguments.length === 2) {
        cb = options;
        options = {};
      } else if (typeof options === 'function') {
        cb = options;
        options = {};
      } else if (options !== undefined && options !== null && typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      const opts = (options === undefined || options === null) ? {} : options;
      if (opts.cleanup !== undefined && typeof opts.cleanup !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.cleanup" property must be of type boolean.', TypeError);
      }
      const signal = opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      const ah = globalThis.__home_async_hooks_internal;
      const hooksActive = Boolean(ah && typeof ah.enabledHooksExist === 'function' && ah.enabledHooksExist());
      let hookAsyncId = 0;
      let hookTriggerId = 0;
      const regFrame = ah && typeof ah.captureFrame === 'function' ? ah.captureFrame() : null;
      const hasActiveAls = Boolean(regFrame && (regFrame instanceof Map ? regFrame.size > 0 : false));
      if (hooksActive) {
        hookAsyncId = ah.allocId();
        hookTriggerId = ah.executionAsyncId();
        ah.emitInit(hookAsyncId, 'STREAM_END_OF_STREAM', hookTriggerId, s);
      }
      let cancelled = false;
      let hookDestroyed = false;
      const invokeCb = (err) => {
        if (cancelled) {
          if (hooksActive && !hookDestroyed) {
            hookDestroyed = true;
            try { ah.emitDestroy(hookAsyncId); } catch {}
          }
          return;
        }
        if (hooksActive) {
          hookDestroyed = true;
          const cbArgs = err !== undefined ? [err] : [];
          try {
            ah.runWithScope(hookAsyncId, hookTriggerId, s, regFrame, cb, undefined, cbArgs);
          } finally {
            ah.emitDestroy(hookAsyncId);
          }
          return;
        }
        if (hasActiveAls && ah && typeof ah.swapFrame === 'function') {
          const prev = ah.swapFrame(regFrame);
          try {
            if (err !== undefined) cb(err);
            else cb();
          } finally {
            ah.swapFrame(prev);
          }
        } else {
          if (err !== undefined) cb(err);
          else cb();
        }
      };
      const NetSocketCtor = builtins.net && builtins.net.Socket;
      const isNetSock = Boolean(NetSocketCtor && s instanceof NetSocketCtor);
      const isOwned = s instanceof stream.Stream && !isNetSock && s._h2Closed === undefined && !s._isHttpWireStream && (typeof s._read === 'function' || typeof s._write === 'function' || 'readableEnded' in s || 'writableFinished' in s);
      const neitherSide = opts.readable === false && opts.writable === false;
      if (isOwned && !signal && opts.error === undefined && !neitherSide) {
        let usedDirect = false;
        try {
          origFinishedPromise(s, {
            readable: opts.readable,
            writable: opts.writable,
            cleanup: opts.cleanup,
          }, invokeCb);
          usedDirect = true;
        } catch (err) {
          if (!err || (err.code !== 'ERR_HOME_UNSUPPORTED' && err.message !== 'Expected an owned Home stream' && err.message !== 'Expected a Readable or Writable')) {
            queueMicrotask(() => invokeCb(err));
            usedDirect = true;
          }
        }
        if (usedDirect) return function cleanup() { cancelled = true; };
      }
      enhancedFinishedPromise(s, options).then(
        () => invokeCb(),
        (err) => invokeCb(err)
      );
      return function cleanup() { cancelled = true; };
    }

    function isPipelineOptionsObj(val) {
      if (!val || typeof val !== 'object') return false;
      if (val instanceof stream.Stream) return false;
      if (typeof val.on === 'function' || typeof val.pipe === 'function' || typeof val.write === 'function' || typeof val.read === 'function' || typeof val.end === 'function') return false;
      if (typeof val.then === 'function' || 'readable' in val || 'writable' in val) return false;
      if (typeof val[Symbol.asyncIterator] === 'function' || typeof val[Symbol.iterator] === 'function') return false;
      if (isWebStreamLike(val)) return false;
      return ('signal' in val || 'end' in val);
    }

    async function enhancedPipelinePromise(...args) {
      let opts = {};
      let stages = args.slice();
      const isSecondStageStreamOrFn = stages.length > 1 && (
        typeof stages[1] === 'function' ||
        (stages[1] && typeof stages[1] === 'object' && (
          stages[1] instanceof stream.Stream ||
          typeof stages[1].pipe === 'function' ||
          typeof stages[1].write === 'function' ||
          typeof stages[1].on === 'function' ||
          isWebStreamLike(stages[1]) ||
          'readable' in stages[1] || 'writable' in stages[1] ||
          typeof stages[1][Symbol.asyncIterator] === 'function' ||
          typeof stages[1][Symbol.iterator] === 'function'
        ))
      );
      if (Array.isArray(stages[0]) && stages.length <= 2 && !isSecondStageStreamOrFn) {
        if (stages.length > 1 && stages[1] !== undefined) {
          if (stages[1] === null || typeof stages[1] !== 'object') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
          }
          opts = stages[1];
        }
        stages = stages[0].slice();
      } else if (stages.length > 1 && isPipelineOptionsObj(stages[stages.length - 1])) {
        opts = stages.pop();
      }
      if (opts && opts.end !== undefined && typeof opts.end !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.end" property must be of type boolean.', TypeError);
      }
      const signal = opts && opts.signal;
      if (signal !== undefined && (signal === null || typeof signal !== 'object' || typeof signal.aborted !== 'boolean' || typeof signal.addEventListener !== 'function')) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError);
      }
      if (signal && signal.aborted) {
        throw makeStreamAbortError(signal);
      }
      if (stages.length === 0) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      }
      if (stages.length === 1) {
        const single = stages[0];
        if (typeof single === 'function') {
          return await single({ signal });
        }
        const d = (single instanceof stream.Stream) ? single : Duplex.from(single);
        if (typeof d.resume === 'function' && d.readable !== false) d.resume();
        return await enhancedFinishedPromise(d, opts);
      }
      for (let i = 1; i < stages.length; i++) {
        const dst = stages[i];
        if (dst && typeof dst === 'object' && (dst.destroyed || dst.closed)) {
          const pipeErr = nodeErr('ERR_STREAM_UNABLE_TO_PIPE', 'Cannot pipe to a closed or destroyed stream');
          for (let j = 0; j < stages.length; j++) {
            const st = stages[j];
            if (st && typeof st === 'object' && typeof st.destroy === 'function' && !st.destroyed) {
              if (typeof st.on === 'function') st.on('error', () => {});
              try { st.destroy(pipeErr); } catch {}
            }
          }
          throw pipeErr;
        }
      }
      const NetSocketCtor = builtins.net && builtins.net.Socket;
      const allOwned = !signal && opts.end === undefined && stages.every((s, idx) => {
        if (!s || s._h2Closed !== undefined || s._isHttpWireStream || (NetSocketCtor && s instanceof NetSocketCtor)) return false;
        if (globalThis.process && (s === globalThis.process.stdout || s === globalThis.process.stderr || s === globalThis.process.stdin)) return false;
        if (idx === 0) return (s instanceof Readable || s instanceof Duplex);
        if (idx === stages.length - 1) return (s instanceof Writable || s instanceof Duplex);
        return (s instanceof Duplex);
      });
      if (allOwned) {
        try {
          return await origPipelinePromise(...stages);
        } catch (err) {
          if (!err || (err.code !== 'ERR_HOME_UNSUPPORTED' && err.message !== 'Home pipeline requires owned Readable/Writable stages')) throw err;
        }
      }

      // General pipeline supporting async iterables, generator functions, Web Streams, options, and signal
      const converted = [];
      let finalResult;
      const lastStage = stages[stages.length - 1];
      const lastIsFn = typeof lastStage === 'function';
      const limit = lastIsFn ? stages.length - 1 : stages.length;

      for (let i = 0; i < limit; i++) {
        const st = stages[i];
        if (st instanceof stream.Stream || (st && typeof st.on === 'function' && (typeof st.pipe === 'function' || typeof st.write === 'function'))) {
          converted.push(st);
        } else if (isWebStreamLike(st)) {
          if (st.readable && st.writable) converted.push(Duplex.fromWeb(st));
          else if (typeof st.getReader === 'function') converted.push(Readable.fromWeb(st));
          else converted.push(Writable.fromWeb(st));
        } else if (typeof st === 'function') {
          if (i === 0) {
            const iter = st({ signal });
            if (iter && (typeof iter[Symbol.asyncIterator] === 'function' || typeof iter[Symbol.iterator] === 'function')) {
              converted.push(Readable.from(iter));
            } else if (iter instanceof stream.Stream || (iter && typeof iter.pipe === 'function')) {
              converted.push(iter);
            } else if (iter && typeof iter.then === 'function') {
              converted.push(Readable.from(iter.then((v) => v === undefined ? [] : [v])));
            } else {
              throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected readable stream, iterable, or promise to be returned from function', TypeError);
            }
          } else {
            converted.push(Duplex.from(st));
          }
        } else if (st !== null && st !== undefined && (typeof st[Symbol.asyncIterator] === 'function' || typeof st[Symbol.iterator] === 'function')) {
          const iterSource = (typeof st === 'string' || Buffer.isBuffer(st)) ? st[Symbol.iterator]() : st;
          converted.push(Readable.from(iterSource));
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'Invalid pipeline stage.', TypeError);
        }
      }

      const noopErr = () => {};
      const destroyedStages = new Set();
      const destroyAll = (err) => {
        for (const s of converted) {
          if (destroyedStages.has(s)) continue;
          destroyedStages.add(s);
          if (err && typeof s.on === 'function') s.on('error', noopErr);
          if (typeof s.close === 'function' && !(s instanceof Readable) && !(s instanceof Writable) && !(s instanceof Duplex)) {
            try { s.close(); } catch {}
          }
          if (typeof s.destroy === 'function') {
            if (!s.destroyed) s.destroy(err);
          } else if (typeof s.close === 'function') {
            try { s.close(); } catch {}
          }
        }
      };

      const isStdioDest = (st) => Boolean(globalThis.process && (st === globalThis.process.stdout || st === globalThis.process.stderr));

      for (let i = 0; i < converted.length - 1; i++) {
        const endOpt = (i === converted.length - 2 && (opts.end === false || isStdioDest(converted[i + 1]))) ? { end: false } : undefined;
        converted[i].pipe(converted[i + 1], endOpt);
      }

      if (lastIsFn) {
        const lastInput = converted[converted.length - 1];
        let stageInput = lastInput;
        let wrappedInput = null;
        if (stageInput && typeof stageInput[Symbol.asyncIterator] !== 'function' && typeof stageInput.on === 'function') {
          wrappedInput = new Readable({ objectMode: true });
          wrappedInput.on('error', noopErr);
          wrappedInput.wrap(stageInput);
          stageInput = wrappedInput;
        }
        let upstreamErr = null;
        const onUpErr = (err) => {
          if (!upstreamErr) upstreamErr = err;
          destroyAll(err);
        };
        const onSigAbort = () => {
          const abortErr = makeStreamAbortError(signal);
          if (!upstreamErr) upstreamErr = abortErr;
          destroyAll(abortErr);
        };
        for (const s of converted) s.on('error', onUpErr);
        if (signal) {
          signal.addEventListener('abort', onSigAbort, { once: true });
          for (const s of converted) stream.addAbortSignal(signal, s);
        }
        try {
          finalResult = await lastStage(stageInput, { signal });
          if (finalResult && typeof finalResult === 'object') {
            if (typeof finalResult[Symbol.asyncIterator] === 'function') {
              for await (const _ of finalResult) {}
              finalResult = undefined;
            } else if (typeof finalResult[Symbol.iterator] === 'function' && !Array.isArray(finalResult) && !ArrayBuffer.isView(finalResult) && typeof finalResult.next === 'function') {
              for (const _ of finalResult) {}
              finalResult = undefined;
            }
          }
          if (!upstreamErr && signal && signal.aborted) {
            upstreamErr = makeStreamAbortError(signal);
          }
          if (!upstreamErr) {
            for (const s of converted) {
              if (s && s.errored) { upstreamErr = s.errored; break; }
            }
          }
          if (upstreamErr) throw upstreamErr;
          destroyAll();
          return finalResult;
        } catch (err) {
          destroyAll(err);
          throw err;
        } finally {
          if (signal && typeof signal.removeEventListener === 'function') {
            try { signal.removeEventListener('abort', onSigAbort); } catch {}
          }
          for (const s of converted) {
            s.removeListener('error', onUpErr);
            if (typeof s.on === 'function') s.on('error', noopErr);
          }
          if (wrappedInput && !wrappedInput.destroyed) {
            try { wrappedInput.destroy(); } catch {}
          }
        }
      }

      if (signal) {
        for (const s of converted) stream.addAbortSignal(signal, s);
      }

      const waiters = converted.map((s, idx) => {
        const wantR = idx < converted.length - 1;
        const wantW = idx > 0 && !(idx === converted.length - 1 && (opts.end === false || isStdioDest(s)));
        if (!wantR && !wantW) return Promise.resolve();
        const passSignal = signal && !(s instanceof stream.Stream) ? signal : undefined;
        return enhancedFinishedPromise(s, {
          readable: wantR,
          writable: wantW,
          signal: passSignal,
        });
      });
      if (signal) {
        let firstErr = null;
        let realErr = null;
        const isAbortLike = (e) => e && (e.code === 'ABORT_ERR' || e.name === 'AbortError' || e.code === 'ERR_STREAM_PREMATURE_CLOSE');
        const settled = await Promise.allSettled(waiters.map((p) => p.catch((err) => {
          if (!firstErr) firstErr = err;
          if (!realErr && !isAbortLike(err)) realErr = err;
          destroyAll(err);
          throw err;
        })));
        if (realErr) throw realErr;
        if (firstErr) {
          if (signal.aborted && firstErr.code === 'ERR_STREAM_PREMATURE_CLOSE') {
            throw makeStreamAbortError(signal);
          }
          throw firstErr;
        }
        for (const r of settled) {
          if (r.status === 'rejected') throw r.reason;
        }
        return undefined;
      }
      try {
        await Promise.all(waiters);
      } catch (err) {
        destroyAll(err);
        throw err;
      }
      return undefined;
    }

    function enhancedPipeline(...args) {
      const cb = args.pop();
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
      const isSingleArrayCall = Array.isArray(args[0]) && (args.length === 1 || (args.length === 2 && isPipelineOptionsObj(args[1])));
      let seq = isSingleArrayCall ? args[0].slice() : args.slice();
      if (!isSingleArrayCall && seq.length < 2) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      }
      if (isSingleArrayCall && seq.length === 0) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "streams" argument must be specified', TypeError);
      }
      const lastIdx = seq.length - 1;
      const lastStage = lastIdx >= 0 ? seq[lastIdx] : null;
      if (typeof lastStage === 'function' && lastStage.constructor && lastStage.constructor.name === 'GeneratorFunction') {
        throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected AsyncIterable to be returned from function', TypeError);
      }
      for (let i = 0; i < seq.length; i++) {
        const st = seq[i];
        if (typeof st !== 'function') continue;
        const cname = st.constructor && st.constructor.name;
        if (cname === 'AsyncFunction' || cname === 'AsyncGeneratorFunction' || cname === 'GeneratorFunction') continue;
        // Plain sync function: validate return value synchronously (does not destroy sibling streams on throw)
        const ret = i === 0 ? st({}) : st(seq[i - 1]);
        const isIter = ret !== null && ret !== undefined && (typeof ret[Symbol.asyncIterator] === 'function' || typeof ret[Symbol.iterator] === 'function');
        const thenFn = (ret !== null && (typeof ret === 'object' || typeof ret === 'function')) ? ret.then : undefined;
        const isPromise = typeof thenFn === 'function';
        const isStrm = ret instanceof stream.Stream || (ret !== null && typeof ret === 'object' && (typeof ret.pipe === 'function' || typeof ret.write === 'function'));
        const isWritableStrm = ret !== null && typeof ret === 'object' && typeof ret.write === 'function';
        const wrappedRet = isPromise ? new Promise((resolve, reject) => {
          try { thenFn.call(ret, resolve, reject); } catch (e) { reject(e); }
        }) : ret;
        if (i === lastIdx) {
          if (!isPromise && !isIter && !isStrm) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected AsyncIterable or Promise to be returned from function', TypeError);
          }
          seq[i] = isWritableStrm ? ret : () => wrappedRet;
        } else {
          if (!isIter && !isPromise && !isStrm) {
            throw nodeErr('ERR_INVALID_RETURN_VALUE', 'Expected readable stream, iterable, or promise to be returned from function', TypeError);
          }
          seq[i] = isStrm ? ret : (i === 0 ? Readable.from(isIter ? ret : wrappedRet.then((v) => (v === undefined ? [] : [v]))) : Duplex.from(wrappedRet));
        }
      }
      if (typeof lastStage === 'function' && lastStage.constructor && lastStage.constructor.name === 'AsyncGeneratorFunction') {
        const lastStream = Duplex.from(lastStage);
        seq[lastIdx] = lastStream;
        const callArgs = isSingleArrayCall ? [seq, ...args.slice(1)] : seq;
        enhancedPipelinePromise(...callArgs).then((res) => cb(undefined, res), (err) => cb(err));
        return lastStream;
      }
      const finalArgs = isSingleArrayCall ? [seq, ...args.slice(1)] : seq;
      enhancedPipelinePromise(...finalArgs).then((res) => cb(undefined, res), (err) => cb(err));
      return seq[seq.length - 1];
    }

    try {
      Object.defineProperty(enhancedFinished, 'name', { value: 'finished', configurable: true });
      Object.defineProperty(enhancedPipeline, 'name', { value: 'pipeline', configurable: true });
      Object.defineProperty(enhancedFinishedPromise, 'name', { value: 'finished', configurable: true });
      Object.defineProperty(enhancedPipelinePromise, 'name', { value: 'pipeline', configurable: true });
    } catch {}
    stream.finished = enhancedFinished;
    {
      const destroyStreamHelper = function destroy(s, err) {
        if (!s || typeof s !== 'object') return s;
        let destroyErr = err;
        if (destroyErr === undefined) {
          const hasReadable = typeof s.readableEnded === 'boolean' || typeof s.complete === 'boolean';
          const hasWritable = typeof s.writableFinished === 'boolean';
          const readableDone = !hasReadable || (typeof s.readableEnded === 'boolean' ? s.readableEnded : Boolean(s.complete));
          const writableDone = !hasWritable || Boolean(s.writableFinished);
          const alreadyDone = (hasReadable || hasWritable) && readableDone && writableDone;
          if (!alreadyDone) {
            destroyErr = new Error('The operation was aborted');
            destroyErr.name = 'AbortError';
            destroyErr.code = 'ABORT_ERR';
          }
        }
        const isServerReq = Boolean(s.headers && s.rawHeaders && typeof s.setTimeout === 'function' && s.socket);
        if (isServerReq) {
          s.socket = null;
          if (typeof s.destroy === 'function') s.destroy(destroyErr);
        } else if (typeof s.destroy === 'function') {
          s.destroy(destroyErr);
        } else if (typeof s.abort === 'function') {
          s.abort(destroyErr);
        } else if (typeof s.close === 'function') {
          s.close();
        }
        return s;
      };
      stream.destroy = destroyStreamHelper;
      if (stream.Stream) {
        stream.Stream.destroy = destroyStreamHelper;
      }
    }
    stream.pipeline = enhancedPipeline;
    const _kPromisifyCustom = Symbol.for('nodejs.util.promisify.custom');
    enhancedFinished[_kPromisifyCustom] = enhancedFinishedPromise;
    enhancedPipeline[_kPromisifyCustom] = enhancedPipelinePromise;
    stream.promises.finished = enhancedFinishedPromise;
    stream.promises.pipeline = enhancedPipelinePromise;
    if (builtins['node:stream'] && builtins['node:stream'] !== stream) {
      builtins['node:stream'].finished = enhancedFinished;
      builtins['node:stream'].pipeline = enhancedPipeline;
      if (builtins['node:stream'].promises) {
        builtins['node:stream'].promises.finished = enhancedFinishedPromise;
        builtins['node:stream'].promises.pipeline = enhancedPipelinePromise;
      }
    }
    const _spKeys = ['stream/promises', 'node:stream/promises'];
    for (let _si = 0; _si < _spKeys.length; _si++) {
      const spKey = _spKeys[_si];
      if (builtins[spKey]) {
        builtins[spKey].finished = enhancedFinishedPromise;
        builtins[spKey].pipeline = enhancedPipelinePromise;
      }
    }
};
