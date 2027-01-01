// Lazy-loaded node:worker_threads (Worker, MessageChannel, MessagePort, locks, envData).
globalThis.__home_tool_init_worker_threads = function(deps) {
  'use strict';
  const { builtins, Buffer, eventsApi, argError, urlApi, childProcess, cryptoApi, formatReceivedType, ensureCryptoExt } = deps;
  const nodeErr = (code, msg, Ctor = Error) => {
    const e = new Ctor(msg);
    e.code = code;
    return e;
  };
  // ---- node:worker_threads & worker_threads (#1040) ----
  if (!builtins['node:worker_threads'] || typeof builtins['node:worker_threads'].Worker !== 'function') {
    const EventEmitterCls = eventsApi.EventEmitter;
    const envDataMap = new Map();
    const untransferable = new WeakSet();
    const uncloneable = new WeakSet();
    const SHARE_ENV = Symbol.for('nodejs.worker_threads.SHARE_ENV');
    const IPC_PREFIX = '__HOME_WT_MSG__:';
    const isSubWorkerInit = Boolean(globalThis.process && globalThis.process.env && globalThis.process.env.HOME_WORKER_THREAD_ID);
    let nextThreadId = isSubWorkerInit ? ((Number(globalThis.process.env.HOME_WORKER_THREAD_ID) || 1) + 1) : 1;
    const activeWorkers = new Set();
    let workerExitHookInstalled = false;
    function installWorkerExitHook() {
      if (workerExitHookInstalled || !globalThis.process || typeof globalThis.process.on !== 'function') return;
      workerExitHookInstalled = true;
      globalThis.process.on('exit', () => {
        for (const w of activeWorkers) {
          w._exitingParent = true;
          w._terminated = true;
          if (w._child && typeof w._child.kill === 'function') {
            try { w._child.kill('SIGKILL'); } catch {}
          }
        }
        activeWorkers.clear();
      });
    }
    function encodeWorkerVal(val, state) {
      if (val === undefined) return { __home_wt: 'undef' };
      if (val === null || typeof val !== 'object') return val;
      if (!state) state = { map: new Map(), nextId: 1 };
      const existingId = state.map.get(val);
      if (existingId !== undefined) return { __home_wt: 'ref', id: existingId };
      if (val instanceof ArrayBuffer) {
        const id = state.nextId++;
        state.map.set(val, id);
        return { __home_wt: 'ab', id, d: Buffer.from(new Uint8Array(val)).toString('base64') };
      }
      if (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer) {
        const id = state.nextId++;
        state.map.set(val, id);
        return { __home_wt: 'sab', id, d: Buffer.from(new Uint8Array(val)).toString('base64') };
      }
      if (typeof WebAssembly === 'object' && WebAssembly && typeof WebAssembly.Memory === 'function' && val instanceof WebAssembly.Memory) {
        const id = state.nextId++;
        state.map.set(val, id);
        if (typeof SharedArrayBuffer === 'function' && val.buffer instanceof SharedArrayBuffer) {
          return { __home_wt: 'wasm_mem', id, shared: true, initial: Math.max(1, val.buffer.byteLength >>> 16), d: Buffer.from(new Uint8Array(val.buffer)).toString('base64') };
        }
        const err = new Error('Cannot serialize non-shared WebAssembly.Memory');
        err.name = 'DataCloneError';
        throw err;
      }
      if (val instanceof Map) {
        const id = state.nextId++;
        state.map.set(val, id);
        const entries = [];
        for (const [k, v] of val.entries()) {
          entries.push([encodeWorkerVal(k, state), encodeWorkerVal(v, state)]);
        }
        return { __home_wt: 'map', id, entries };
      }
      if (val instanceof Set) {
        const id = state.nextId++;
        state.map.set(val, id);
        const values = [];
        for (const v of val.values()) {
          values.push(encodeWorkerVal(v, state));
        }
        return { __home_wt: 'set', id, values };
      }
      if (val instanceof CryptoKey || val[Symbol.toStringTag] === 'CryptoKey') {
        const id = state.nextId++;
        state.map.set(val, id);
        const internals = {};
        for (const ik of ['_raw', '_priv', '_pub', '_namedCurve', '_jwk', '_modulusLength', '_publicExponent', '_hash']) {
          if (val[ik] !== undefined) {
            const iv = val[ik];
            if (iv instanceof Uint8Array || Buffer.isBuffer(iv)) {
              internals[ik] = { __u8: Buffer.from(iv.buffer, iv.byteOffset, iv.byteLength).toString('base64') };
            } else if (iv instanceof ArrayBuffer) {
              internals[ik] = { __ab: Buffer.from(new Uint8Array(iv)).toString('base64') };
            } else {
              internals[ik] = encodeWorkerVal(iv, state);
            }
          }
        }
        return {
          __home_wt: 'cryptokey',
          id,
          type: val.type,
          extractable: val.extractable,
          algorithm: encodeWorkerVal(val.algorithm, state),
          usages: Array.isArray(val.usages) ? val.usages.slice() : [],
          internals,
        };
      }
      if (val[Symbol.toStringTag] === 'FileHandle') {
        const id = state.nextId++;
        state.map.set(val, id);
        return {
          __home_wt: 'filehandle',
          id,
          path: val._transferredPath !== undefined ? val._transferredPath : val._path,
        };
      }
      if (Array.isArray(val)) {
        const id = state.nextId++;
        state.map.set(val, id);
        return val.map((item) => encodeWorkerVal(item, state));
      }
      const proto = Object.getPrototypeOf(val);
      if (proto === Object.prototype || proto === null) {
        const id = state.nextId++;
        state.map.set(val, id);
        const out = {};
        for (const k of Object.keys(val)) {
          out[k] = encodeWorkerVal(val[k], state);
        }
        return out;
      }
      return val;
    }
    function decodeWorkerVal(val, refs) {
      if (!val || typeof val !== 'object') return val;
      if (!refs) refs = new Map();
      if (val.__home_wt === 'undef' && Object.keys(val).length === 1) return undefined;
      if (val.__home_wt === 'ref' && typeof val.id === 'number') {
        return refs.has(val.id) ? refs.get(val.id) : undefined;
      }
      if (val.__home_wt === 'ab' && typeof val.d === 'string') {
        const buf = Buffer.from(val.d, 'base64');
        const ab = new ArrayBuffer(buf.length);
        new Uint8Array(ab).set(buf);
        if (typeof val.id === 'number') refs.set(val.id, ab);
        return ab;
      }
      if (val.__home_wt === 'sab' && typeof val.d === 'string' && typeof SharedArrayBuffer === 'function') {
        const buf = Buffer.from(val.d, 'base64');
        const sab = new SharedArrayBuffer(buf.length);
        new Uint8Array(sab).set(buf);
        if (typeof val.id === 'number') refs.set(val.id, sab);
        return sab;
      }
      if (val.__home_wt === 'wasm_mem' && val.shared && typeof WebAssembly === 'object' && WebAssembly && typeof WebAssembly.Memory === 'function') {
        const pages = Math.max(1, val.initial || 1);
        const mem = new WebAssembly.Memory({ initial: pages, maximum: Math.max(pages, 16), shared: true });
        if (typeof val.d === 'string') {
          const buf = Buffer.from(val.d, 'base64');
          new Uint8Array(mem.buffer).set(buf.subarray(0, mem.buffer.byteLength));
        }
        if (typeof val.id === 'number') refs.set(val.id, mem);
        return mem;
      }
      if (val.__home_wt === 'map' && Array.isArray(val.entries)) {
        const m = new Map();
        if (typeof val.id === 'number') refs.set(val.id, m);
        for (let i = 0; i < val.entries.length; i++) {
          const pair = val.entries[i];
          m.set(decodeWorkerVal(pair[0], refs), decodeWorkerVal(pair[1], refs));
        }
        return m;
      }
      if (val.__home_wt === 'set' && Array.isArray(val.values)) {
        const s = new Set();
        if (typeof val.id === 'number') refs.set(val.id, s);
        for (let i = 0; i < val.values.length; i++) {
          s.add(decodeWorkerVal(val.values[i], refs));
        }
        return s;
      }
      if (val.__home_wt === 'cryptokey') {
        const internals = {};
        if (val.internals && typeof val.internals === 'object') {
          for (const ik of Object.keys(val.internals)) {
            const iv = val.internals[ik];
            if (iv && typeof iv === 'object' && typeof iv.__u8 === 'string') {
              const b = Buffer.from(iv.__u8, 'base64');
              internals[ik] = new Uint8Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
            } else if (iv && typeof iv === 'object' && typeof iv.__ab === 'string') {
              const b = Buffer.from(iv.__ab, 'base64');
              internals[ik] = b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
            } else {
              internals[ik] = decodeWorkerVal(iv, refs);
            }
          }
        }
        ensureCryptoExt();
        const ck = cryptoApi._makeCryptoKey(val.type, val.extractable, decodeWorkerVal(val.algorithm, refs), val.usages, internals);
        if (typeof val.id === 'number') refs.set(val.id, ck);
        return ck;
      }
      if (val.__home_wt === 'filehandle' && typeof val.path === 'string') {
        const fsMod = builtins['node:fs'] || builtins.fs;
        if (fsMod && typeof fsMod.openSync === 'function' && fsMod.promises && typeof fsMod.promises._wrapFd === 'function') {
          const fd = fsMod.openSync(val.path, 'r');
          const fh = fsMod.promises._wrapFd(fd, val.path);
          if (typeof val.id === 'number') refs.set(val.id, fh);
          return fh;
        }
        return val;
      }
      if (Array.isArray(val)) {
        for (let i = 0; i < val.length; i++) val[i] = decodeWorkerVal(val[i], refs);
        return val;
      }
      const keys = Object.keys(val);
      for (let i = 0; i < keys.length; i++) {
        val[keys[i]] = decodeWorkerVal(val[keys[i]], refs);
      }
      return val;
    }
    function encodeWorkerMsg(val) {
      if (val === undefined) return '__HOME_UNDEFINED__';
      return JSON.stringify(encodeWorkerVal(val));
    }
    function decodeWorkerMsg(rawPayload) {
      if (rawPayload === '__HOME_UNDEFINED__') return undefined;
      return decodeWorkerVal(JSON.parse(rawPayload));
    }

    function assertCloneable(value, seen) {
      if (!value || (typeof value !== 'object' && typeof value !== 'function')) return;
      if (uncloneable.has(value)) {
        const err = new Error('Cannot clone object of unsupported type.');
        err.name = 'DataCloneError';
        err.code = 25;
        throw err;
      }
      if (!seen) seen = new Set();
      if (seen.has(value)) return;
      seen.add(value);
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length; i++) assertCloneable(value[i], seen);
      } else if (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null) {
        for (const k of Object.keys(value)) assertCloneable(value[k], seen);
      }
    }

    function containsCryptoKey(value, seen) {
      if (!value || typeof value !== 'object') return false;
      if (value instanceof CryptoKey || value[Symbol.toStringTag] === 'CryptoKey') return true;
      if (!seen) seen = new Set();
      if (seen.has(value)) return false;
      seen.add(value);
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length; i++) if (containsCryptoKey(value[i], seen)) return true;
        return false;
      }
      const proto = Object.getPrototypeOf(value);
      if (proto === Object.prototype || proto === null) {
        for (const k of Object.keys(value)) if (containsCryptoKey(value[k], seen)) return true;
      }
      return false;
    }

    function containsWasmModule(value, seen) {
      if (!value || typeof value !== 'object' || typeof WebAssembly !== 'object' || !WebAssembly) return false;
      if (typeof WebAssembly.Module === 'function' && value instanceof WebAssembly.Module) return true;
      if (typeof WebAssembly.Memory === 'function' && value instanceof WebAssembly.Memory && typeof SharedArrayBuffer === 'function' && value.buffer instanceof SharedArrayBuffer) return true;
      if (!seen) seen = new Set();
      if (seen.has(value)) return false;
      seen.add(value);
      if (Array.isArray(value)) {
        for (let i = 0; i < value.length; i++) if (containsWasmModule(value[i], seen)) return true;
        return false;
      }
      const proto = Object.getPrototypeOf(value);
      if (proto === Object.prototype || proto === null) {
        for (const k of Object.keys(value)) if (containsWasmModule(value[k], seen)) return true;
      }
      return false;
    }

    function clonePreservingWasm(value, seen) {
      if (!value || typeof value !== 'object') return value;
      if (typeof WebAssembly === 'object' && WebAssembly && typeof WebAssembly.Module === 'function' && value instanceof WebAssembly.Module) return value;
      if (typeof WebAssembly === 'object' && WebAssembly && typeof WebAssembly.Memory === 'function' && value instanceof WebAssembly.Memory && typeof SharedArrayBuffer === 'function' && value.buffer instanceof SharedArrayBuffer) return value;
      if (!seen) seen = new Map();
      if (seen.has(value)) return seen.get(value);
      if (Array.isArray(value)) {
        const out = new Array(value.length);
        seen.set(value, out);
        for (let i = 0; i < value.length; i++) out[i] = clonePreservingWasm(value[i], seen);
        return out;
      }
      const proto = Object.getPrototypeOf(value);
      if (proto === Object.prototype || proto === null) {
        const out = proto === null ? Object.create(null) : {};
        seen.set(value, out);
        for (const k of Object.keys(value)) out[k] = clonePreservingWasm(value[k], seen);
        return out;
      }
      if (typeof globalThis.structuredClone === 'function') {
        try { return globalThis.structuredClone(value); } catch {}
      }
      return value;
    }

    function cloneMessage(value) {
      assertCloneable(value);
      if (value instanceof ArrayBuffer) return value.slice(0);
      if (typeof SharedArrayBuffer === 'function' && value instanceof SharedArrayBuffer) return value;
      if (containsWasmModule(value)) return clonePreservingWasm(value);
      if (containsCryptoKey(value)) {
        return decodeWorkerVal(encodeWorkerVal(value));
      }
      if (typeof globalThis.structuredClone === 'function') {
        try { return globalThis.structuredClone(value); } catch {}
      }
      if (value === undefined || value === null || typeof value !== 'object') return value;
      try { return JSON.parse(JSON.stringify(value)); } catch { return value; }
    }

    const kInternalPort = Symbol('kInternalPort');
    function WorkerMessagePort(token, onSend) {
      if (!new.target || token !== kInternalPort) {
        const err = new TypeError('Illegal constructor');
        err.code = 'ERR_CONSTRUCT_CALL_INVALID';
        throw err;
      }
      EventEmitterCls.call(this);
      this._peer = null;
      this._onSend = typeof onSend === 'function' ? onSend : null;
      this._queue = [];
      this._closed = false;
      this._started = false;
      this._refd = true;
      this.onmessage = null;
      this.onmessageerror = null;
    }
    Object.setPrototypeOf(WorkerMessagePort.prototype, EventEmitterCls.prototype);
    Object.setPrototypeOf(WorkerMessagePort, EventEmitterCls);
    WorkerMessagePort.prototype.postMessage = function postMessage(value, transferList) {
      if (transferList !== undefined) {
        if (!Array.isArray(transferList)) {
          const err = new TypeError('The "transferList" argument must be an instance of Array.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        const seenBufs = new Set();
        for (let i = 0; i < transferList.length; i++) {
          const item = transferList[i];
          if (item && typeof item === 'object' && untransferable.has(item)) {
            const err = new Error('Cannot transfer object of unsupported type.');
            err.name = 'DataCloneError';
            err.code = 25;
            throw err;
          }
          if (item instanceof ArrayBuffer) {
            if (seenBufs.has(item)) {
              const err = new Error('Found duplicate ArrayBuffer in transferList');
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            seenBufs.add(item);
          }
        }
      }
      if (this._closed) return;
      const cloned = cloneMessage(value);
      if (this._onSend) {
        this._onSend(cloned);
        return;
      }
      if (!this._peer || this._peer._closed) return;
      const peer = this._peer;
      peer._queue.push(cloned);
      if (peer._started || peer.listenerCount('message') > 0 || typeof peer.onmessage === 'function') {
        queueMicrotask(() => peer._drain());
      }
    };
    WorkerMessagePort.prototype._enqueue = function _enqueue(value) {
      if (this._closed) return;
      this._queue.push(value);
      if (this._started || this.listenerCount('message') > 0 || typeof this.onmessage === 'function') {
        queueMicrotask(() => this._drain());
      }
    };
    WorkerMessagePort.prototype._drain = function _drain() {
      if (this._closed) return;
      while (this._queue.length > 0 && (this._started || this.listenerCount('message') > 0 || typeof this.onmessage === 'function')) {
        const msg = this._queue.shift();
        if (typeof this.onmessage === 'function') this.onmessage({ data: msg });
        this.emit('message', msg);
      }
      if (typeof this._onDrainComplete === 'function') this._onDrainComplete();
    };
    WorkerMessagePort.prototype.start = function start() {
      this._started = true;
      this._explicitStart = true;
      queueMicrotask(() => this._drain());
    };
    Object.defineProperty(WorkerMessagePort.prototype, 'onmessage', {
      configurable: true,
      enumerable: true,
      get() { return this._onmessage || null; },
      set(fn) {
        this._onmessage = typeof fn === 'function' ? fn : null;
        if (this._onmessage) {
          this._started = true;
          queueMicrotask(() => this._drain());
        }
      },
    });
    WorkerMessagePort.prototype.close = function close() {
      if (this._closed) return;
      this._closed = true;
      if (typeof this._onDrainComplete === 'function') this._onDrainComplete();
      queueMicrotask(() => this.emit('close'));
    };
    WorkerMessagePort.prototype.ref = function ref() { this._refd = true; return this; };
    WorkerMessagePort.prototype.unref = function unref() { this._refd = false; return this; };
    WorkerMessagePort.prototype.on = function on(ev, fn) {
      EventEmitterCls.prototype.on.call(this, ev, fn);
      if (ev === 'message') { this._started = true; queueMicrotask(() => this._drain()); }
      return this;
    };
    WorkerMessagePort.prototype.once = function once(ev, fn) {
      EventEmitterCls.prototype.once.call(this, ev, fn);
      if (ev === 'message') { this._started = true; queueMicrotask(() => this._drain()); }
      return this;
    };
    WorkerMessagePort.prototype.addListener = function addListener(ev, fn) { return this.on(ev, fn); };
    WorkerMessagePort.prototype.addEventListener = function addEventListener(ev, fn, opts) {
      if (typeof fn !== 'function') return;
      const wrapped = ev === 'message' ? (data) => fn.call(this, { type: 'message', data }) : fn;
      fn.__wtWrapped = wrapped;
      if (opts && opts.once) this.once(ev, wrapped);
      else this.on(ev, wrapped);
    };
    WorkerMessagePort.prototype.removeEventListener = function removeEventListener(ev, fn) {
      if (typeof fn !== 'function') return;
      this.removeListener(ev, fn.__wtWrapped || fn);
    };
    WorkerMessagePort.prototype[Symbol.dispose] = function() { this.close(); };

    function WorkerMessageChannel() {
      if (!new.target) {
        const err = new TypeError("Class constructor MessageChannel cannot be invoked without 'new'");
        err.code = 'ERR_CONSTRUCT_CALL_REQUIRED';
        throw err;
      }
      this.port1 = new WorkerMessagePort(kInternalPort);
      this.port2 = new WorkerMessagePort(kInternalPort);
      this.port1._peer = this.port2;
      this.port2._peer = this.port1;
    }

    function receiveMessageOnPort(port) {
      if (!(port instanceof WorkerMessagePort) && !(typeof globalThis.MessagePort === 'function' && port instanceof globalThis.MessagePort)) {
        const err = new TypeError('The "port" argument must be a MessagePort instance');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      if (Array.isArray(port._queue)) {
        if (port._queue.length === 0) return undefined;
        return { message: port._queue.shift() };
      }
      const kRecv = Symbol.for('home.messagePort.receiveSync');
      if (typeof port[kRecv] === 'function') {
        return port[kRecv]();
      }
      return undefined;
    }

    class Worker extends EventEmitterCls {
      constructor(filename, options = {}) {
        super();
        if (typeof filename !== 'string' && !(filename instanceof URL)) {
          const err = new TypeError('The "filename" argument must be of type string or an instance of URL.' + formatReceivedType(filename));
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          const err = new TypeError('The "options" argument must be of type object.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        if (options.argv !== undefined && !Array.isArray(options.argv)) {
          const err = new TypeError('The "options.argv" property must be of type Array.');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        this.threadId = nextThreadId++;
        this.resourceLimits = Object.assign({}, options.resourceLimits || {});
        this.performance = {
          eventLoopUtilization() { return { idle: 0, active: 0, utilization: 0 }; },
        };
        const streamMod = builtins && builtins.stream;
        this.stdin = options.stdin && streamMod && typeof streamMod.Writable === 'function'
          ? new streamMod.Writable({ write(_c, _e, cb) { cb(); } })
          : null;
        this.stdout = options.stdout && streamMod && typeof streamMod.Readable === 'function'
          ? new streamMod.Readable({ read() {} })
          : null;
        this.stderr = options.stderr && streamMod && typeof streamMod.Readable === 'function'
          ? new streamMod.Readable({ read() {} })
          : null;
        this._terminated = false;
        this._exitingParent = false;
        this._exitCode = null;
        this._child = null;
        this._refd = true;
        this._pendingMessages = [];
        this._started = false;
        const alsCtor = builtins && builtins.async_hooks && builtins.async_hooks.AsyncLocalStorage;
        const workerAlsRun = (alsCtor && typeof alsCtor.snapshot === 'function') ? alsCtor.snapshot() : null;
        const emitInWorkerCtx = (...evArgs) => (workerAlsRun ? workerAlsRun(() => this.emit(...evArgs)) : this.emit(...evArgs));
        this._emitInWorkerCtx = emitInWorkerCtx;
        installWorkerExitHook();
        if (globalThis.process) {
          const schedWorkerEv = typeof globalThis.process.nextTick === 'function'
            ? globalThis.process.nextTick
            : queueMicrotask;
          schedWorkerEv(() => {
            globalThis.process.emit('worker', this);
          });
        }

        let isEval = Boolean(options.eval);
        let target;
        if (filename instanceof URL && filename.protocol === 'data:') {
          const rawHref = filename.href;
          const commaIdx = rawHref.indexOf(',');
          const meta = commaIdx >= 0 ? rawHref.slice(5, commaIdx) : '';
          const body = commaIdx >= 0 ? rawHref.slice(commaIdx + 1) : '';
          target = /;base64$/i.test(meta) ? Buffer.from(body, 'base64').toString('utf8') : decodeURIComponent(body);
          isEval = true;
        } else if (!isEval && typeof filename === 'string' && filename.startsWith('data:')) {
          const commaIdx = filename.indexOf(',');
          const meta = commaIdx >= 0 ? filename.slice(5, commaIdx) : '';
          const body = commaIdx >= 0 ? filename.slice(commaIdx + 1) : '';
          target = /;base64$/i.test(meta) ? Buffer.from(body, 'base64').toString('utf8') : decodeURIComponent(body);
          isEval = true;
        } else if (filename instanceof URL) {
          target = urlApi.fileURLToPath(filename.href);
        } else if (!isEval && typeof filename === 'string' && filename.startsWith('file://')) {
          target = urlApi.fileURLToPath(filename);
        } else {
          target = String(filename);
        }
        const workerArgv = Array.isArray(options.argv) ? options.argv.map(String) : [];
        const execArgv = Array.isArray(options.execArgv)
          ? options.execArgv.map(String)
          : ((!options.execArgv && globalThis.process && Array.isArray(globalThis.process.execArgv))
              ? globalThis.process.execArgv.map(String)
              : []);
        // This process has already read the .env files, and a worker with its own `env` must not see them.
        const childArgs = ['--no-env-file', ...execArgv, ...(isEval ? ['-e'] : ['run']), target, ...workerArgv];
        // An `env` of its own replaces the parent's. Adding to it would hand the
        // worker every variable the caller meant to keep from it.
        const givenEnv = options.env && options.env !== SHARE_ENV ? options.env : globalThis.process.env;
        const env = {};
        for (const name of Object.keys(givenEnv)) env[name] = String(givenEnv[name]);
        env.HOME_WORKER_THREAD_ID = String(this.threadId);
        if (options.name !== undefined) env.HOME_WORKER_NAME = String(options.name);
        if (options.workerData !== undefined) {
          const isCloneableNativeObj = (val) => {
            if (val instanceof Date || val instanceof RegExp || ArrayBuffer.isView(val) || val instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer)) return true;
            const tag = val[Symbol.toStringTag];
            if (tag === 'CryptoKey' || tag === 'KeyObject' || tag === 'FileHandle') return true;
            if ((val.type === 'secret' || val.type === 'public' || val.type === 'private') && typeof val.export === 'function') return true;
            return false;
          };
          const checkCloneable = (val, seen) => {
            if (val === null || val === undefined) return;
            const t = typeof val;
            if (t === 'function' || t === 'symbol') {
              const err = new Error(`DataCloneError: ${t} could not be cloned.`);
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            if (t !== 'object') return;
            if (seen.has(val)) return;
            seen.add(val);
            if (Array.isArray(val)) {
              for (let i = 0; i < val.length; i++) checkCloneable(val[i], seen);
            } else if (val instanceof Map) {
              for (const [k, v] of val.entries()) { checkCloneable(k, seen); checkCloneable(v, seen); }
            } else if (val instanceof Set) {
              for (const v of val.values()) checkCloneable(v, seen);
            } else if (!isCloneableNativeObj(val)) {
              for (const k of Object.keys(val)) checkCloneable(val[k], seen);
            }
          };
          checkCloneable(options.workerData, new Set());
        }
        const transferredFileHandles = [];
        if (options.transferList !== undefined) {
          if (!options.transferList || typeof options.transferList[Symbol.iterator] !== 'function') {
            const err = new TypeError('The "options.transferList" property must be an iterable.');
            err.code = 'ERR_INVALID_ARG_TYPE';
            throw err;
          }
          const seenTransfer = new Set();
          for (const item of options.transferList) {
            if (seenTransfer.has(item)) {
              const err = new Error('Duplicate entry in transfer list');
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            seenTransfer.add(item);
            if (item && typeof item === 'object' && untransferable.has(item)) {
              const err = new Error('Cannot transfer object of unsupported type.');
              err.name = 'DataCloneError';
              err.code = 25;
              throw err;
            }
            if (item && typeof item === 'object' && item[Symbol.toStringTag] === 'FileHandle') {
              if (item._closed || item._nativeFd < 0 || (item._activeOps || 0) > 0) {
                const err = new Error(item._activeOps > 0 ? 'Cannot transfer a FileHandle with pending I/O' : 'Cannot transfer a closed FileHandle');
                err.name = 'DataCloneError';
                err.code = 25;
                throw err;
              }
              transferredFileHandles.push(item);
            }
          }
        }
        if (options.workerData !== undefined) {
          try { env.HOME_WORKER_DATA = JSON.stringify(encodeWorkerVal(options.workerData)); } catch {}
        }
        for (let i = 0; i < transferredFileHandles.length; i++) {
          const fh = transferredFileHandles[i];
          fh._transferredPath = fh._path;
          const curFd = fh._nativeFd;
          fh._closed = true;
          fh._nativeFd = -1;
          fh.fd = -1;
          try {
            const fsMod = builtins['node:fs'] || builtins.fs;
            if (curFd >= 0 && fsMod && typeof fsMod.closeSync === 'function') fsMod.closeSync(curFd);
          } catch {}
        }
        if (envDataMap.size > 0) {
          try {
            const encodedEnvEntries = [];
            for (const [ek, ev] of envDataMap.entries()) {
              encodedEnvEntries.push([encodeWorkerVal(ek), encodeWorkerVal(ev)]);
            }
            env.HOME_WORKER_ENV_DATA = JSON.stringify(encodedEnvEntries);
          } catch {}
        }

        const containsSab = (val, seen) => {
          if (!val || typeof val !== 'object') return false;
          if (typeof SharedArrayBuffer === 'function' && val instanceof SharedArrayBuffer) return true;
          if (ArrayBuffer.isView(val) && typeof SharedArrayBuffer === 'function' && val.buffer instanceof SharedArrayBuffer) return true;
          if (typeof WebAssembly === 'object' && typeof WebAssembly.Module === 'function' && val instanceof WebAssembly.Module) return true;
          if (!seen) seen = new Set();
          if (seen.has(val)) return false;
          seen.add(val);
          if (Array.isArray(val)) {
            for (let i = 0; i < val.length; i++) if (containsSab(val[i], seen)) return true;
            return false;
          }
          const proto = Object.getPrototypeOf(val);
          if (proto === Object.prototype || proto === null) {
            for (const k of Object.keys(val)) if (containsSab(val[k], seen)) return true;
          }
          return false;
        };

        // Defer spawn to a microtask so synchronous worker.postMessage() calls
        // right after `new Worker(...)` are delivered to parentPort in the child.
        queueMicrotask(() => {
          if (this._terminated) return;
          this._started = true;
          const fsModSab = builtins['node:fs'] || builtins.fs;
          const canRunInProcSab = (containsSab(options.workerData) || containsSab(this._pendingMessages))
            && (isEval || (fsModSab && typeof fsModSab.existsSync === 'function' && fsModSab.existsSync(target)));
          if (canRunInProcSab) {
            const selfWorker = this;
            const kWorkerExit = globalThis.__home_worker_exit_sentinel || (globalThis.__home_worker_exit_sentinel = Symbol('kWorkerExit'));
            const inProcPort = new EventEmitterCls();
            inProcPort.postMessage = function(val) {
              if (selfWorker._terminated) return;
              const clonedMsg = cloneMessage(val);
              queueMicrotask(() => {
                if (!selfWorker._terminated) emitInWorkerCtx('message', clonedMsg);
              });
            };
            inProcPort.close = function() {};
            inProcPort.start = function() {};
            inProcPort.ref = function() { return this; };
            inProcPort.unref = function() { return this; };
            this._inProcessPort = inProcPort;
            const pendingCopy = this._pendingMessages.slice();
            this._pendingMessages.length = 0;
            const wtBase = (builtins && (builtins['node:worker_threads'] || builtins.worker_threads)) || {};
            const nestedWorkers = new Set();
            const BaseWorkerCtor = wtBase.Worker || Worker;
            class ScopedWorker extends BaseWorkerCtor {
              constructor(fn2, opts2) {
                super(fn2, opts2);
                nestedWorkers.add(this);
                this.once('exit', () => nestedWorkers.delete(this));
              }
            }
            const scopedWt = Object.assign(Object.create(null), wtBase, {
              Worker: ScopedWorker,
              isMainThread: false,
              threadId: this.threadId,
              parentPort: inProcPort,
              workerData: options.workerData !== undefined ? cloneMessage(options.workerData) : null,
            });
            const origReq = (!isEval && builtins.module && typeof builtins.module.createRequire === 'function')
              ? builtins.module.createRequire(target)
              : (typeof globalThis.require === 'function' ? globalThis.require : null);
            const scopedRequire = (id) => {
              if (id === 'worker_threads' || id === 'node:worker_threads') return scopedWt;
              if (origReq) return origReq(id);
              if (builtins && builtins[id]) return builtins[id];
              throw new Error(`Cannot find module '${id}'`);
            };
            let inSyncEval = true;
            const killNestedSilently = () => {
              for (const nw of Array.from(nestedWorkers)) {
                nw._exitingParent = true;
                nw._terminated = true;
                nw.threadId = -1;
                activeWorkers.delete(nw);
                if (nw._child) {
                  try { nw._child.kill('SIGKILL'); } catch {}
                  try { if (typeof nw._child.unref === 'function') nw._child.unref(); } catch {}
                }
                if (typeof nw._killNested === 'function') {
                  try { nw._killNested(); } catch {}
                }
              }
              nestedWorkers.clear();
            };
            selfWorker._killNested = killNestedSilently;
            const scopedProcess = Object.create(globalThis.process);
            scopedProcess.exit = (code = 0) => {
              killNestedSilently();
              if (!selfWorker._terminated) {
                selfWorker._terminated = true;
                selfWorker._exitCode = Number(code) | 0;
                selfWorker.threadId = -1;
                queueMicrotask(() => emitInWorkerCtx('exit', selfWorker._exitCode));
              }
              throw kWorkerExit;
            };
            emitInWorkerCtx('online');
            try {
              const rawCode = isEval ? target : String(fsModSab.readFileSync(target, 'utf8')).replace(/^#![^\n]*\n/, '');
              const pathModSab = builtins['node:path'] || builtins.path;
              const dirName = (!isEval && pathModSab && typeof pathModSab.dirname === 'function') ? pathModSab.dirname(target) : '';
              // eslint-disable-next-line no-new-func
              const fn = new Function('require', 'process', '__filename', '__dirname', 'postMessage', rawCode);
              let pendingInProc = pendingCopy.length;
              const maybeFinishInProc = () => {
                if (selfWorker._terminated || inSyncEval || pendingInProc > 0) return;
                if (inProcPort.listenerCount('message') > 0) return;
                setImmediate(() => {
                  if (selfWorker._terminated || inSyncEval || pendingInProc > 0) return;
                  if (inProcPort.listenerCount('message') > 0) return;
                  selfWorker._terminated = true;
                  selfWorker._exitCode = 0;
                  selfWorker.threadId = -1;
                  activeWorkers.delete(selfWorker);
                  emitInWorkerCtx('exit', 0);
                });
              };
              selfWorker._maybeFinishInProc = maybeFinishInProc;
              fn(scopedRequire, scopedProcess, isEval ? '[worker eval]' : target, dirName, inProcPort.postMessage.bind(inProcPort));
              inSyncEval = false;
              for (let i = 0; i < pendingCopy.length; i++) {
                const msgItem = pendingCopy[i];
                queueMicrotask(() => {
                  pendingInProc--;
                  if (!selfWorker._terminated) inProcPort.emit('message', msgItem);
                  maybeFinishInProc();
                });
              }
              maybeFinishInProc();
            } catch (err) {
              inSyncEval = false;
              if (err === kWorkerExit) return;
              killNestedSilently();
              this._terminated = true;
              this._exitCode = 1;
              this.threadId = -1;
              emitInWorkerCtx('error', err);
              emitInWorkerCtx('exit', 1);
            }
            return;
          }
          if (this._pendingMessages.length > 0) {
            try { env.HOME_WORKER_INITIAL_MESSAGES = JSON.stringify(this._pendingMessages.map((m) => encodeWorkerVal(m))); } catch {}
            this._pendingMessages.length = 0;
          }
          if (childProcess && typeof childProcess.spawn === 'function') {
            const child = childProcess.spawn(globalThis.process.execPath, childArgs, { env, stdio: ['pipe', 'pipe', 'pipe'] });
            this._child = child;
            activeWorkers.add(this);
            this._applyRefState();
            let stdoutBuf = '';
            if (child.stdout && typeof child.stdout.on === 'function') {
              child.stdout.on('data', (chunk) => {
                stdoutBuf += Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
                let nl;
                while ((nl = stdoutBuf.indexOf('\n')) !== -1) {
                  const line = stdoutBuf.slice(0, nl);
                  stdoutBuf = stdoutBuf.slice(nl + 1);
                  if (line.startsWith(IPC_PREFIX)) {
                    const rawPayload = line.slice(IPC_PREFIX.length);
                    try {
                      emitInWorkerCtx('message', decodeWorkerMsg(rawPayload));
                    } catch (e) {
                      emitInWorkerCtx('messageerror', e);
                    }
                  } else if (this.stdout) {
                    this.stdout.push(Buffer.from(line + '\n', 'utf8'));
                  } else if (!options.stdout && line.length > 0 && globalThis.process && globalThis.process.stdout) {
                    globalThis.process.stdout.write(line + '\n');
                  }
                }
              });
              child.stdout.on('end', () => {
                if (stdoutBuf.startsWith(IPC_PREFIX)) {
                  const rawPayload = stdoutBuf.slice(IPC_PREFIX.length);
                  try { emitInWorkerCtx('message', decodeWorkerMsg(rawPayload)); } catch {}
                } else if (this.stdout) {
                  if (stdoutBuf.length > 0) this.stdout.push(Buffer.from(stdoutBuf, 'utf8'));
                  this.stdout.push(null);
                } else if (!options.stdout && stdoutBuf.length > 0 && globalThis.process && globalThis.process.stdout) {
                  globalThis.process.stdout.write(stdoutBuf);
                }
                stdoutBuf = '';
              });
            }
            let stderrBuf = '';
            if (child.stderr && typeof child.stderr.on === 'function') {
              if (this.stderr) {
                child.stderr.on('data', (chunk) => {
                  const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
                  if (stderrBuf.length < 16384) stderrBuf += buf.toString('utf8');
                  this.stderr.push(buf);
                });
                child.stderr.on('end', () => this.stderr.push(null));
              } else {
                child.stderr.on('data', (chunk) => {
                  const text = Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
                  if (stderrBuf.length < 16384) stderrBuf += text;
                  if (!options.stderr && this.listenerCount('error') === 0 && globalThis.process && globalThis.process.stderr) {
                    globalThis.process.stderr.write(chunk);
                  }
                });
              }
            }
            emitInWorkerCtx('online');
            child.on('close', (code) => {
              activeWorkers.delete(this);
              if (this._exitingParent) return;
              const wasTerminated = this._terminated;
              this._exitCode = code ?? 0;
              this._terminated = true;
              this.threadId = -1;
              if (!wasTerminated && this._exitCode !== 0) {
                let err = null;
                if (!isEval) {
                  const fsMod = builtins['node:fs'] || builtins.fs;
                  const missingByStderr = stderrBuf && /(?:Script not found|Cannot find module|ModuleNotFound)/i.test(stderrBuf);
                  const missingOnDisk = fsMod && typeof fsMod.existsSync === 'function' && !fsMod.existsSync(target);
                  if (missingByStderr || missingOnDisk) {
                    err = new Error(`Cannot find module '${target}'`);
                    err.code = 'MODULE_NOT_FOUND';
                  }
                }
                if (!err && stderrBuf) {
                  const m = stderrBuf.match(/(?:home-tool \([^)]+\): |Uncaught (?:uncaughtException|unhandledRejection): )(?:Uncaught )?((?:[A-Za-z_$][\w$]*)?Error)(?:: ?([^\r\n]*)|(?=\r?\n|$))/)
                    || stderrBuf.match(/(?:^|\r?\n)((?:[A-Za-z_$][\w$]*)?Error)(?:: ?([^\r\n]*)|(?=\r?\n|$))/);
                  if (m) {
                    const errName = m[1];
                    const errMsg = m[2] || '';
                    const ctors = { Error, TypeError, RangeError, SyntaxError, ReferenceError, URIError, EvalError };
                    const Ctor = ctors[errName] || Error;
                    err = new Ctor(errMsg);
                    err.name = errName;
                  } else {
                    const uncaughtIdx = stderrBuf.indexOf('Uncaught uncaughtException:');
                    const rawText = uncaughtIdx !== -1
                      ? stderrBuf.slice(uncaughtIdx + 'Uncaught uncaughtException:'.length).trim()
                      : stderrBuf.trim();
                    if (rawText.length > 0) {
                      err = new Error(rawText);
                    }
                  }
                }
                if (err) emitInWorkerCtx('error', err);
              }
              emitInWorkerCtx('exit', this._exitCode);
            });
            child.on('error', (err) => emitInWorkerCtx('error', err));
          } else {
            emitInWorkerCtx('online');
            emitInWorkerCtx('exit', 0);
          }
        });
      }
      _applyRefState() {
        const ch = this._child;
        if (!ch) return;
        if (this._refd) {
          if (typeof ch.ref === 'function') ch.ref();
          if (ch.stdout) ch.stdout._referenced = true;
          if (ch.stderr) ch.stderr._referenced = true;
        } else {
          if (typeof ch.unref === 'function') ch.unref();
          if (ch.stdout) ch.stdout._referenced = false;
          if (ch.stderr) ch.stderr._referenced = false;
        }
      }
      postMessage(value, _transferList) {
        if (this._terminated) return;
        const cloned = cloneMessage(value);
        if (!this._started) {
          this._pendingMessages.push(cloned);
        } else if (this._inProcessPort) {
          const port = this._inProcessPort;
          queueMicrotask(() => {
            if (!this._terminated) port.emit('message', cloned);
            if (typeof this._maybeFinishInProc === 'function') this._maybeFinishInProc();
          });
        } else if (this._child && this._child.stdin && typeof this._child.stdin.write === 'function') {
          try {
            this._child.stdin.write(`${IPC_PREFIX}${encodeWorkerMsg(cloned)}\n`);
          } catch {}
        }
      }
      terminate() {
        if (this._terminated) return Promise.resolve(undefined);
        this._terminated = true;
        activeWorkers.delete(this);
        if (this._inProcessPort) {
          this._inProcessPort = null;
          this._exitCode = 0;
          this.threadId = -1;
          queueMicrotask(() => (this._emitInWorkerCtx ? this._emitInWorkerCtx('exit', 0) : this.emit('exit', 0)));
          return Promise.resolve(0);
        }
        if (this._child && typeof this._child.kill === 'function') {
          try { this._child.kill('SIGKILL'); } catch {}
        }
        return Promise.resolve(this._exitCode ?? 1);
      }
      getHeapSnapshot(opts) {
        if (opts !== undefined) {
          if (opts === null || typeof opts !== 'object') {
            argError('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${formatReceivedType(opts)}`);
          }
          if (opts.exposeInternals !== undefined && typeof opts.exposeInternals !== 'boolean') {
            argError('ERR_INVALID_ARG_TYPE', `The "options.exposeInternals" property must be of type boolean.${formatReceivedType(opts.exposeInternals)}`);
          }
          if (opts.exposeNumericValues !== undefined && typeof opts.exposeNumericValues !== 'boolean') {
            argError('ERR_INVALID_ARG_TYPE', `The "options.exposeNumericValues" property must be of type boolean.${formatReceivedType(opts.exposeNumericValues)}`);
          }
        }
        if (!this._started || this._terminated) {
          return Promise.reject(nodeErr('ERR_WORKER_NOT_RUNNING', 'Worker instance not running'));
        }
        const streamMod = builtins && builtins.stream;
        const BaseReadable = (streamMod && typeof streamMod.Readable === 'function') ? streamMod.Readable : EventEmitterCls;
        class HeapSnapshotStream extends BaseReadable {
          constructor() {
            super({ read() {} });
          }
        }
        const r = new HeapSnapshotStream();
        const snapPayload = JSON.stringify({
          snapshot: { meta: { node_fields: [], node_types: [], edge_fields: [], edge_types: [] }, node_count: 0, edge_count: 0, trace_function_count: 0 },
          nodes: [],
          edges: [],
          trace_function_infos: [],
          trace_tree: [],
          samples: [],
          locations: [],
          strings: [],
        });
        if (typeof r.push === 'function') {
          r.push(Buffer.from(snapPayload, 'utf8'));
          r.push(null);
        }
        return Promise.resolve(r);
      }
      async [Symbol.asyncDispose]() {
        await this.terminate();
      }
      ref() { this._refd = true; this._applyRefState(); return this; }
      unref() { this._refd = false; this._applyRefState(); return this; }
    }

    const isSubWorker = isSubWorkerInit;
    let workerDataDecoded = false;
    let parsedWorkerData = null;
    function getParsedWorkerData() {
      if (!workerDataDecoded) {
        workerDataDecoded = true;
        if (isSubWorker && globalThis.process.env.HOME_WORKER_DATA) {
          try { parsedWorkerData = decodeWorkerVal(JSON.parse(globalThis.process.env.HOME_WORKER_DATA)); } catch {}
        }
      }
      return parsedWorkerData;
    }
    if (isSubWorker && globalThis.process.env.HOME_WORKER_ENV_DATA) {
      try {
        for (const [k, v] of JSON.parse(globalThis.process.env.HOME_WORKER_ENV_DATA)) {
          envDataMap.set(decodeWorkerVal(k), decodeWorkerVal(v));
        }
      } catch {}
    }
    let parentPort = null;
    if (isSubWorker) {
      parentPort = new WorkerMessagePort(kInternalPort, (msg) => {
        if (globalThis.process && globalThis.process.stdout) {
          globalThis.process.stdout.write(`\n${IPC_PREFIX}${encodeWorkerMsg(msg)}\n`);
        }
      });
      if (typeof globalThis.postMessage !== 'function') {
        globalThis.postMessage = parentPort.postMessage.bind(parentPort);
      }
      if (globalThis.process.env.HOME_WORKER_INITIAL_MESSAGES) {
        try {
          const initial = JSON.parse(globalThis.process.env.HOME_WORKER_INITIAL_MESSAGES);
          if (Array.isArray(initial)) {
            for (const msg of initial) parentPort._enqueue(decodeWorkerVal(msg));
          }
        } catch {}
      }
      let stdinIpcAttached = false;
      let stdinIpcBuf = '';
      const onStdinIpcData = (chunk) => {
        stdinIpcBuf += Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
        let nl;
        while ((nl = stdinIpcBuf.indexOf('\n')) !== -1) {
          const line = stdinIpcBuf.slice(0, nl);
          stdinIpcBuf = stdinIpcBuf.slice(nl + 1);
          if (line.startsWith(IPC_PREFIX)) {
            try {
              parentPort._enqueue(decodeWorkerMsg(line.slice(IPC_PREFIX.length)));
            } catch (e) {
              parentPort.emit('messageerror', e);
            }
          }
        }
      };
      const syncParentPortStdin = () => {
        const stdin = globalThis.process && globalThis.process.stdin;
        if (!stdin || typeof stdin.on !== 'function') return;
        const wantsMessages = !parentPort._closed && (
          parentPort.listenerCount('message') > 0
          || typeof parentPort._onmessage === 'function'
          || Boolean(parentPort._explicitStart)
        );
        if (wantsMessages && !stdinIpcAttached) {
          stdinIpcAttached = true;
          stdin.on('data', onStdinIpcData);
          if (typeof stdin.resume === 'function') stdin.resume();
          if (parentPort._refd === false && typeof stdin.unref === 'function') stdin.unref();
          else if (typeof stdin.ref === 'function') stdin.ref();
        } else if (!wantsMessages && stdinIpcAttached) {
          stdinIpcAttached = false;
          if (typeof stdin.removeListener === 'function') stdin.removeListener('data', onStdinIpcData);
          if (typeof stdin.pause === 'function') stdin.pause();
        }
      };
      const origPortRef = parentPort.ref.bind(parentPort);
      const origPortUnref = parentPort.unref.bind(parentPort);
      parentPort.ref = function ref() {
        origPortRef();
        const stdin = globalThis.process && globalThis.process.stdin;
        if (stdinIpcAttached && stdin && typeof stdin.ref === 'function') stdin.ref();
        return parentPort;
      };
      parentPort.unref = function unref() {
        origPortUnref();
        const stdin = globalThis.process && globalThis.process.stdin;
        if (stdinIpcAttached && stdin && typeof stdin.unref === 'function') stdin.unref();
        return parentPort;
      };
      parentPort._onDrainComplete = syncParentPortStdin;
      const origRemoveListener = parentPort.removeListener.bind(parentPort);
      parentPort.removeListener = function removeListener(ev, fn) {
        const r = origRemoveListener(ev, fn);
        if (ev === 'message') syncParentPortStdin();
        return r;
      };
      parentPort.off = parentPort.removeListener;
      const origRemoveAllListeners = parentPort.removeAllListeners.bind(parentPort);
      parentPort.removeAllListeners = function removeAllListeners(ev) {
        const r = origRemoveAllListeners(ev);
        if (!ev || ev === 'message') syncParentPortStdin();
        return r;
      };
    }

    const workerThreadsMod = {
      isMainThread: !isSubWorker,
      isInternalThread: false,
      threadId: isSubWorker ? Number(globalThis.process.env.HOME_WORKER_THREAD_ID) : 0,
      threadName: isSubWorker ? (globalThis.process.env.HOME_WORKER_NAME || '') : '',
      parentPort,
      get workerData() { return getParsedWorkerData(); },
      SHARE_ENV,
      resourceLimits: {},
      MessageChannel: WorkerMessageChannel,
      MessagePort: WorkerMessagePort,
      BroadcastChannel: globalThis.BroadcastChannel,
      Worker,
      receiveMessageOnPort,
      markAsUntransferable(obj) { if (obj && (typeof obj === 'object' || typeof obj === 'function')) untransferable.add(obj); },
      isMarkedAsUntransferable(obj) { return Boolean(obj && (typeof obj === 'object' || typeof obj === 'function') && untransferable.has(obj)); },
      markAsUncloneable(obj) {
        if (obj && (typeof obj === 'object' || typeof obj === 'function')) {
          uncloneable.add(obj);
          untransferable.add(obj);
        }
      },
      moveMessagePortToContext(port, contextifiedSandbox) {
        if (!(port instanceof WorkerMessagePort)) {
          argError('ERR_INVALID_ARG_TYPE', 'The "port" argument must be an instance of MessagePort.');
        }
        const vmMod = builtins.vm;
        if (!contextifiedSandbox || typeof contextifiedSandbox !== 'object' || (vmMod && typeof vmMod.isContext === 'function' && !vmMod.isContext(contextifiedSandbox))) {
          argError('ERR_INVALID_ARG_TYPE', 'The "contextifiedSandbox" argument must be an instance of vm.Context.');
        }
        return port;
      },
      async postMessageToThread(targetThreadId, value, transferList, timeout) {
        if (typeof targetThreadId !== 'number' || !Number.isInteger(targetThreadId) || targetThreadId < 0) {
          argError('ERR_INVALID_ARG_TYPE', 'The "threadId" argument must be a non-negative integer.');
        }
        if (typeof transferList === 'number') { timeout = transferList; transferList = undefined; }
        if (timeout !== undefined && (typeof timeout !== 'number' || Number.isNaN(timeout) || timeout < 0)) {
          argError('ERR_OUT_OF_RANGE', 'The value of "timeout" is out of range.', true);
        }
        const selfId = isSubWorker ? Number(globalThis.process.env.HOME_WORKER_THREAD_ID) : 0;
        if (targetThreadId === selfId) {
          const e = new Error('Cannot post message to the same thread');
          e.code = 'ERR_WORKER_MESSAGING_SAME_THREAD';
          throw e;
        }
        cloneMessage(value);
        const e = new Error(`Target thread ${targetThreadId} does not exist or is not listening`);
        e.code = 'ERR_WORKER_MESSAGING_FAILED';
        throw e;
      },
      getEnvironmentData(key) { return envDataMap.get(key); },
      setEnvironmentData(key, value) {
        if (value === undefined) {
          envDataMap.delete(key);
        } else {
          if (typeof value === 'function' || typeof value === 'symbol') {
            const err = new Error(`DataCloneError: ${typeof value} could not be cloned.`);
            err.name = 'DataCloneError';
            err.code = 25;
            throw err;
          }
          envDataMap.set(key, cloneMessage(value));
        }
      },
    };
    builtins.worker_threads = workerThreadsMod;
    builtins['node:worker_threads'] = workerThreadsMod;
  }

  if (builtins.worker_threads) {
    const wt = builtins.worker_threads;
    if (!('isInternalThread' in wt)) wt.isInternalThread = false;
    if (typeof wt.markAsUncloneable !== 'function') {
      const uncloneableSet = new WeakSet();
      wt.markAsUncloneable = function markAsUncloneable(object) {
        if (object !== null && (typeof object === 'object' || typeof object === 'function')) {
          uncloneableSet.add(object);
        }
      };
      wt._isMarkedUncloneable = (obj) => Boolean(obj && uncloneableSet.has(obj));
    }
    if (typeof wt.postMessageToThread !== 'function') {
      wt.postMessageToThread = async function postMessageToThread(threadId, value) {
        if (typeof threadId !== 'number' || !Number.isInteger(threadId) || threadId < 0) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "threadId" argument must be a non-negative integer.', TypeError);
        }
        if (threadId === (wt.threadId || 0) && globalThis.process && typeof globalThis.process.emit === 'function') {
          queueMicrotask(() => globalThis.process.emit('workerMessage', value, threadId));
          return;
        }
        throw nodeErr('ERR_WORKER_MESSAGING_FAILED', `Target thread ${threadId} is not available.`);
      };
    }
    if (!wt.locks) {
      const heldLocks = new Map();
      const pendingLocks = [];
      const canGrant = (name, mode) => {
        const list = heldLocks.get(name);
        if (!list || list.length === 0) return true;
        return mode === 'shared' && list.every((l) => l.mode === 'shared');
      };
      const drainLocks = () => {
        for (let i = 0; i < pendingLocks.length; ) {
          const req = pendingLocks[i];
          if (canGrant(req.name, req.mode)) {
            pendingLocks.splice(i, 1);
            req.grant();
          } else {
            i++;
          }
        }
      };
      wt.locks = {
        request(name, optionsOrCb, maybeCb) {
          const cb = typeof optionsOrCb === 'function' ? optionsOrCb : maybeCb;
          const opts = typeof optionsOrCb === 'function' ? {} : (optionsOrCb || {});
          if (typeof name !== 'string') return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type string.', TypeError));
          if (typeof cb !== 'function') return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError));
          const mode = opts.mode || 'exclusive';
          if (mode !== 'exclusive' && mode !== 'shared') {
            return Promise.reject(nodeErr('ERR_INVALID_ARG_VALUE', `Invalid lock mode: ${mode}`, TypeError));
          }
          if (opts.ifAvailable && !canGrant(name, mode)) {
            return Promise.resolve().then(() => cb(null));
          }
          return new Promise((resolve, reject) => {
            const grant = () => {
              const lockObj = { name, mode };
              let list = heldLocks.get(name);
              if (!list) { list = []; heldLocks.set(name, list); }
              list.push(lockObj);
              Promise.resolve().then(() => cb(lockObj)).then(
                (res) => {
                  const arr = heldLocks.get(name);
                  if (arr) {
                    const idx = arr.indexOf(lockObj);
                    if (idx !== -1) arr.splice(idx, 1);
                    if (arr.length === 0) heldLocks.delete(name);
                  }
                  drainLocks();
                  resolve(res);
                },
                (err) => {
                  const arr = heldLocks.get(name);
                  if (arr) {
                    const idx = arr.indexOf(lockObj);
                    if (idx !== -1) arr.splice(idx, 1);
                    if (arr.length === 0) heldLocks.delete(name);
                  }
                  drainLocks();
                  reject(err);
                },
              );
            };
            if (canGrant(name, mode)) grant();
            else pendingLocks.push({ name, mode, grant });
          });
        },
        async query() {
          const held = [];
          for (const list of heldLocks.values()) {
            for (const l of list) held.push({ name: l.name, mode: l.mode });
          }
          return { held, pending: pendingLocks.map((p) => ({ name: p.name, mode: p.mode })) };
        },
      };
    }
    if (builtins['node:worker_threads'] && builtins['node:worker_threads'] !== wt) {
      builtins['node:worker_threads'].isInternalThread = wt.isInternalThread;
      builtins['node:worker_threads'].markAsUncloneable = wt.markAsUncloneable;
      builtins['node:worker_threads'].postMessageToThread = wt.postMessageToThread;
      builtins['node:worker_threads'].locks = wt.locks;
    }
  }

  return builtins.worker_threads;
};
